// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, Vm, stdError} from "forge-std/Test.sol";
import {Ownable} from "openzeppelin-contracts/access/Ownable.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/utils/ReentrancyGuard.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";

import "../script/Config.sol";
import {DeployOutboundSwapperScript} from "../script/DeployOutboundSwapper.s.sol";
import {OutboundSwapper} from "../src/OutboundSwapper.sol";
import {OutboundForwarder} from "../src/OutboundForwarder.sol";
import {OutboundForwarderFactory} from "../src/OutboundForwarderFactory.sol";
import {ICCTPV2Relayer} from "../src/interfaces/ICCTPV2Relayer.sol";
import {IOutboundSwapper} from "../src/interfaces/IOutboundSwapper.sol";
import {ISwapModule} from "../src/interfaces/ISwapModule.sol";
import {Affiliate, AffiliateFees} from "../src/libraries/AffiliateFees.sol";
import {ForceSend, MockToken, MockSwapPrecompile} from "./mocks/SwapMocks.sol";
import {MockCCTPV2Relayer} from "./OutboundForwarderFactory.t.sol";

/// @dev Cannot receive INJ.
contract RejectsInj {}

/// @dev Owns a swapper and calls back into all three of its functions when it receives INJ.
contract Reenterer {
    OutboundSwapper public swapper;
    bytes4[3] public errors;
    bool public entered;

    constructor(address usdc, address relayer) {
        swapper = new OutboundSwapper(usdc, relayer);
    }

    receive() external payable {
        if (entered) return;
        entered = true;
        IOutboundSwapper.SwapParams memory s = IOutboundSwapper.SwapParams("m", 1, 1, 1, new Affiliate[](0));
        IOutboundSwapper.BurnParams memory b = IOutboundSwapper.BurnParams(0, 0, 0, 1, 0, 1000, "");
        _try(0, 1, abi.encodeCall(OutboundSwapper.swapAndRequestTransfer, (s, b)));
        _try(1, 0, abi.encodeCall(OutboundSwapper.onIBCTransfer, ("", "", address(0), 1, address(swapper), "")));
        _try(2, 0, abi.encodeCall(OutboundSwapper.refund, (address(0), address(this), 1)));
    }

    function _try(uint256 i, uint256 value, bytes memory data) private {
        (bool ok, bytes memory ret) = address(swapper).call{value: value}(data);
        errors[i] = ok ? bytes4(0) : bytes4(ret);
    }
}

contract DeployHarness is DeployOutboundSwapperScript {
    function _isDevEnv() internal pure override returns (bool) {
        return true;
    }

    function _isLocalEnv() internal pure override returns (bool) {
        return false;
    }
}

/// @dev Runs the script from the address it is etched at; startBroadcast does not work under a prank.
contract ScriptRunner {
    function run(DeployOutboundSwapperScript script) external returns (OutboundSwapper) {
        return script.run();
    }
}

contract OutboundSwapperTest is Test {
    address constant SWAP = 0x0000000000000000000000000000000000000068;
    address constant HOOK = 0x0000000000000000000000000000000000000069;
    address constant INJ = address(0);
    string constant MARKET = "0xa8c14f892f7f7d2516442220a05b652d5afee3f57a5495981dfad7c99ef78e84";

    uint256 constant AMOUNT_IN = 10 ether;
    uint256 constant OUT = 100e6;
    uint256 constant MIN_OUT = 99e6;
    uint256 constant FEE = 1e6;
    uint256 constant MAX_FEE = 5e5;
    uint256 constant DEADLINE = 1_800_000_000;
    uint32 constant FINALITY = 1000;
    uint32 constant DEST_DOMAIN = 5;
    bytes32 constant MINT_RECIPIENT = bytes32(uint256(0xBEEF));
    bytes32 constant DEST_CALLER = bytes32(uint256(0xCA11));

    address owner = address(0x0113);
    address user = address(0xABCD);
    address refundTo = address(0x4EF0);
    address forwarder = address(0xF0F0);
    address partner = address(0xAF01);
    address skipFees = address(0xAF02);

    MockToken usdc;
    MockToken tin;
    MockToken other;
    MockSwapPrecompile swap = MockSwapPrecompile(SWAP);
    MockCCTPV2Relayer relayer;
    OutboundSwapper swapper;

    function setUp() public {
        usdc = new MockToken("USDC");
        tin = new MockToken("TIN");
        other = new MockToken("OTHER");
        vm.etch(SWAP, address(new MockSwapPrecompile()).code);
        vm.allowCheatcodes(SWAP);
        relayer = new MockCCTPV2Relayer(IERC20(address(usdc)));
        vm.prank(owner);
        swapper = new OutboundSwapper(address(usdc), address(relayer));
        swap.set(address(usdc), AMOUNT_IN, OUT);
    }

    // ── helpers ──

    /// @dev Bank-style credit: INJ arrives without calling the recipient.
    function _credit(address token, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (token == INJ) {
            vm.deal(address(this), amount);
            new ForceSend{value: amount}(payable(to));
        } else {
            MockToken(token).mint(to, amount);
        }
    }

    function _balance(address token, address who) internal view returns (uint256) {
        return token == INJ ? who.balance : IERC20(token).balanceOf(who);
    }

    function _payload(address fwd, uint256 minOut, address refundRecipient) internal pure returns (bytes memory) {
        return _payload(fwd, minOut, refundRecipient, new Affiliate[](0));
    }

    function _payload(address fwd, uint256 minOut, address refundRecipient, Affiliate[] memory affiliates)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(fwd, MARKET, minOut, refundRecipient, affiliates);
    }

    /// @dev 40 bps to the partner, 10 bps to Skip.
    function _affiliates() internal view returns (Affiliate[] memory a) {
        a = new Affiliate[](2);
        a[0] = Affiliate(partner, 40);
        a[1] = Affiliate(skipFees, 10);
    }

    function _hook(address token, uint256 amount, bytes memory payload) internal returns (bytes memory) {
        vm.prank(HOOK);
        return swapper.onIBCTransfer("channel-1", "cosmos1sender", token, amount, address(swapper), payload);
    }

    /// @dev What the chain does: credit the packet, then call the hook.
    function _receiveIBC(address token, uint256 amount) internal returns (bytes memory) {
        _credit(token, address(swapper), amount);
        return _hook(token, amount, _payload(forwarder, MIN_OUT, refundTo));
    }

    function _swapParams() internal pure returns (IOutboundSwapper.SwapParams memory) {
        return IOutboundSwapper.SwapParams({
            marketId: MARKET, amountIn: AMOUNT_IN, minOut: MIN_OUT, deadline: DEADLINE, affiliates: new Affiliate[](0)
        });
    }

    function _burnParams() internal pure returns (IOutboundSwapper.BurnParams memory) {
        return IOutboundSwapper.BurnParams({
            destinationDomain: DEST_DOMAIN,
            mintRecipient: MINT_RECIPIENT,
            destinationCaller: DEST_CALLER,
            feeAmount: FEE,
            maxFee: MAX_FEE,
            minFinalityThreshold: FINALITY,
            hookData: hex"c0ffee"
        });
    }

    function _direct(address from, uint256 value) internal {
        vm.deal(from, value);
        vm.prank(from);
        swapper.swapAndRequestTransfer{value: value}(_swapParams(), _burnParams());
    }

    function _directReverts(
        IOutboundSwapper.SwapParams memory s,
        IOutboundSwapper.BurnParams memory b,
        uint256 value,
        bytes memory err
    ) internal {
        vm.deal(user, value);
        vm.expectRevert(err);
        vm.prank(user);
        swapper.swapAndRequestTransfer{value: value}(s, b);
        assertEq(user.balance, value, "INJ back with the user");
        assertEq(relayer.callCount(), 0);
    }

    /// @dev The revert alone cannot show a check ran before the swap: it also rolls back the mock's records.
    function _expectSwapNeverCalled() internal {
        vm.expectCall(SWAP, abi.encodeWithSelector(ISwapModule.swapExactInputV2.selector), 0);
    }

    // ── hook ──

    // SH-01, FT-05, FT-06
    function test_Hook_Inj_PaysForwarder() public {
        _checkHook(INJ);
    }

    // SH-02
    function test_Hook_Erc20_PaysForwarder() public {
        _checkHook(address(tin));
    }

    function _checkHook(address token) internal {
        _credit(token, address(swapper), AMOUNT_IN);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.SwapExecuted(token, MARKET, AMOUNT_IN, OUT, 0);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.SwapForwarded(forwarder, OUT);
        bytes memory ret = _hook(token, AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo));

        assertEq(ret, abi.encode(forwarder, OUT));
        assertEq(usdc.balanceOf(forwarder), OUT);
        assertEq(usdc.balanceOf(address(swapper)), 0);
        assertEq(_balance(token, address(swapper)), 0);
        assertEq(relayer.callCount(), 0, "no burn on the IBC path");

        assertEq(swap.lastTokenIn(), token);
        assertEq(swap.lastMarketId(), MARKET);
        assertEq(swap.lastAmountIn(), AMOUNT_IN);
        assertEq(swap.lastMinOut(), MIN_OUT);
        assertEq(swap.lastRecipient(), address(swapper));
        assertEq(swap.lastDeadline(), 0);
        assertEq(swap.lastCaller(), address(swapper));
    }

    // SH-03: two packets reach the same undeployed forwarder; the operator then burns each reported amount.
    function test_Hook_UndeployedForwarder_ThenDeployAndBurn() public {
        address operator = address(0xA11CE);
        OutboundForwarder impl = new OutboundForwarder(address(usdc), address(relayer), operator);
        OutboundForwarderFactory factory = OutboundForwarderFactory(
            address(
                new ERC1967Proxy(
                    address(new OutboundForwarderFactory()),
                    abi.encodeCall(OutboundForwarderFactory.initialize, (address(impl)))
                )
            )
        );
        forwarder = factory.getForwarderAddress(user, DEST_DOMAIN, MINT_RECIPIENT);
        assertEq(forwarder.code.length, 0);

        (, uint256 out1) = abi.decode(_receiveIBC(INJ, AMOUNT_IN), (address, uint256));
        swap.set(address(usdc), AMOUNT_IN, OUT + 7e6);
        (, uint256 out2) = abi.decode(_receiveIBC(address(tin), AMOUNT_IN), (address, uint256));
        assertEq(usdc.balanceOf(forwarder), out1 + out2);

        OutboundForwarder f = OutboundForwarder(payable(factory.createForwarder(user, DEST_DOMAIN, MINT_RECIPIENT)));
        vm.prank(operator);
        f.requestTransferWithCaller(out1 - FEE, FEE, MAX_FEE, FINALITY, DEST_CALLER, "");
        vm.prank(operator);
        f.requestTransferWithCaller(out2 - FEE, FEE, MAX_FEE, FINALITY, DEST_CALLER, "");
        assertEq(usdc.balanceOf(forwarder), 0);
        assertEq(usdc.balanceOf(address(relayer)), out1 + out2);
    }

    // SH-04
    function test_Hook_OnlyChainCaller() public {
        _credit(INJ, address(swapper), AMOUNT_IN);
        _expectSwapNeverCalled();
        address[4] memory callers = [user, owner, SWAP, address(swapper)];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(IOutboundSwapper.NotIBCHook.selector);
            vm.prank(callers[i]);
            swapper.onIBCTransfer("", "", INJ, AMOUNT_IN, address(swapper), _payload(forwarder, MIN_OUT, refundTo));
        }
        assertEq(address(swapper).balance, AMOUNT_IN);
    }

    // SH-05: a packet that credited someone else must not spend what is parked here.
    function test_Hook_OtherReceiver_Reverts() public {
        _credit(INJ, address(swapper), AMOUNT_IN);
        _expectSwapNeverCalled();
        vm.expectRevert(IOutboundSwapper.InvalidReceiver.selector);
        vm.prank(HOOK);
        swapper.onIBCTransfer("", "", INJ, AMOUNT_IN, user, _payload(forwarder, MIN_OUT, refundTo));
        assertEq(address(swapper).balance, AMOUNT_IN);
    }

    // SH-06
    function test_Hook_AmountAboveBalance_Reverts() public {
        _expectSwapNeverCalled();
        bytes memory p = _payload(forwarder, MIN_OUT, refundTo);
        address[2] memory tokens = [INJ, address(tin)];
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(abi.encodeWithSelector(IOutboundSwapper.AmountMismatch.selector, AMOUNT_IN, 0));
            _hook(tokens[i], AMOUNT_IN, p);

            _credit(tokens[i], address(swapper), AMOUNT_IN);
            vm.expectRevert(abi.encodeWithSelector(IOutboundSwapper.AmountMismatch.selector, AMOUNT_IN + 1, AMOUNT_IN));
            _hook(tokens[i], AMOUNT_IN + 1, p);
        }
    }

    // SH-07: 1 wei left by anyone neither blocks later swaps nor gets spent.
    function test_Hook_StrayWeiDoesNotBlock() public {
        _credit(INJ, address(swapper), 1);
        _credit(address(tin), address(swapper), 1);
        _receiveIBC(INJ, AMOUNT_IN);
        _receiveIBC(address(tin), AMOUNT_IN);
        assertEq(usdc.balanceOf(forwarder), 2 * OUT);
        assertEq(address(swapper).balance, 1);
        assertEq(tin.balanceOf(address(swapper)), 1);
    }

    // SH-08
    function test_Hook_BadPayload_Reverts() public {
        _credit(INJ, address(swapper), AMOUNT_IN);
        _expectSwapNeverCalled();

        address[2] memory bad = [address(0), address(swapper)];
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(IOutboundSwapper.InvalidForwarder.selector);
            _hook(INJ, AMOUNT_IN, _payload(bad[i], MIN_OUT, refundTo));
            vm.expectRevert(IOutboundSwapper.InvalidRefundRecipient.selector);
            _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, bad[i]));
        }

        vm.expectRevert(bytes(""));
        _hook(INJ, AMOUNT_IN, "");
        vm.expectRevert(bytes(""));
        _hook(INJ, AMOUNT_IN, hex"deadbeef");
        assertEq(address(swapper).balance, AMOUNT_IN);
    }

    // ── direct ──

    // SH-09
    function test_Direct_SwapsAndBurns() public {
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.SwapExecuted(INJ, MARKET, AMOUNT_IN, OUT, 0);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.TransferRequested(OUT - FEE, FEE, MAX_FEE, FINALITY, DEST_CALLER);
        _direct(user, AMOUNT_IN);

        assertTrue(relayer.lastWasWithCaller());
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
        assertEq(relayer.lastDomain(), DEST_DOMAIN);
        assertEq(relayer.lastMintRecipient(), MINT_RECIPIENT);
        assertEq(relayer.lastBurnToken(), address(usdc));
        assertEq(relayer.lastFeeAmount(), FEE);
        assertEq(relayer.lastMaxFee(), MAX_FEE);
        assertEq(relayer.lastMinFinality(), FINALITY);
        assertEq(relayer.lastDestinationCaller(), DEST_CALLER);
        assertEq(relayer.lastHookData(), hex"c0ffee");
        assertEq(usdc.balanceOf(address(relayer)), OUT, "burn + fee == swap output");
        assertEq(usdc.allowance(address(swapper), address(relayer)), 0);
        assertEq(usdc.balanceOf(address(swapper)), 0);
        assertEq(address(swapper).balance, 0);

        assertEq(swap.lastTokenIn(), INJ);
        assertEq(swap.lastMarketId(), MARKET);
        assertEq(swap.lastAmountIn(), AMOUNT_IN);
        assertEq(swap.lastMinOut(), MIN_OUT);
        assertEq(swap.lastRecipient(), address(swapper));
        assertEq(swap.lastDeadline(), DEADLINE);
    }

    // SH-10: the requested amount must be exactly what was sent, even when INJ parked here would cover the gap.
    function test_Direct_AmountMustEqualValue() public {
        _credit(INJ, address(swapper), AMOUNT_IN);
        _expectSwapNeverCalled();
        uint256[3] memory values = [AMOUNT_IN - 1, AMOUNT_IN + 1, 0];
        for (uint256 i; i < 3; ++i) {
            _directReverts(
                _swapParams(),
                _burnParams(),
                values[i],
                abi.encodeWithSelector(IOutboundSwapper.AmountMismatch.selector, AMOUNT_IN, values[i])
            );
        }
        assertEq(address(swapper).balance, AMOUNT_IN);
    }

    // SH-16
    function test_Direct_InvalidTerms_RevertBeforeSwap() public {
        _expectSwapNeverCalled();

        IOutboundSwapper.SwapParams memory s = _swapParams();
        s.deadline = 0;
        _directReverts(s, _burnParams(), AMOUNT_IN, abi.encodeWithSelector(IOutboundSwapper.InvalidSwapParams.selector));

        s = _swapParams();
        s.minOut = 0;
        _directReverts(s, _burnParams(), AMOUNT_IN, abi.encodeWithSelector(IOutboundSwapper.InvalidSwapParams.selector));

        s = _swapParams();
        s.amountIn = 0;
        _directReverts(s, _burnParams(), 0, abi.encodeWithSelector(IOutboundSwapper.InvalidSwapParams.selector));

        IOutboundSwapper.BurnParams memory b = _burnParams();
        b.feeAmount = 0;
        _directReverts(_swapParams(), b, AMOUNT_IN, abi.encodeWithSelector(IOutboundSwapper.ZeroFee.selector));

        b = _burnParams();
        b.minFinalityThreshold = 1500;
        _directReverts(
            _swapParams(), b, AMOUNT_IN, abi.encodeWithSelector(IOutboundSwapper.InvalidFinalityThreshold.selector)
        );
    }

    // SH-16: known only after the swap, so the swap has to roll back.
    function test_Direct_FeesAboveOutput_RevertAll() public {
        IOutboundSwapper.BurnParams memory b = _burnParams();
        b.maxFee = 0;
        for (uint256 fee = OUT; fee <= OUT + 1; ++fee) {
            b.feeAmount = fee;
            _directReverts(
                _swapParams(),
                b,
                AMOUNT_IN,
                abi.encodeWithSelector(IOutboundSwapper.FeeExceedsSwapOutput.selector, OUT, fee)
            );
        }

        b = _burnParams();
        b.maxFee = OUT - FEE;
        _directReverts(_swapParams(), b, AMOUNT_IN, abi.encodeWithSelector(IOutboundSwapper.InvalidMaxFee.selector));
        assertEq(usdc.balanceOf(address(swapper)), 0);
    }

    // SH-17
    function test_Direct_RelayerRevert_RollsBackAll() public {
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);
        vm.mockCallRevert(
            address(relayer),
            abi.encodeWithSelector(ICCTPV2Relayer.requestCCTPTransferWithCaller.selector),
            "relayer down"
        );
        _directReverts(_swapParams(), _burnParams(), AMOUNT_IN, "relayer down");
        assertEq(address(swapper).balance, 0);
        assertEq(usdc.balanceOf(address(swapper)), 0);
        assertEq(usdc.allowance(address(swapper), address(relayer)), 0);
    }

    // ── affiliate fees ──

    uint256 constant PARTNER_FEE = MIN_OUT * 40 / 10_000;
    uint256 constant SKIP_FEE = MIN_OUT * 10 / 10_000;
    uint256 constant SWAP_FEES = PARTNER_FEE + SKIP_FEE;

    function _expectFeeEvents() internal {
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.AffiliateFeePaid(address(usdc), partner, PARTNER_FEE);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.AffiliateFeePaid(address(usdc), skipFees, SKIP_FEE);
    }

    // FT-04, FT-06
    function test_Fee_Hook() public {
        _credit(INJ, address(swapper), AMOUNT_IN);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.SwapExecuted(INJ, MARKET, AMOUNT_IN, OUT, 0); // before fees
        _expectFeeEvents();
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.SwapForwarded(forwarder, OUT - SWAP_FEES);
        bytes memory ret = _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo, _affiliates()));

        assertEq(ret, abi.encode(forwarder, OUT - SWAP_FEES));
        assertEq(usdc.balanceOf(partner), PARTNER_FEE);
        assertEq(usdc.balanceOf(skipFees), SKIP_FEE);
        assertEq(usdc.balanceOf(forwarder), OUT - SWAP_FEES);
        assertEq(usdc.balanceOf(address(swapper)), 0);
        assertEq(swap.lastMinOut(), MIN_OUT + SWAP_FEES);
        assertEq(swap.lastRecipient(), address(swapper));
    }

    // FT-07
    function test_Fee_Direct() public {
        IOutboundSwapper.SwapParams memory s = _swapParams();
        s.affiliates = _affiliates();
        vm.deal(user, AMOUNT_IN);
        vm.expectCall(address(usdc), abi.encodeCall(IERC20.approve, (address(relayer), OUT - SWAP_FEES)));
        _expectFeeEvents();
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.TransferRequested(OUT - SWAP_FEES - FEE, FEE, MAX_FEE, FINALITY, DEST_CALLER);
        vm.prank(user);
        swapper.swapAndRequestTransfer{value: AMOUNT_IN}(s, _burnParams());

        assertEq(relayer.lastTransferAmount(), OUT - SWAP_FEES - FEE);
        assertEq(relayer.lastFeeAmount(), FEE);
        assertEq(usdc.balanceOf(address(relayer)), OUT - SWAP_FEES);
        assertEq(usdc.balanceOf(partner), PARTNER_FEE);
        assertEq(usdc.balanceOf(skipFees), SKIP_FEE);
        assertEq(usdc.balanceOf(address(swapper)), 0);
        assertEq(usdc.allowance(address(swapper), address(relayer)), 0);
        assertEq(swap.lastMinOut(), MIN_OUT + SWAP_FEES);
    }

    // FT-08: the relay fee fits the swap output, but not once the affiliates are paid.
    function test_Fee_Direct_RelayFeeAboveNet_Reverts() public {
        IOutboundSwapper.SwapParams memory s = _swapParams();
        s.affiliates = _affiliates();
        IOutboundSwapper.BurnParams memory b = _burnParams();
        (b.feeAmount, b.maxFee) = (OUT - SWAP_FEES, 0);
        _directReverts(
            s,
            b,
            AMOUNT_IN,
            abi.encodeWithSelector(IOutboundSwapper.FeeExceedsSwapOutput.selector, OUT - SWAP_FEES, OUT - SWAP_FEES)
        );
        assertEq(usdc.balanceOf(partner), 0);
    }

    // FT-09
    function test_Fee_OutputMustCoverFeesToo() public {
        bytes memory p = _payload(forwarder, MIN_OUT, refundTo, _affiliates());
        uint256 grossMin = MIN_OUT + SWAP_FEES;
        _credit(INJ, address(swapper), AMOUNT_IN);
        swap.set(address(usdc), AMOUNT_IN, grossMin - 1);
        vm.expectRevert(
            abi.encodeWithSelector(IOutboundSwapper.SwapOutputBelowMinimum.selector, grossMin - 1, grossMin)
        );
        _hook(INJ, AMOUNT_IN, p);

        swap.set(address(usdc), AMOUNT_IN, grossMin);
        _hook(INJ, AMOUNT_IN, p);
        assertEq(usdc.balanceOf(forwarder), MIN_OUT, "the user still gets minOut");
    }

    // FT-10
    function test_Fee_ParkedFundsUntouched() public {
        _credit(INJ, address(swapper), 3 ether);
        usdc.mint(address(swapper), 7e6);
        tin.mint(address(swapper), 5 ether);
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);
        address[2] memory tokens = [INJ, address(tin)];
        for (uint256 i; i < 2; ++i) {
            _credit(tokens[i], address(swapper), AMOUNT_IN);
            _hook(tokens[i], AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo, _affiliates()));
            assertEq(_balance(tokens[i], refundTo), 1 ether);
        }
        assertEq(address(swapper).balance, 3 ether);
        assertEq(usdc.balanceOf(address(swapper)), 7e6);
        assertEq(tin.balanceOf(address(swapper)), 5 ether);
    }

    // FT-11: e.g. an affiliate on Circle's blocklist.
    function test_Fee_PaymentFailure_RevertsAll() public {
        vm.mockCallRevert(address(usdc), abi.encodeCall(IERC20.transfer, (skipFees, SKIP_FEE)), "blocked");
        _credit(INJ, address(swapper), AMOUNT_IN);
        vm.expectRevert("blocked");
        _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo, _affiliates()));
        assertEq(address(swapper).balance, AMOUNT_IN);

        IOutboundSwapper.SwapParams memory s = _swapParams();
        s.affiliates = _affiliates();
        _directReverts(s, _burnParams(), AMOUNT_IN, "blocked");
        assertEq(usdc.balanceOf(partner), 0);
        assertEq(usdc.balanceOf(forwarder), 0);
        assertEq(usdc.balanceOf(address(swapper)), 0);
    }

    // FT-12: 0 bps, and a share that floors to 0.
    function test_Fee_ZeroAmountsSkipped() public {
        Affiliate[] memory a = _affiliates();
        a[0].feeBPS = 0;
        _credit(INJ, address(swapper), AMOUNT_IN);
        vm.expectCall(address(usdc), abi.encodeWithSelector(IERC20.transfer.selector, partner), 0);
        vm.expectCall(address(usdc), abi.encodeWithSelector(IERC20.transfer.selector, skipFees), 0);
        vm.recordLogs();
        _hook(INJ, AMOUNT_IN, _payload(forwarder, 999, refundTo, a));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IOutboundSwapper.AffiliateFeePaid.selector);
        }
        assertEq(usdc.balanceOf(forwarder), OUT);
    }

    // FT-02, FT-03 through both entry points, before the swap runs.
    function test_Fee_BadAffiliates_RevertBeforeSwap() public {
        _expectSwapNeverCalled();
        _credit(INJ, address(swapper), AMOUNT_IN);
        IOutboundSwapper.SwapParams memory s = _swapParams();

        s.affiliates = _affiliates();
        s.affiliates[0].feeBPS = 991;
        bytes memory err = abi.encodeWithSelector(AffiliateFees.AffiliateFeeTooHigh.selector, 1001);
        _directReverts(s, _burnParams(), AMOUNT_IN, err);
        vm.expectRevert(err);
        _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo, s.affiliates));

        s.affiliates = _affiliates();
        s.affiliates[1].recipient = address(swapper);
        err = abi.encodeWithSelector(AffiliateFees.InvalidAffiliate.selector);
        _directReverts(s, _burnParams(), AMOUNT_IN, err);
        vm.expectRevert(err);
        _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo, s.affiliates));
        assertEq(address(swapper).balance, AMOUNT_IN);
    }

    // FT-19
    function testFuzz_Fee_SplitsWholeOutput(uint256 minOut, uint256 extra, uint256 bps1, uint256 bps2, uint256 parked)
        public
    {
        minOut = bound(minOut, 1, 1e30);
        extra = bound(extra, 0, 1e30);
        parked = bound(parked, 0, 1e30);
        Affiliate[] memory a = _affiliates();
        a[0].feeBPS = bound(bps1, 0, 1000);
        a[1].feeBPS = bound(bps2, 0, 1000 - a[0].feeBPS);
        uint256 out = minOut + minOut * a[0].feeBPS / 10_000 + minOut * a[1].feeBPS / 10_000 + extra;
        swap.set(address(usdc), AMOUNT_IN, out);
        usdc.mint(address(swapper), parked);

        _credit(INJ, address(swapper), AMOUNT_IN);
        _hook(INJ, AMOUNT_IN, _payload(forwarder, minOut, refundTo, a));
        assertEq(usdc.balanceOf(forwarder), minOut + extra, "all of the surplus goes to the user");
        assertEq(usdc.balanceOf(forwarder) + usdc.balanceOf(partner) + usdc.balanceOf(skipFees), out);
        assertEq(usdc.balanceOf(address(swapper)), parked);
    }

    // FT-20: shared with the off-chain encoders.
    function test_PayloadEncoding_Frozen() public {
        Affiliate[] memory a = new Affiliate[](2);
        a[0] = Affiliate(0x1111111111111111111111111111111111111111, 40);
        a[1] = Affiliate(0x2222222222222222222222222222222222222222, 10);
        address fwd = 0x3333333333333333333333333333333333333333;
        string memory market = "0x0f6ee483a7f7f633fe6e3f03d34e01e129b5a5023eb7b0fe1e8a56e5ac8779a6";
        bytes memory p = abi.encode(fwd, market, 123_456_789, 0x4444444444444444444444444444444444444444, a);
        assertEq(p.length, 448);
        assertEq(keccak256(p), 0xce4d932dd7d13d57550923ea8f923f55b34fc5a272938b36999935f813b95d53);

        // The contract reads that encoding back as intended.
        swap.set(address(usdc), AMOUNT_IN, 200e6);
        _credit(INJ, address(swapper), AMOUNT_IN);
        _hook(INJ, AMOUNT_IN, p);
        assertEq(swap.lastMarketId(), market);
        assertEq(usdc.balanceOf(a[0].recipient), 493_827);
        assertEq(usdc.balanceOf(a[1].recipient), 123_456);
        assertEq(usdc.balanceOf(fwd), 200e6 - 617_283);
    }

    // The payload without the affiliates field is not accepted.
    function test_Hook_PayloadWithoutAffiliates_Reverts() public {
        _credit(INJ, address(swapper), AMOUNT_IN);
        _expectSwapNeverCalled();
        vm.expectRevert(bytes(""));
        _hook(INJ, AMOUNT_IN, abi.encode(forwarder, MARKET, MIN_OUT, refundTo));
        assertEq(address(swapper).balance, AMOUNT_IN);
    }

    // ── only this call's deposit moves ──

    // SH-11
    function test_ParkedFundsUntouched() public {
        _credit(INJ, address(swapper), 3 ether);
        usdc.mint(address(swapper), 7e6);
        tin.mint(address(swapper), 5 ether);

        _direct(user, AMOUNT_IN);
        assertEq(relayer.lastTransferAmount(), OUT - FEE, "parked USDC is not burned");
        _receiveIBC(INJ, AMOUNT_IN);
        _receiveIBC(address(tin), AMOUNT_IN);

        assertEq(address(swapper).balance, 3 ether);
        assertEq(usdc.balanceOf(address(swapper)), 7e6);
        assertEq(tin.balanceOf(address(swapper)), 5 ether);
        assertEq(usdc.balanceOf(forwarder), 2 * OUT);
    }

    // SH-12
    function test_PartialFill_ReturnsOnlyThisDepositsRest() public {
        _credit(INJ, address(swapper), 3 ether);
        tin.mint(address(swapper), 5 ether);
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);

        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.SwapExecuted(INJ, MARKET, AMOUNT_IN - 1 ether, OUT, 1 ether);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.UnspentReturned(INJ, user, 1 ether);
        _direct(user, AMOUNT_IN);
        assertEq(user.balance, 1 ether);

        _receiveIBC(INJ, AMOUNT_IN);
        assertEq(refundTo.balance, 1 ether);

        _credit(address(tin), address(swapper), AMOUNT_IN);
        vm.expectEmit(true, true, true, true, address(swapper));
        emit IOutboundSwapper.UnspentReturned(address(tin), refundTo, 1 ether);
        _hook(address(tin), AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo));
        assertEq(tin.balanceOf(refundTo), 1 ether);

        assertEq(address(swapper).balance, 3 ether);
        assertEq(tin.balanceOf(address(swapper)), 5 ether);
    }

    // SH-13
    function test_ReturnRejected_RevertsAll() public {
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);
        address rejecter = address(new RejectsInj());

        _credit(INJ, address(swapper), AMOUNT_IN);
        vm.expectRevert(IOutboundSwapper.NativeTransferFailed.selector);
        _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, rejecter));
        assertEq(address(swapper).balance, AMOUNT_IN);

        vm.deal(rejecter, AMOUNT_IN);
        vm.expectRevert(IOutboundSwapper.NativeTransferFailed.selector);
        vm.prank(rejecter);
        swapper.swapAndRequestTransfer{value: AMOUNT_IN}(_swapParams(), _burnParams());
        assertEq(rejecter.balance, AMOUNT_IN);

        _credit(address(tin), address(swapper), AMOUNT_IN);
        vm.mockCallRevert(address(tin), abi.encodeWithSelector(IERC20.transfer.selector), "blocked");
        vm.expectRevert("blocked");
        _hook(address(tin), AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo));
        assertEq(tin.balanceOf(address(swapper)), AMOUNT_IN);
        assertEq(usdc.balanceOf(forwarder), 0);
    }

    // SH-14
    function test_Overspend_Reverts() public {
        _credit(INJ, address(swapper), 5 ether);
        tin.mint(address(swapper), 5 ether);
        swap.set(address(usdc), AMOUNT_IN + 1, OUT);

        _directReverts(_swapParams(), _burnParams(), AMOUNT_IN, stdError.arithmeticError);
        _credit(address(tin), address(swapper), AMOUNT_IN);
        vm.expectRevert(stdError.arithmeticError);
        _hook(address(tin), AMOUNT_IN, _payload(forwarder, MIN_OUT, refundTo));

        assertEq(address(swapper).balance, 5 ether);
        assertEq(tin.balanceOf(address(swapper)), AMOUNT_IN + 5 ether);
    }

    // SH-15
    function test_SwapFailures_RevertAll() public {
        bytes memory p = _payload(forwarder, MIN_OUT, refundTo);
        _credit(INJ, address(swapper), AMOUNT_IN);
        usdc.mint(address(swapper), AMOUNT_IN);

        vm.expectRevert(IOutboundSwapper.InvalidSwapParams.selector);
        _hook(address(usdc), AMOUNT_IN, p);

        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        vm.expectRevert("swap output below minimum");
        _hook(INJ, AMOUNT_IN, p);
        swap.setFailure(MockSwapPrecompile.Failure.OutOfGas);
        vm.expectRevert(bytes(""));
        _hook(INJ, AMOUNT_IN, p);
        swap.setFailure(MockSwapPrecompile.Failure.None);

        swap.set(address(usdc), AMOUNT_IN, MIN_OUT - 1);
        vm.expectRevert(abi.encodeWithSelector(IOutboundSwapper.SwapOutputBelowMinimum.selector, MIN_OUT - 1, MIN_OUT));
        _hook(INJ, AMOUNT_IN, p);

        // A market that pays some token other than USDC.
        swap.set(address(other), AMOUNT_IN, OUT);
        vm.expectRevert(abi.encodeWithSelector(IOutboundSwapper.SwapOutputBelowMinimum.selector, 0, MIN_OUT));
        _hook(INJ, AMOUNT_IN, p);

        vm.etch(SWAP, "");
        vm.expectRevert(bytes(""));
        _hook(INJ, AMOUNT_IN, p);

        assertEq(address(swapper).balance, AMOUNT_IN);
        assertEq(usdc.balanceOf(forwarder), 0);
        assertEq(other.balanceOf(forwarder), 0);
    }

    // SH-18
    function test_Reentrancy_Rejected() public {
        Reenterer r = new Reenterer(address(usdc), address(relayer));
        swapper = r.swapper();
        _credit(INJ, address(swapper), 3 ether); // would be the prize
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);

        _credit(INJ, address(swapper), AMOUNT_IN);
        _hook(INJ, AMOUNT_IN, _payload(forwarder, MIN_OUT, address(r)));

        assertTrue(r.entered());
        for (uint256 i; i < 3; ++i) {
            assertEq(r.errors(i), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        }
        assertEq(address(swapper).balance, 3 ether);
        assertEq(address(r).balance, 1 ether);
    }

    // SH-22
    function testFuzz_OnlyDepositMoves(
        uint256 amount,
        uint256 spend,
        uint256 out,
        uint256 parkedIn,
        uint256 parkedUsdc,
        uint8 path
    ) public {
        amount = bound(amount, 1, 1e30);
        spend = bound(spend, 0, amount);
        out = bound(out, FEE + MAX_FEE + 1, 1e30);
        parkedIn = bound(parkedIn, 0, 1e30);
        parkedUsdc = bound(parkedUsdc, 0, 1e30);
        address token = path % 3 == 0 ? address(tin) : INJ;
        bool direct = path % 3 == 2;

        _credit(token, address(swapper), parkedIn);
        usdc.mint(address(swapper), parkedUsdc);
        swap.set(address(usdc), spend, out);

        address payee = direct ? user : refundTo;
        if (direct) {
            IOutboundSwapper.SwapParams memory s = _swapParams();
            (s.amountIn, s.minOut) = (amount, out);
            vm.deal(user, amount);
            vm.prank(user);
            swapper.swapAndRequestTransfer{value: amount}(s, _burnParams());
            assertEq(usdc.balanceOf(address(relayer)), out);
        } else {
            _credit(token, address(swapper), amount);
            _hook(token, amount, _payload(forwarder, out, refundTo));
            assertEq(usdc.balanceOf(forwarder), out);
        }

        assertEq(_balance(token, address(swapper)), parkedIn, "parked input untouched");
        assertEq(usdc.balanceOf(address(swapper)), parkedUsdc, "parked USDC untouched");
        assertEq(_balance(token, payee), amount - spend, "spent + returned == deposit");
        assertEq(usdc.allowance(address(swapper), address(relayer)), 0);
    }

    // ── refund and admin ──

    // SH-19
    function test_Refund() public {
        _credit(INJ, address(swapper), 3 ether);
        tin.mint(address(swapper), 5 ether);
        usdc.mint(address(swapper), 7e6);

        address[3] memory tokens = [INJ, address(tin), address(usdc)];
        for (uint256 i; i < 3; ++i) {
            uint256 held = _balance(tokens[i], address(swapper));

            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, user));
            vm.prank(user);
            swapper.refund(tokens[i], user, held);

            vm.expectRevert(IOutboundSwapper.MissingBalance.selector);
            vm.prank(owner);
            swapper.refund(tokens[i], user, held + 1);

            vm.expectEmit(true, true, true, true, address(swapper));
            emit IOutboundSwapper.TokenRefunded(tokens[i], user, held - 1);
            vm.prank(owner);
            swapper.refund(tokens[i], user, held - 1);
            assertEq(_balance(tokens[i], user), held - 1);
            assertEq(_balance(tokens[i], address(swapper)), 1);
        }

        vm.expectRevert(IOutboundSwapper.ZeroAmount.selector);
        vm.prank(owner);
        swapper.refund(INJ, user, 0);

        vm.expectRevert(IOutboundSwapper.ZeroAddress.selector);
        vm.prank(owner);
        swapper.refund(INJ, address(0), 1);

        address rejecter = address(new RejectsInj());
        vm.expectRevert(IOutboundSwapper.NativeTransferFailed.selector);
        vm.prank(owner);
        swapper.refund(INJ, rejecter, 1);
    }

    // SH-20
    function test_ConstructorAndOwnership() public {
        assertEq(swapper.owner(), owner);
        assertEq(swapper.version(), 1);

        vm.expectRevert(IOutboundSwapper.ZeroAddress.selector);
        new OutboundSwapper(address(0), address(relayer));
        vm.expectRevert(IOutboundSwapper.ZeroAddress.selector);
        new OutboundSwapper(address(usdc), address(0));
        vm.expectRevert(IOutboundSwapper.UsdcMismatch.selector);
        new OutboundSwapper(address(tin), address(relayer));

        vm.prank(owner);
        swapper.transferOwnership(user);
        assertEq(swapper.owner(), owner, "unchanged until accepted");
        vm.prank(user);
        swapper.acceptOwnership();
        assertEq(swapper.owner(), user);
    }

    // SH-21
    function test_PlainInjAndUnknownCallsRejected() public {
        vm.deal(user, 2 ether);
        vm.prank(user);
        (bool ok,) = address(swapper).call{value: 1 ether}("");
        assertFalse(ok);
        vm.prank(user);
        (ok,) = address(swapper).call{value: 1 ether}(hex"deadbeef");
        assertFalse(ok);
        assertEq(address(swapper).balance, 0);
    }

    // SH-23
    function test_DeployScript() public {
        vm.chainId(CHAIN_INJECTIVE_TESTNET);
        vm.etch(PAYMENT_CONTRACT_INJECTIVE_TESTNET, hex"00");
        vm.mockCall(
            PAYMENT_CONTRACT_INJECTIVE_TESTNET, abi.encodeWithSignature("usdc()"), abi.encode(USDC_INJECTIVE_TESTNET)
        );
        DeployHarness script = new DeployHarness();

        // The broadcast signer in a test is tx.origin.
        vm.etch(tx.origin, type(ScriptRunner).runtimeCode);
        OutboundSwapper deployed = ScriptRunner(tx.origin).run(script);
        assertEq(deployed.owner(), tx.origin);
        assertEq(address(deployed.usdc()), USDC_INJECTIVE_TESTNET);
        assertEq(address(deployed.paymentContract()), PAYMENT_CONTRACT_INJECTIVE_TESTNET);

        // The signer is not the script's sender: stop instead of leaving `refund` with an unexpected owner.
        vm.expectRevert("swapper owner != deployer");
        script.run();
    }
}
