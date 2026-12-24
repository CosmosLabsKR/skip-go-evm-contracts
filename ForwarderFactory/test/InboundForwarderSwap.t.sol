// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {InboundForwarder} from "../src/InboundForwarder.sol";
import {InboundForwarderFactory} from "../src/InboundForwarderFactory.sol";
import {IInboundForwarder} from "../src/interfaces/IInboundForwarder.sol";
import {IReceiver} from "../src/interfaces/IReceiver.sol";
import {IIBCModule} from "../src/interfaces/IIBCModule.sol";
import {Affiliate, AffiliateFees} from "../src/libraries/AffiliateFees.sol";
import {MockToken, ForceSend, BankNative, MockSwapPrecompile} from "./mocks/SwapMocks.sol";

// ── Mocks ──────────────────────────────────────────────────────────────────

/// @dev Etched at 0x…69.
contract MockIBC is BankNative {
    uint64 public seq;
    bool public forceRevert;
    string public lastChannel;
    string public lastReceiver;
    address public lastToken;
    uint256 public lastAmount;
    uint64 public lastTimeout;
    string public lastMemo;
    address public lastCaller;

    function setForceRevert(bool v) external {
        forceRevert = v;
    }

    function transfer(
        string calldata sourceChannel,
        string calldata receiver,
        address token,
        uint256 amount,
        IIBCModule.TimeoutHeight calldata,
        uint64 timeoutTimestamp,
        string calldata memo
    ) external returns (uint64) {
        require(!forceRevert, "precompile: forced");
        _debit(token, msg.sender, amount);
        lastChannel = sourceChannel;
        lastReceiver = receiver;
        lastToken = token;
        lastAmount = amount;
        lastTimeout = timeoutTimestamp;
        lastMemo = memo;
        lastCaller = msg.sender;
        return ++seq;
    }
}

/// @dev Same message offsets as the production parser; mints to mintRecipient and tracks nonce replay.
contract MockCctp is IReceiver {
    MockToken public immutable usdc;
    mapping(bytes32 => bool) public usedNonce;

    constructor(MockToken _usdc) {
        usdc = _usdc;
    }

    function receiveMessage(bytes calldata message, bytes calldata) external returns (bool) {
        bytes32 nonce = bytes32(message[12:44]);
        if (usedNonce[nonce]) return false;
        usedNonce[nonce] = true;
        usdc.mint(address(uint160(uint256(bytes32(message[184:216])))), uint256(bytes32(message[216:248])));
        return true;
    }
}

contract RejectsNative {}

/// @dev Affiliate that is also the operator and calls back into every guarded function when it receives INJ.
contract ReentrantOperator {
    bytes4[7] public errors;

    function run(InboundForwarder fwd, bytes calldata message) external {
        fwd.mintAndSwapRoute(message, "");
    }

    receive() external payable {
        bytes[7] memory calls = [
            abi.encodeCall(IInboundForwarder.mintAndRoute, ("", "")),
            abi.encodeCall(IInboundForwarder.mintAndSwapRoute, ("", "")),
            abi.encodeCall(IInboundForwarder.mintAndSwap, ("", "")),
            abi.encodeCall(IInboundForwarder.mintAndRefund, ("", "")),
            abi.encodeWithSignature("refund()"),
            abi.encodeWithSignature("refund(uint256)", 1),
            abi.encodeCall(IInboundForwarder.refundToken, (address(0), 1))
        ];
        for (uint256 i; i < calls.length; ++i) {
            (, bytes memory ret) = msg.sender.call(calls[i]);
            errors[i] = bytes4(ret);
        }
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

contract InboundForwarderSwapTest is Test {
    address constant SWAP = 0x0000000000000000000000000000000000000068;
    address constant IBC = 0x0000000000000000000000000000000000000069;
    address constant TOKEN_MESSENGER = address(0x7E55);
    address constant INJ = address(0);
    address constant RELAYER_TAG = address(0xC0FFEE);
    uint32 constant INJ_DOMAIN = 29;
    bytes32 constant NONCE = keccak256("swap-nonce");
    string constant MARKET = "0xa8c14f892f7f7d2516442220a05b652d5afee3f57a5495981dfad7c99ef78e84";
    string constant CHANNEL = "channel-8";
    string constant RECEIVER = "osmo1nexthop";
    bytes constant MEMO = bytes("{\"forward\":{}}");

    uint256 constant MINTED = 1_000_000;
    uint256 constant SPENT = 999_988; // a buy leaves less than one quantity tick unspent
    uint256 constant OUT = 0.2 ether;
    uint256 constant MIN_OUT = 0.198 ether;

    address operator = address(0xA11CE);
    address user = address(0xBEEF);
    address partner = address(0xAF01);
    address skipFees = address(0xAF02);

    MockToken usdc;
    MockToken usdt;
    MockSwapPrecompile swap = MockSwapPrecompile(SWAP);
    MockIBC ibc = MockIBC(IBC);
    InboundForwarderFactory factory;
    InboundForwarder fwd;

    event SwapExecuted(
        bytes32 indexed sourceNonce,
        address indexed tokenOut,
        string marketId,
        uint256 amountIn,
        uint256 amountOut,
        uint256 unspent
    );
    event IBCTransferSent(
        bytes32 indexed sourceNonce,
        uint64 indexed sequence,
        string sourceChannel,
        string receiver,
        address token,
        uint256 amount,
        uint64 timeoutTimestamp,
        string memo
    );
    event TokenRefunded(address indexed token, address indexed to, uint256 amount);
    event Refunded(bytes32 indexed sourceNonce, address indexed to, uint256 amount, IInboundForwarder.RefundKind kind);
    event SwapFailed(bytes32 indexed sourceNonce, string marketId, bytes reason);
    event SwapDelivered(bytes32 indexed sourceNonce, address indexed to, address token, uint256 amount);
    event UnspentReturned(address indexed token, address indexed to, uint256 amount);
    event AffiliateFeePaid(address indexed token, address indexed recipient, uint256 amount);

    function setUp() public {
        usdc = new MockToken("USDC");
        usdt = new MockToken("USDT");
        vm.etch(SWAP, address(new MockSwapPrecompile()).code);
        vm.etch(IBC, address(new MockIBC()).code);
        vm.deal(SWAP, 1_000 ether);
        vm.allowCheatcodes(IBC);

        InboundForwarder impl =
            new InboundForwarder(address(usdc), address(new MockCctp(usdc)), TOKEN_MESSENGER, operator, INJ_DOMAIN);
        factory = InboundForwarderFactory(
            address(
                new ERC1967Proxy(
                    address(new InboundForwarderFactory()),
                    abi.encodeCall(InboundForwarderFactory.initialize, (address(impl)))
                )
            )
        );
        fwd = _deploy(user);
        swap.set(INJ, SPENT, OUT);
    }

    // ── helpers ──

    function _deploy(address sender) internal returns (InboundForwarder) {
        return InboundForwarder(payable(factory.createForwarder(sender, "osmosis-1", "osmo1final")));
    }

    function _params(address tokenOut, uint256 minOut) internal pure returns (IInboundForwarder.SwapParams memory) {
        return _params(tokenOut, minOut, new Affiliate[](0));
    }

    function _params(address tokenOut, uint256 minOut, Affiliate[] memory affiliates)
        internal
        pure
        returns (IInboundForwarder.SwapParams memory)
    {
        return IInboundForwarder.SwapParams({
            tokenOut: tokenOut, marketId: MARKET, minOut: minOut, affiliates: affiliates
        });
    }

    /// @dev 40 bps to the partner, 10 bps to Skip.
    function _affiliates() internal view returns (Affiliate[] memory a) {
        a = new Affiliate[](2);
        a[0] = Affiliate(partner, 40);
        a[1] = Affiliate(skipFees, 10);
    }

    function _feeHook(address tokenOut, uint256 minOut, Affiliate[] memory a) internal view returns (bytes memory) {
        return _swapHook(CHANNEL, RECEIVER, _params(tokenOut, minOut, a));
    }

    function _feeSwapOnlyHook(address tokenOut, uint256 minOut, Affiliate[] memory a)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(RELAYER_TAG, abi.encode(fwd.SWAP_ONLY_TAG(), _params(tokenOut, minOut, a)));
    }

    function _swapHook(string memory channel, string memory receiver, IInboundForwarder.SwapParams memory p)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(RELAYER_TAG, abi.encode(fwd.SWAP_ROUTE_TAG(), channel, receiver, MEMO, p));
    }

    function _swapOnlyHook(address tokenOut, uint256 minOut) internal view returns (bytes memory) {
        return abi.encode(RELAYER_TAG, abi.encode(fwd.SWAP_ONLY_TAG(), _params(tokenOut, minOut)));
    }

    function _hook(address tokenOut, uint256 minOut) internal view returns (bytes memory) {
        return _swapHook(CHANNEL, RECEIVER, _params(tokenOut, minOut));
    }

    function _plainHook() internal pure returns (bytes memory) {
        return abi.encode(RELAYER_TAG, abi.encode(CHANNEL, RECEIVER, MEMO));
    }

    function _message(address recipient, bytes memory hookData) internal pure returns (bytes memory) {
        bytes memory header = abi.encodePacked(
            uint32(1),
            uint32(0),
            INJ_DOMAIN,
            NONCE,
            bytes32(0),
            bytes32(uint256(uint160(TOKEN_MESSENGER))),
            bytes32(0),
            uint32(1000),
            uint32(1000)
        );
        bytes memory body = abi.encodePacked(
            uint32(1),
            bytes32(0),
            bytes32(uint256(uint160(recipient))),
            MINTED,
            bytes32(0),
            uint256(0),
            uint256(0),
            uint256(0)
        );
        return abi.encodePacked(header, body, hookData);
    }

    function _run(bytes memory hookData) internal {
        bytes memory message = _message(address(fwd), hookData);
        vm.prank(operator);
        fwd.mintAndSwapRoute(message, "");
    }

    function _runSwapOnly(bytes memory hookData) internal {
        bytes memory message = _message(address(fwd), hookData);
        vm.prank(operator);
        fwd.mintAndSwap(message, "");
    }

    /// @dev Expects the whole call to roll back and the CCTP message to stay usable for mintAndRefund.
    function _assertRevertsAndRefundable(bytes memory hookData, bytes memory revertData) internal {
        _assertRevertsAndRefundableVia(InboundForwarder.mintAndSwapRoute.selector, hookData, revertData);
    }

    function _assertSwapOnlyRevertsAndRefundable(bytes memory hookData, bytes memory revertData) internal {
        _assertRevertsAndRefundableVia(InboundForwarder.mintAndSwap.selector, hookData, revertData);
    }

    function _assertRevertsAndRefundableVia(bytes4 entry, bytes memory hookData, bytes memory revertData) internal {
        bytes memory message = _message(address(fwd), hookData);
        vm.prank(operator);
        vm.expectRevert(revertData);
        (bool ok,) = address(fwd).call(abi.encodeWithSelector(entry, message, bytes("")));
        ok; // expectRevert already asserted the failure
        assertEq(usdc.balanceOf(address(fwd)), 0, "mint rolled back");
        assertEq(address(fwd).balance, 0, "swap rolled back");

        vm.prank(operator);
        fwd.mintAndRefund(message, "");
        assertEq(usdc.balanceOf(user), MINTED, "nonce was not consumed");
    }

    // ── success ──

    function test_SwapToInj_RoutesOutput() public {
        uint64 timeout = uint64((block.timestamp + 1 days) * 1e9);
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));

        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapExecuted(NONCE, INJ, MARKET, SPENT, OUT, MINTED - SPENT);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IBCTransferSent(NONCE, 1, CHANNEL, RECEIVER, INJ, OUT, timeout, string(MEMO));
        vm.prank(operator);
        fwd.mintAndSwapRoute(message, "");

        assertEq(address(fwd).balance, 0);
        assertEq(ibc.lastToken(), INJ);
        assertEq(ibc.lastAmount(), OUT);
        assertEq(ibc.lastChannel(), CHANNEL);
        assertEq(ibc.lastReceiver(), RECEIVER);
        assertEq(ibc.lastMemo(), string(MEMO));
        assertEq(ibc.lastCaller(), address(fwd));
    }

    function test_SwapToErc20_RoutesOutput() public {
        swap.set(address(usdt), MINTED, 998_000);
        _run(_hook(address(usdt), 990_000));
        assertEq(ibc.lastToken(), address(usdt));
        assertEq(ibc.lastAmount(), 998_000);
        assertEq(usdt.balanceOf(address(fwd)), 0);
        assertEq(usdc.balanceOf(address(fwd)), 0, "nothing unspent");
    }

    function test_CallsSwapPrecompileWithExactArgs() public {
        _run(_hook(INJ, MIN_OUT));
        assertEq(swap.lastTokenIn(), address(usdc));
        assertEq(swap.lastMarketId(), MARKET);
        assertEq(swap.lastAmountIn(), MINTED);
        assertEq(swap.lastMinOut(), MIN_OUT);
        assertEq(swap.lastRecipient(), address(fwd));
        assertEq(swap.lastDeadline(), 0);
        assertEq(swap.lastCaller(), address(fwd));
    }

    /// @dev Unspent USDC goes back to refundRecipient in the same call, and the swap output still goes out.
    function test_UnspentUsdc_ReturnedInSameCall() public {
        swap.set(INJ, 600_000, OUT); // partial fill that still clears minOut
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));
        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapExecuted(NONCE, INJ, MARKET, 600_000, OUT, 400_000);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit UnspentReturned(address(usdc), user, 400_000);
        vm.prank(operator);
        fwd.mintAndSwapRoute(message, "");
        assertEq(usdc.balanceOf(address(fwd)), 0);
        assertEq(usdc.balanceOf(user), 400_000);
        assertEq(ibc.lastAmount(), OUT);
    }

    /// @dev A swap that spends everything emits no UnspentReturned.
    function test_NothingUnspent_NoReturn() public {
        swap.set(address(usdt), MINTED, 998_000);
        vm.recordLogs();
        _run(_hook(address(usdt), 990_000));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != UnspentReturned.selector, "no UnspentReturned");
        }
        assertEq(usdc.balanceOf(user), 0);
    }

    /// @dev Funds parked on the forwarder belong to other transfers and must not leave with this one.
    function test_ParkedBalancesUntouched() public {
        usdc.mint(address(fwd), 777);
        vm.deal(address(fwd), 5 ether);
        _run(_hook(INJ, MIN_OUT));
        assertEq(ibc.lastAmount(), OUT);
        assertEq(usdc.balanceOf(address(fwd)), 777, "only this call's unspent USDC is refunded");
        assertEq(usdc.balanceOf(user), MINTED - SPENT);
        assertEq(address(fwd).balance, 5 ether);
    }

    // ── failure: everything reverts, mint included ──

    /// @dev A swap that fails with a reason refunds the minted USDC in the same call, and nothing goes over IBC.
    function test_SwapFailure_RefundsMintedUsdc() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        bytes memory reason = abi.encodeWithSignature("Error(string)", "swap output below minimum");
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));

        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapFailed(NONCE, MARKET, reason);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit Refunded(NONCE, user, MINTED, IInboundForwarder.RefundKind.SwapFailed);
        vm.recordLogs();
        vm.prank(operator);
        fwd.mintAndSwapRoute(message, "");

        assertEq(usdc.balanceOf(user), MINTED);
        assertEq(usdc.balanceOf(address(fwd)), 0);
        assertEq(ibc.seq(), 0, "nothing sent over IBC");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != IBCTransferSent.selector, "no IBCTransferSent");
            assertTrue(logs[i].topics[0] != SwapExecuted.selector, "no SwapExecuted");
        }
    }

    /// @dev The refund consumes the CCTP message, so the same message cannot be minted again.
    function test_SwapFailure_ConsumesMessage() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));
        vm.startPrank(operator);
        fwd.mintAndSwapRoute(message, "");
        vm.expectRevert(IInboundForwarder.ReceiveFailed.selector);
        fwd.mintAndRefund(message, "");
    }

    /// @dev Only this transfer's mint is refunded; balances parked by other transfers stay.
    function test_SwapFailure_RefundsOnlyMinted() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        usdc.mint(address(fwd), 777);
        _run(_hook(INJ, MIN_OUT));
        assertEq(usdc.balanceOf(user), MINTED);
        assertEq(usdc.balanceOf(address(fwd)), 777);
    }

    /// @dev Out of gas fails without a reason. Refunding it would let a caller that sets the gas too low turn a
    ///      swappable transfer into a refund, so it reverts and the message can be retried with more gas.
    function test_SwapFailureWithoutReason_RollsBackMint() public {
        swap.setFailure(MockSwapPrecompile.Failure.OutOfGas);
        _assertRevertsAndRefundable(
            _hook(INJ, MIN_OUT), abi.encodeWithSelector(IInboundForwarder.SwapFailedWithoutReason.selector)
        );
    }

    function test_IbcFailure_RollsBackMintAndSwap() public {
        ibc.setForceRevert(true);
        _assertRevertsAndRefundable(_hook(INJ, MIN_OUT), abi.encodeWithSignature("Error(string)", "precompile: forced"));
    }

    /// @dev The market paid a different token than hookData declared. Parked tokenOut must not cover for it.
    function test_OutputTokenMismatch_Reverts() public {
        usdt.mint(address(fwd), 10 ether);
        _assertRevertsAndRefundable(
            _hook(address(usdt), MIN_OUT),
            abi.encodeWithSelector(IInboundForwarder.SwapOutputBelowMinimum.selector, 0, MIN_OUT)
        );
        assertEq(usdt.balanceOf(address(fwd)), 10 ether);
    }

    /// @dev Enforced here as well as by the precompile.
    function test_OutputBelowMinOut_Reverts() public {
        swap.set(INJ, SPENT, MIN_OUT - 1);
        _assertRevertsAndRefundable(
            _hook(INJ, MIN_OUT),
            abi.encodeWithSelector(IInboundForwarder.SwapOutputBelowMinimum.selector, MIN_OUT - 1, MIN_OUT)
        );
    }

    function test_SwapPrecompileMissing_Reverts() public {
        vm.etch(SWAP, "");
        _assertRevertsAndRefundable(_hook(INJ, MIN_OUT), "");
    }

    // ── affiliate fees ──

    uint256 constant PARTNER_FEE = MIN_OUT * 40 / 10_000;
    uint256 constant SKIP_FEE = MIN_OUT * 10 / 10_000;
    uint256 constant SWAP_FEES = PARTNER_FEE + SKIP_FEE;

    function _balance(address token, address who) internal view returns (uint256) {
        return token == INJ ? who.balance : MockToken(token).balanceOf(who);
    }

    // FT-13
    function test_Fee_Route_InjAndErc20() public {
        address[2] memory tokens = [INJ, address(usdt)];
        for (uint256 i; i < 2; ++i) {
            address t = tokens[i];
            uint256 snap = vm.snapshot();
            swap.set(t, SPENT, OUT);
            vm.expectEmit(true, true, true, true, address(fwd));
            emit SwapExecuted(NONCE, t, MARKET, SPENT, OUT, MINTED - SPENT); // before fees
            vm.expectEmit(true, true, true, true, address(fwd));
            emit AffiliateFeePaid(t, partner, PARTNER_FEE);
            vm.expectEmit(true, true, true, true, address(fwd));
            emit AffiliateFeePaid(t, skipFees, SKIP_FEE);
            _run(_feeHook(t, MIN_OUT, _affiliates()));

            assertEq(swap.lastMinOut(), MIN_OUT + SWAP_FEES);
            assertEq(_balance(t, partner), PARTNER_FEE);
            assertEq(_balance(t, skipFees), SKIP_FEE);
            assertEq(ibc.lastToken(), t);
            assertEq(ibc.lastAmount(), OUT - SWAP_FEES);
            assertEq(_balance(t, address(fwd)), 0);
            assertEq(usdc.balanceOf(user), MINTED - SPENT);
            vm.revertTo(snap);
        }
    }

    // FT-14
    function test_Fee_SwapOnly() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit AffiliateFeePaid(INJ, partner, PARTNER_FEE);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit AffiliateFeePaid(INJ, skipFees, SKIP_FEE);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapDelivered(NONCE, user, INJ, OUT - SWAP_FEES);
        _runSwapOnly(_feeSwapOnlyHook(INJ, MIN_OUT, _affiliates()));
        assertEq(user.balance, OUT - SWAP_FEES);
        assertEq(partner.balance, PARTNER_FEE);
        assertEq(skipFees.balance, SKIP_FEE);
        assertEq(address(fwd).balance, 0);
    }

    // FT-15
    function test_Fee_SwapFailure_RefundsAllWithoutFee() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        vm.recordLogs();
        _run(_feeHook(INJ, MIN_OUT, _affiliates()));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != AffiliateFeePaid.selector);
        }
        assertEq(usdc.balanceOf(user), MINTED);
        assertEq(partner.balance + usdc.balanceOf(partner), 0);
        assertEq(skipFees.balance + usdc.balanceOf(skipFees), 0);
    }

    // FT-09 on the inbound side: enough for minOut, not for the fees on top.
    function test_Fee_OutputMustCoverFeesToo() public {
        uint256 grossMin = MIN_OUT + SWAP_FEES;
        swap.set(INJ, SPENT, grossMin - 1);
        _assertRevertsAndRefundable(
            _feeHook(INJ, MIN_OUT, _affiliates()),
            abi.encodeWithSelector(IInboundForwarder.SwapOutputBelowMinimum.selector, grossMin - 1, grossMin)
        );
    }

    // FT-16
    function test_Fee_AboveCap_RevertsAndRefundable() public {
        Affiliate[] memory a = _affiliates();
        a[0].feeBPS = 991;
        _assertRevertsAndRefundable(
            _feeHook(INJ, MIN_OUT, a), abi.encodeWithSelector(AffiliateFees.AffiliateFeeTooHigh.selector, 1001)
        );
    }

    // FT-16
    function test_Fee_SelfAsAffiliate_RevertsAndRefundable() public {
        Affiliate[] memory a = _affiliates();
        a[1].recipient = address(fwd);
        _assertSwapOnlyRevertsAndRefundable(
            _feeSwapOnlyHook(INJ, MIN_OUT, a), abi.encodeWithSelector(AffiliateFees.InvalidAffiliate.selector)
        );
    }

    // FT-16
    function test_Fee_AffiliateRejectsInj_RevertsAndRefundable() public {
        skipFees = address(new RejectsNative());
        _assertRevertsAndRefundable(
            _feeHook(INJ, MIN_OUT, _affiliates()),
            abi.encodeWithSelector(IInboundForwarder.NativeTransferFailed.selector)
        );
        assertEq(partner.balance, 0);
    }

    function test_Fee_ZeroAmountsSkipped() public {
        skipFees = address(new RejectsNative()); // would revert if it were paid
        Affiliate[] memory a = _affiliates();
        a[0].feeBPS = 0;
        vm.recordLogs();
        _run(_feeHook(INJ, 999, a)); // 10 bps of 999 floors to 0
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != AffiliateFeePaid.selector);
        }
        assertEq(ibc.lastAmount(), OUT);
    }

    // FT-17: the affiliate is the operator itself, so only the reentrancy guard can stop it.
    function test_Fee_Reentrancy_Rejected() public {
        ReentrantOperator r = new ReentrantOperator();
        InboundForwarder impl =
            new InboundForwarder(address(usdc), address(new MockCctp(usdc)), TOKEN_MESSENGER, address(r), INJ_DOMAIN);
        factory.upgradeForwarderImplementation(address(impl));
        vm.deal(address(fwd), 5 ether); // would be the prize
        skipFees = address(r);

        r.run(fwd, _message(address(fwd), _feeHook(INJ, MIN_OUT, _affiliates())));
        for (uint256 i; i < 7; ++i) {
            assertEq(r.errors(i), IInboundForwarder.Reentrancy.selector);
        }
        assertEq(address(r).balance, SKIP_FEE);
        assertEq(address(fwd).balance, 5 ether);
    }

    // FT-17
    function test_Fee_ParkedBalancesUntouched() public {
        usdc.mint(address(fwd), 777);
        vm.deal(address(fwd), 5 ether);
        _run(_feeHook(INJ, MIN_OUT, _affiliates()));
        assertEq(ibc.lastAmount(), OUT - SWAP_FEES);
        assertEq(usdc.balanceOf(address(fwd)), 777);
        assertEq(address(fwd).balance, 5 ether);
    }

    // FT-18: messages burned before the upgrade.
    function test_V1Route_RejectedAndRefundable() public {
        bytes memory inner = abi.encode(
            keccak256("skip.InboundForwarder.SwapRoute.v1"), CHANNEL, RECEIVER, MEMO, V1SwapParams(INJ, MARKET, MIN_OUT)
        );
        _assertRevertsAndRefundable(
            abi.encode(RELAYER_TAG, inner), abi.encodeWithSelector(IInboundForwarder.InvalidSwapRouteTag.selector)
        );
    }

    // FT-18
    function test_V1SwapOnly_RejectedAndRefundable() public {
        bytes memory inner = abi.encode(keccak256("skip.InboundForwarder.Swap.v1"), V1SwapParams(INJ, MARKET, MIN_OUT));
        _assertSwapOnlyRevertsAndRefundable(
            abi.encode(RELAYER_TAG, inner), abi.encodeWithSelector(IInboundForwarder.InvalidSwapOnlyTag.selector)
        );
    }

    struct V1SwapParams {
        address tokenOut;
        string marketId;
        uint256 minOut;
    }

    // FT-19
    function testFuzz_Fee_SplitsWholeOutput(uint256 minOut, uint256 extra, uint256 bps1, uint256 bps2) public {
        minOut = bound(minOut, 1, 1e30);
        extra = bound(extra, 0, 1e30);
        Affiliate[] memory a = _affiliates();
        a[0].feeBPS = bound(bps1, 0, 1000);
        a[1].feeBPS = bound(bps2, 0, 1000 - a[0].feeBPS);
        uint256 out = minOut + minOut * a[0].feeBPS / 10_000 + minOut * a[1].feeBPS / 10_000 + extra;
        swap.set(address(usdt), SPENT, out);
        _run(_feeHook(address(usdt), minOut, a));
        assertEq(ibc.lastAmount(), minOut + extra, "all of the surplus goes to the user");
        assertEq(ibc.lastAmount() + usdt.balanceOf(partner) + usdt.balanceOf(skipFees), out);
        assertEq(usdt.balanceOf(address(fwd)), 0);
    }

    // FT-20: shared with the off-chain encoders.
    function test_HookDataEncoding_Frozen() public {
        Affiliate[] memory a = new Affiliate[](2);
        a[0] = Affiliate(0x1111111111111111111111111111111111111111, 40);
        a[1] = Affiliate(0x2222222222222222222222222222222222222222, 10);
        IInboundForwarder.SwapParams memory p = _params(INJ, 123_456_789, a);
        p.marketId = "0x0f6ee483a7f7f633fe6e3f03d34e01e129b5a5023eb7b0fe1e8a56e5ac8779a6";

        bytes memory route =
            abi.encode(RELAYER_TAG, abi.encode(fwd.SWAP_ROUTE_TAG(), "channel-1", "cosmos1r", bytes("{}"), p));
        assertEq(route.length, 864);
        assertEq(keccak256(route), 0x839fbcfcdcf49b7dafdcfb835e3789697400a18ac395ae042b4945fa37eb5ea1);
        bytes memory swapOnly = abi.encode(RELAYER_TAG, abi.encode(fwd.SWAP_ONLY_TAG(), p));
        assertEq(swapOnly.length, 576);
        assertEq(keccak256(swapOnly), 0x153f579f67431aba5e8f8a5340893f65806d9546781572f2f57a5b07623b4bdd);

        // The contract reads that encoding back as intended.
        swap.set(INJ, SPENT, 200e6);
        _run(route);
        assertEq(swap.lastMarketId(), p.marketId);
        assertEq(ibc.lastChannel(), "channel-1");
        assertEq(a[0].recipient.balance, 493_827);
        assertEq(a[1].recipient.balance, 123_456);
        assertEq(ibc.lastAmount(), 200e6 - 617_283);
    }

    // ── mintAndSwap: swap only, output paid to refundRecipient ──

    function test_SwapOnly_Inj_PaysRefundRecipient() public {
        bytes memory message = _message(address(fwd), _swapOnlyHook(INJ, MIN_OUT));
        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapExecuted(NONCE, INJ, MARKET, SPENT, OUT, MINTED - SPENT);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapDelivered(NONCE, user, INJ, OUT);
        vm.recordLogs();
        vm.prank(operator);
        fwd.mintAndSwap(message, "");

        assertEq(user.balance, OUT);
        assertEq(address(fwd).balance, 0);
        assertEq(usdc.balanceOf(address(fwd)), 0);
        assertEq(usdc.balanceOf(user), MINTED - SPENT, "unspent USDC returned with the output");
        assertEq(ibc.seq(), 0, "nothing sent over IBC");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 returned;
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != IBCTransferSent.selector, "no IBCTransferSent");
            assertTrue(logs[i].topics[0] != Refunded.selector, "no Refunded");
            if (logs[i].topics[0] == UnspentReturned.selector) {
                returned++;
                assertEq(abi.decode(logs[i].data, (uint256)), MINTED - SPENT);
            }
        }
        assertEq(returned, 1, "one UnspentReturned");
    }

    function test_SwapOnly_Erc20_PaysRefundRecipient() public {
        swap.set(address(usdt), MINTED, 998_000);
        _runSwapOnly(_swapOnlyHook(address(usdt), 990_000));
        assertEq(usdt.balanceOf(user), 998_000);
        assertEq(usdt.balanceOf(address(fwd)), 0);
        assertEq(ibc.seq(), 0);
    }

    function test_SwapOnly_CallsSwapPrecompileWithExactArgs() public {
        _runSwapOnly(_swapOnlyHook(INJ, MIN_OUT));
        assertEq(swap.lastTokenIn(), address(usdc));
        assertEq(swap.lastMarketId(), MARKET);
        assertEq(swap.lastAmountIn(), MINTED);
        assertEq(swap.lastMinOut(), MIN_OUT);
        assertEq(swap.lastRecipient(), address(fwd));
        assertEq(swap.lastDeadline(), 0);
    }

    function test_SwapOnly_ParkedBalancesUntouched() public {
        usdc.mint(address(fwd), 777);
        vm.deal(address(fwd), 5 ether);
        _runSwapOnly(_swapOnlyHook(INJ, MIN_OUT));
        assertEq(user.balance, OUT);
        assertEq(address(fwd).balance, 5 ether);
        assertEq(usdc.balanceOf(address(fwd)), 777, "only this call's unspent USDC is refunded");
        assertEq(usdc.balanceOf(user), MINTED - SPENT);
    }

    /// @dev Same as mintAndSwapRoute: a swap that fails with a reason refunds the minted USDC.
    function test_SwapOnly_SwapFailure_RefundsMintedUsdc() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        bytes memory message = _message(address(fwd), _swapOnlyHook(INJ, MIN_OUT));
        vm.expectEmit(true, true, true, true, address(fwd));
        emit SwapFailed(NONCE, MARKET, abi.encodeWithSignature("Error(string)", "swap output below minimum"));
        vm.expectEmit(true, true, true, true, address(fwd));
        emit Refunded(NONCE, user, MINTED, IInboundForwarder.RefundKind.SwapFailed);
        vm.prank(operator);
        fwd.mintAndSwap(message, "");
        assertEq(usdc.balanceOf(user), MINTED);
        assertEq(user.balance, 0);
    }

    function test_SwapOnly_SwapFailureWithoutReason_RollsBackMint() public {
        swap.setFailure(MockSwapPrecompile.Failure.OutOfGas);
        _assertSwapOnlyRevertsAndRefundable(
            _swapOnlyHook(INJ, MIN_OUT), abi.encodeWithSelector(IInboundForwarder.SwapFailedWithoutReason.selector)
        );
    }

    function test_SwapOnly_OutputBelowMinOut_Reverts() public {
        swap.set(INJ, SPENT, MIN_OUT - 1);
        _assertSwapOnlyRevertsAndRefundable(
            _swapOnlyHook(INJ, MIN_OUT),
            abi.encodeWithSelector(IInboundForwarder.SwapOutputBelowMinimum.selector, MIN_OUT - 1, MIN_OUT)
        );
        assertEq(user.balance, 0);
    }

    /// @dev A refundRecipient that rejects INJ rolls the whole call back, mint included. The message stays usable,
    ///      so the operator can still return the USDC through mintAndRefund.
    function test_SwapOnly_NativeRejected_RollsBack() public {
        address rejecter = address(new RejectsNative());
        InboundForwarder f = _deploy(rejecter);
        bytes memory message = _message(address(f), _swapOnlyHook(INJ, MIN_OUT));
        vm.startPrank(operator);
        vm.expectRevert(IInboundForwarder.NativeTransferFailed.selector);
        f.mintAndSwap(message, "");
        assertEq(usdc.balanceOf(address(f)), 0, "mint rolled back");
        assertEq(address(f).balance, 0, "swap rolled back");

        f.mintAndRefund(message, "");
        assertEq(usdc.balanceOf(rejecter), MINTED);
    }

    function test_SwapOnly_ZeroMinOut_Reverts() public {
        _assertSwapOnlyRevertsAndRefundable(
            _swapOnlyHook(INJ, 0), abi.encodeWithSelector(IInboundForwarder.InvalidSwapParams.selector)
        );
    }

    function test_SwapOnly_UsdcAsOutput_Reverts() public {
        _assertSwapOnlyRevertsAndRefundable(
            _swapOnlyHook(address(usdc), MIN_OUT), abi.encodeWithSelector(IInboundForwarder.InvalidSwapParams.selector)
        );
    }

    function test_SwapOnly_OnlyOperator() public {
        bytes memory message = _message(address(fwd), _swapOnlyHook(INJ, MIN_OUT));
        vm.expectRevert(IInboundForwarder.NotOperator.selector);
        fwd.mintAndSwap(message, "");
    }

    function test_SwapOnly_ReplayReverts() public {
        bytes memory message = _message(address(fwd), _swapOnlyHook(INJ, MIN_OUT));
        vm.startPrank(operator);
        fwd.mintAndSwap(message, "");
        vm.expectRevert(IInboundForwarder.ReceiveFailed.selector);
        fwd.mintAndSwap(message, "");
    }

    // ── the three hookData shapes never cross entry points ──

    function test_SwapOnlyTag_Frozen() public {
        assertEq(fwd.SWAP_ONLY_TAG(), keccak256("skip.InboundForwarder.Swap.v2"));
        assertEq(fwd.SWAP_ONLY_TAG(), 0x8ec7759592e0e9d9fae0c91c344ea626c454b8dbe529d5d84dcb0ad300ea44a6);
        assertTrue(fwd.SWAP_ONLY_TAG() != fwd.SWAP_ROUTE_TAG());
    }

    /// @dev A swap route must not be executed as swap only: its output belongs on the IBC route, not on Injective.
    function test_MintAndSwap_RejectsSwapRouteHook() public {
        _assertSwapOnlyRevertsAndRefundable(
            _hook(INJ, MIN_OUT), abi.encodeWithSelector(IInboundForwarder.InvalidSwapOnlyTag.selector)
        );
    }

    function test_MintAndSwap_RejectsPlainHook() public {
        _assertSwapOnlyRevertsAndRefundable(
            _plainHook(), abi.encodeWithSelector(IInboundForwarder.InvalidSwapOnlyTag.selector)
        );
    }

    function test_MintAndSwap_RejectsShortInner() public {
        _assertSwapOnlyRevertsAndRefundable(
            abi.encode(RELAYER_TAG, hex"deadbeef"),
            abi.encodeWithSelector(IInboundForwarder.InvalidSwapOnlyTag.selector)
        );
    }

    function test_MintAndSwapRoute_RejectsSwapOnlyHook() public {
        _assertRevertsAndRefundable(
            _swapOnlyHook(INJ, MIN_OUT), abi.encodeWithSelector(IInboundForwarder.InvalidSwapRouteTag.selector)
        );
    }

    function test_MintAndRoute_RejectsSwapOnlyHook() public {
        bytes memory message = _message(address(fwd), _swapOnlyHook(INJ, MIN_OUT));
        vm.prank(operator);
        vm.expectRevert();
        fwd.mintAndRoute(message, "");
        assertEq(usdc.balanceOf(address(fwd)), 0);
        assertEq(ibc.seq(), 0);
    }

    /// @dev An empty route is no longer a way to ask for swap only; mintAndSwapRoute rejects it like any broken route.
    function test_MintAndSwapRoute_EmptyRouteReverts() public {
        _assertRevertsAndRefundable(
            _swapHook("", "", _params(INJ, MIN_OUT)), abi.encodeWithSelector(IInboundForwarder.EmptyHookRoute.selector)
        );
    }

    // ── hookData ──

    function test_SwapRouteTag_Frozen() public {
        assertEq(fwd.SWAP_ROUTE_TAG(), keccak256("skip.InboundForwarder.SwapRoute.v2"));
        assertEq(fwd.SWAP_ROUTE_TAG(), 0xf6d22115db96e48a35e599869a4559a3c4392bc029ad3b0431f56cafedba3446);
    }

    function test_PlainHook_Reverts() public {
        _assertRevertsAndRefundable(
            _plainHook(), abi.encodeWithSelector(IInboundForwarder.InvalidSwapRouteTag.selector)
        );
    }

    /// @dev The other direction: mintAndRoute must never forward unswapped USDC for a swap message.
    function test_MintAndRoute_RejectsSwapHook() public {
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));
        vm.prank(operator);
        vm.expectRevert();
        fwd.mintAndRoute(message, "");
        assertEq(ibc.seq(), 0);
    }

    function test_ShortInner_Reverts() public {
        _assertRevertsAndRefundable(
            abi.encode(RELAYER_TAG, hex"deadbeef"),
            abi.encodeWithSelector(IInboundForwarder.InvalidSwapRouteTag.selector)
        );
    }

    function test_EmptyRoute_Reverts() public {
        bytes memory err = abi.encodeWithSelector(IInboundForwarder.EmptyHookRoute.selector);
        bytes memory noChannel = _message(address(fwd), _swapHook("", RECEIVER, _params(INJ, MIN_OUT)));
        vm.prank(operator);
        vm.expectRevert(err);
        fwd.mintAndSwapRoute(noChannel, "");
        _assertRevertsAndRefundable(_swapHook(CHANNEL, "", _params(INJ, MIN_OUT)), err);
    }

    function test_ZeroMinOut_Reverts() public {
        _assertRevertsAndRefundable(_hook(INJ, 0), abi.encodeWithSelector(IInboundForwarder.InvalidSwapParams.selector));
    }

    function test_UsdcAsOutput_Reverts() public {
        _assertRevertsAndRefundable(
            _hook(address(usdc), MIN_OUT), abi.encodeWithSelector(IInboundForwarder.InvalidSwapParams.selector)
        );
    }

    // ── access and binding ──

    function test_OnlyOperator() public {
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));
        vm.expectRevert(IInboundForwarder.NotOperator.selector);
        fwd.mintAndSwapRoute(message, "");
    }

    function test_RejectsWrongRecipient() public {
        bytes memory message = _message(address(0xDEAD), _hook(INJ, MIN_OUT));
        vm.prank(operator);
        vm.expectRevert(IInboundForwarder.WrongRecipient.selector);
        fwd.mintAndSwapRoute(message, "");
    }

    function test_RejectsGenericMessage() public {
        bytes memory route = _message(address(fwd), _hook(INJ, MIN_OUT));
        bytes memory swapOnly = _message(address(fwd), _swapOnlyHook(INJ, MIN_OUT));
        assembly {
            mstore(add(add(route, 32), 76), 0xBAD)
            mstore(add(add(swapOnly, 32), 76), 0xBAD)
        }
        vm.prank(operator);
        vm.expectRevert(IInboundForwarder.NotBurnMessage.selector);
        fwd.mintAndSwapRoute(route, "");
        vm.prank(operator);
        vm.expectRevert(IInboundForwarder.NotBurnMessage.selector);
        fwd.mintAndSwap(swapOnly, "");
    }

    function test_ReplayReverts() public {
        bytes memory message = _message(address(fwd), _hook(INJ, MIN_OUT));
        // Single pranks: the IBC mock's native debit pranks too, which a startPrank would block.
        vm.prank(operator);
        fwd.mintAndSwapRoute(message, "");
        vm.expectRevert(IInboundForwarder.ReceiveFailed.selector);
        vm.prank(operator);
        fwd.mintAndSwapRoute(message, "");
    }

    // ── refundToken: swapped tokens an IBC ack error or timeout returned ──

    function test_RefundToken_Inj() public {
        vm.deal(address(fwd), 3 ether);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit TokenRefunded(INJ, user, 2 ether);
        vm.prank(operator);
        fwd.refundToken(INJ, 2 ether);
        assertEq(user.balance, 2 ether);
        assertEq(address(fwd).balance, 1 ether);
    }

    function test_RefundToken_Erc20() public {
        usdt.mint(address(fwd), 500);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit TokenRefunded(address(usdt), user, 500);
        vm.prank(operator);
        fwd.refundToken(address(usdt), 500);
        assertEq(usdt.balanceOf(user), 500);
    }

    /// @dev USDC keeps its single refund path, so Refunded stays the complete record of USDC refunds.
    function test_RefundToken_RejectsUsdc() public {
        usdc.mint(address(fwd), 1);
        vm.prank(operator);
        vm.expectRevert(IInboundForwarder.UseUsdcRefund.selector);
        fwd.refundToken(address(usdc), 1);
    }

    function test_RefundToken_RejectsZeroAndMissingBalance() public {
        vm.startPrank(operator);
        vm.expectRevert(IInboundForwarder.ZeroAmount.selector);
        fwd.refundToken(INJ, 0);
        vm.expectRevert(IInboundForwarder.MissingBalance.selector);
        fwd.refundToken(INJ, 1);
        vm.expectRevert(IInboundForwarder.MissingBalance.selector);
        fwd.refundToken(address(usdt), 1);
    }

    function test_RefundToken_NativeRejected_Reverts() public {
        InboundForwarder f = _deploy(address(new RejectsNative()));
        vm.deal(address(f), 1 ether);
        vm.prank(operator);
        vm.expectRevert(IInboundForwarder.NativeTransferFailed.selector);
        f.refundToken(INJ, 1 ether);
        assertEq(address(f).balance, 1 ether);
    }

    function test_RefundToken_OnlyOperator() public {
        vm.deal(address(fwd), 1 ether);
        vm.expectRevert(IInboundForwarder.NotOperator.selector);
        fwd.refundToken(INJ, 1 ether);
    }
}
