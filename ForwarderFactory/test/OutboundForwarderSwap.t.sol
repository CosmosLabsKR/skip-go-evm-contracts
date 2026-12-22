// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, Vm, stdError} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {OutboundForwarder} from "../src/OutboundForwarder.sol";
import {OutboundForwarderFactory} from "../src/OutboundForwarderFactory.sol";
import {IOutboundForwarder} from "../src/interfaces/IOutboundForwarder.sol";
import {ICCTPV2Relayer} from "../src/interfaces/ICCTPV2Relayer.sol";
import {ISwapModule} from "../src/interfaces/ISwapModule.sol";
import {MockToken, MockSwapPrecompile} from "./mocks/SwapMocks.sol";
import {MockCCTPV2Relayer} from "./OutboundForwarderFactory.t.sol";

/// @dev Stands in for a `sender` that cannot receive INJ.
contract RejectsNative {}

/// @dev A `sender` whose receive() burns all the gas it is given.
contract GasBurner {
    receive() external payable {
        while (true) {}
    }
}

contract OutboundForwarderSwapTest is Test {
    address constant SWAP = 0x0000000000000000000000000000000000000068;
    address constant INJ = address(0);
    string constant MARKET = "0x0611780ba69656949525013d947713300f56c37b6175e02f26bffa495c3208fe";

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
    bytes constant HOOK = hex"c0ffee";

    address operator = address(0xA11CE);
    address sender = address(0xABCD);

    MockToken usdc;
    MockToken tin;
    MockToken other;
    MockSwapPrecompile swap = MockSwapPrecompile(SWAP);
    MockCCTPV2Relayer relayer;
    OutboundForwarderFactory factory;
    OutboundForwarder fwd;

    function setUp() public {
        usdc = new MockToken("USDC");
        tin = new MockToken("TIN");
        other = new MockToken("OTHER");
        vm.etch(SWAP, address(new MockSwapPrecompile()).code);
        vm.allowCheatcodes(SWAP);

        relayer = new MockCCTPV2Relayer(IERC20(address(usdc)));
        OutboundForwarder impl = new OutboundForwarder(address(usdc), address(relayer), operator);
        factory = OutboundForwarderFactory(
            address(
                new ERC1967Proxy(
                    address(new OutboundForwarderFactory()),
                    abi.encodeCall(OutboundForwarderFactory.initialize, (address(impl)))
                )
            )
        );
        fwd = _deploy(sender);

        tin.mint(address(fwd), AMOUNT_IN);
        vm.deal(address(fwd), AMOUNT_IN);
        swap.set(address(usdc), AMOUNT_IN, OUT);
    }

    // ── helpers ──

    function _deploy(address sender_) internal returns (OutboundForwarder) {
        return OutboundForwarder(payable(factory.createForwarder(sender_, DEST_DOMAIN, MINT_RECIPIENT)));
    }

    function _params(address tokenIn) internal pure returns (IOutboundForwarder.SwapParams memory) {
        return IOutboundForwarder.SwapParams({
            tokenIn: tokenIn, marketId: MARKET, amountIn: AMOUNT_IN, minOut: MIN_OUT, deadline: DEADLINE
        });
    }

    function _swapAndSend(address tokenIn) internal {
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(tokenIn), FEE, MAX_FEE, FINALITY, HOOK);
    }

    function _expectRevertOnSwap(IOutboundForwarder.SwapParams memory p, bytes memory revertData) internal {
        vm.expectRevert(revertData);
        vm.prank(operator);
        fwd.swapAndRequestTransfer(p, FEE, MAX_FEE, FINALITY, HOOK);
    }

    /// @dev The revert alone cannot show the check ran before the swap: it also rolls back the mock's records.
    function _expectSwapNeverCalled() internal {
        vm.expectCall(SWAP, abi.encodeWithSelector(ISwapModule.swapExactInputV2.selector), 0);
    }

    // ── swap and transfer ──

    // OS-01
    function test_Erc20_SwapsAndRequestsTransfer() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.SwapExecuted(address(tin), MARKET, AMOUNT_IN, OUT, 0);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.TransferRequested(OUT - FEE, FEE, MAX_FEE, FINALITY, bytes32(0));
        _swapAndSend(address(tin));

        assertEq(relayer.lastTransferAmount(), OUT - FEE);
        assertEq(relayer.lastDomain(), DEST_DOMAIN);
        assertEq(relayer.lastMintRecipient(), MINT_RECIPIENT);
        assertEq(relayer.lastBurnToken(), address(usdc));
        assertEq(relayer.lastFeeAmount(), FEE);
        assertEq(relayer.lastMaxFee(), MAX_FEE);
        assertEq(relayer.lastMinFinality(), FINALITY);
        assertEq(relayer.lastHookData(), HOOK);
        assertFalse(relayer.lastWasWithCaller());
        assertEq(usdc.balanceOf(address(relayer)), OUT);
        assertEq(usdc.balanceOf(address(fwd)), 0);
        assertEq(tin.balanceOf(address(fwd)), 0);
    }

    // OS-02
    function test_Inj_SwapsAndRequestsTransfer() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.SwapExecuted(INJ, MARKET, AMOUNT_IN, OUT, 0);
        _swapAndSend(INJ);

        assertEq(address(fwd).balance, 0);
        assertEq(swap.lastTokenIn(), INJ);
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN, "other holdings untouched");
    }

    // OS-03
    function test_WithCaller_PassesDestinationCaller() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.TransferRequested(OUT - FEE, FEE, MAX_FEE, FINALITY, DEST_CALLER);
        vm.prank(operator);
        fwd.swapAndRequestTransferWithCaller(_params(address(tin)), FEE, MAX_FEE, FINALITY, DEST_CALLER, HOOK);

        assertTrue(relayer.lastWasWithCaller());
        assertEq(relayer.lastDestinationCaller(), DEST_CALLER);
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
        assertEq(relayer.lastHookData(), HOOK);
    }

    // OS-04
    function test_CallsSwapPrecompileWithExactArgs() public {
        _swapAndSend(address(tin));

        assertEq(swap.lastTokenIn(), address(tin));
        assertEq(swap.lastMarketId(), MARKET);
        assertEq(swap.lastAmountIn(), AMOUNT_IN);
        assertEq(swap.lastMinOut(), MIN_OUT);
        assertEq(swap.lastRecipient(), address(fwd));
        assertEq(swap.lastDeadline(), DEADLINE);
        assertEq(swap.lastCaller(), address(fwd));
    }

    // OS-05
    function test_ParkedBalancesUntouched() public {
        usdc.mint(address(fwd), 7e6);
        tin.mint(address(fwd), 3 ether);
        _swapAndSend(address(tin));

        assertEq(usdc.balanceOf(address(fwd)), 7e6, "parked USDC stays");
        assertEq(tin.balanceOf(address(fwd)), 3 ether, "parked tokenIn stays");
        assertEq(usdc.balanceOf(address(relayer)), OUT, "only the proceeds move");
    }

    // OS-06
    function test_PartialFill_ReturnsUnspentToSender() public {
        uint256 spent = AMOUNT_IN - 1 ether;
        swap.set(address(usdc), spent, OUT);

        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.SwapExecuted(address(tin), MARKET, spent, OUT, 1 ether);
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.UnspentReturned(address(tin), sender, 1 ether);
        _swapAndSend(address(tin));

        assertEq(tin.balanceOf(sender), 1 ether);
        assertEq(tin.balanceOf(address(fwd)), 0);
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
    }

    // OS-25
    function test_Inj_PartialFill_ReturnsUnspentToSender() public {
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);

        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.UnspentReturned(INJ, sender, 1 ether);
        _swapAndSend(INJ);

        assertEq(sender.balance, 1 ether);
        assertEq(address(fwd).balance, 0);
    }

    // OS-26: the unspent of this call only; tokenIn parked earlier stays.
    function test_PartialFill_ReturnsOnlyThisCallsUnspent() public {
        tin.mint(address(fwd), 3 ether);
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);
        _swapAndSend(address(tin));

        assertEq(tin.balanceOf(sender), 1 ether);
        assertEq(tin.balanceOf(address(fwd)), 3 ether);
    }

    // OS-27: a sender that rejects INJ does not block the transfer; the remainder stays and no event is emitted.
    function test_Inj_SenderRejects_TransferStillGoesThrough() public {
        OutboundForwarder f = _deploy(address(new RejectsNative()));
        vm.deal(address(f), AMOUNT_IN);
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);

        vm.recordLogs();
        vm.prank(operator);
        f.swapAndRequestTransfer(_params(INJ), FEE, MAX_FEE, FINALITY, HOOK);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IOutboundForwarder.UnspentReturned.selector, "no return event");
        }
        assertEq(address(f).balance, 1 ether);
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
    }

    // OS-30: a sender that burns gas cannot starve the transfer; the return is gas-capped.
    function test_Inj_SenderBurnsGas_TransferStillGoesThrough() public {
        OutboundForwarder f = _deploy(address(new GasBurner()));
        vm.deal(address(f), AMOUNT_IN);
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);

        vm.prank(operator);
        f.swapAndRequestTransfer{gas: 1_500_000}(_params(INJ), FEE, MAX_FEE, FINALITY, HOOK);

        assertEq(address(f).balance, 1 ether);
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
    }

    // OS-31: an ERC20 that refuses the return reverts the whole call.
    function test_Erc20ReturnFails_RevertsAll() public {
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);
        vm.mockCallRevert(address(tin), abi.encodeWithSelector(IERC20.transfer.selector), "blocked");
        _expectRevertOnSwap(_params(address(tin)), "blocked");

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
        assertEq(relayer.callCount(), 0);
    }

    // OS-28
    function test_FullFill_EmitsNoUnspentReturn() public {
        vm.recordLogs();
        _swapAndSend(address(tin));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IOutboundForwarder.UnspentReturned.selector, "no return event");
        }
        assertEq(tin.balanceOf(sender), 0);
    }

    // OS-29: a later revert takes the return back with it.
    function test_PartialFill_RelayerRevert_RollsBackReturn() public {
        swap.set(address(usdc), AMOUNT_IN - 1 ether, OUT);
        vm.mockCallRevert(
            address(relayer), abi.encodeWithSelector(ICCTPV2Relayer.requestCCTPTransfer.selector), "relayer down"
        );
        _expectRevertOnSwap(_params(address(tin)), "relayer down");

        assertEq(tin.balanceOf(sender), 0);
        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
    }

    // OS-07
    function test_AllowanceClearedAfterTransfer() public {
        _swapAndSend(address(tin));
        assertEq(usdc.allowance(address(fwd), address(relayer)), 0);
    }

    // ── failures: everything rolls back ──

    // OS-08
    function test_SwapFailure_Propagates() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        _expectRevertOnSwap(
            _params(address(tin)), abi.encodeWithSignature("Error(string)", "swap output below minimum")
        );

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
        assertEq(relayer.callCount(), 0);
    }

    // OS-09
    function test_SwapFailureWithoutReason_Reverts() public {
        swap.setFailure(MockSwapPrecompile.Failure.OutOfGas);
        vm.expectRevert(bytes(""));
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), FEE, MAX_FEE, FINALITY, HOOK);

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
    }

    // OS-10
    function test_OutputBelowMinOut_Reverts() public {
        swap.set(address(usdc), AMOUNT_IN, MIN_OUT - 1);
        _expectRevertOnSwap(
            _params(address(tin)),
            abi.encodeWithSelector(IOutboundForwarder.SwapOutputBelowMinimum.selector, MIN_OUT - 1, MIN_OUT)
        );
        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
    }

    // OS-11
    function test_NonUsdcOutput_Reverts() public {
        swap.set(address(other), AMOUNT_IN, OUT);
        _expectRevertOnSwap(
            _params(address(tin)),
            abi.encodeWithSelector(IOutboundForwarder.SwapOutputBelowMinimum.selector, 0, MIN_OUT)
        );

        assertEq(other.balanceOf(address(fwd)), 0);
        assertEq(other.balanceOf(address(relayer)), 0);
        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
    }

    // OS-12
    function test_Overspend_Reverts() public {
        tin.mint(address(fwd), 5 ether);
        swap.set(address(usdc), AMOUNT_IN + 1, OUT);
        _expectRevertOnSwap(_params(address(tin)), stdError.arithmeticError);

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN + 5 ether, "parked tokenIn protected");
    }

    // OS-13
    function test_FeeNotCleared_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IOutboundForwarder.FeeExceedsSwapOutput.selector, OUT, OUT));
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), OUT, 0, FINALITY, HOOK);

        vm.expectRevert(abi.encodeWithSelector(IOutboundForwarder.FeeExceedsSwapOutput.selector, OUT, OUT + 1));
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), OUT + 1, 0, FINALITY, HOOK);

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
    }

    // OS-14
    function test_MaxFeeNotBelowTransferAmount_Reverts() public {
        vm.expectRevert(IOutboundForwarder.InvalidMaxFee.selector);
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), FEE, OUT - FEE, FINALITY, HOOK);

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN, "swap rolled back");
        assertEq(usdc.balanceOf(address(fwd)), 0);
    }

    // OS-15
    function test_RelayerRevert_RollsBackSwap() public {
        vm.mockCallRevert(
            address(relayer), abi.encodeWithSelector(ICCTPV2Relayer.requestCCTPTransfer.selector), "relayer down"
        );
        _expectRevertOnSwap(_params(address(tin)), "relayer down");

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
        assertEq(usdc.balanceOf(address(fwd)), 0);
        assertEq(usdc.allowance(address(fwd), address(relayer)), 0);
    }

    // OS-16
    function test_SwapPrecompileMissing_Reverts() public {
        vm.etch(SWAP, "");
        vm.expectRevert();
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), FEE, MAX_FEE, FINALITY, HOOK);

        assertEq(tin.balanceOf(address(fwd)), AMOUNT_IN);
        assertEq(relayer.callCount(), 0);
    }

    // OS-19
    function test_Inj_SwapFailure_KeepsBalance() public {
        swap.setFailure(MockSwapPrecompile.Failure.BelowMinimum);
        _expectRevertOnSwap(_params(INJ), abi.encodeWithSignature("Error(string)", "swap output below minimum"));
        assertEq(address(fwd).balance, AMOUNT_IN);
    }

    // OS-19b: the native debit is a real transfer in the mock, so this proves INJ comes back on a late revert.
    function test_Inj_RelayerRevert_RestoresBalance() public {
        vm.mockCallRevert(
            address(relayer), abi.encodeWithSelector(ICCTPV2Relayer.requestCCTPTransfer.selector), "relayer down"
        );
        _expectRevertOnSwap(_params(INJ), "relayer down");

        assertEq(address(fwd).balance, AMOUNT_IN);
        assertEq(usdc.balanceOf(address(fwd)), 0);
    }

    // ── input validation ──

    // OS-17
    function test_InvalidSwapParams_Revert() public {
        bytes memory err = abi.encodeWithSelector(IOutboundForwarder.InvalidSwapParams.selector);
        _expectSwapNeverCalled();

        IOutboundForwarder.SwapParams memory p = _params(address(usdc));
        _expectRevertOnSwap(p, err);

        p = _params(address(tin));
        p.amountIn = 0;
        _expectRevertOnSwap(p, err);

        p = _params(address(tin));
        p.minOut = 0;
        _expectRevertOnSwap(p, err);

        p = _params(address(tin));
        p.amountIn = AMOUNT_IN + 1;
        _expectRevertOnSwap(p, err);
    }

    // OS-17
    function test_ZeroFeeAndBadFinality_RevertBeforeSwap() public {
        _expectSwapNeverCalled();
        vm.expectRevert(IOutboundForwarder.ZeroFee.selector);
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), 0, MAX_FEE, FINALITY, HOOK);

        vm.expectRevert(IOutboundForwarder.InvalidFinalityThreshold.selector);
        vm.prank(operator);
        fwd.swapAndRequestTransfer(_params(address(tin)), FEE, MAX_FEE, 1500, HOOK);
    }

    // OS-18
    function test_OnlyOperator() public {
        IOutboundForwarder.SwapParams memory p = _params(address(tin));

        vm.expectRevert(IOutboundForwarder.NotOperator.selector);
        fwd.swapAndRequestTransfer(p, FEE, MAX_FEE, FINALITY, HOOK);

        vm.expectRevert(IOutboundForwarder.NotOperator.selector);
        fwd.swapAndRequestTransferWithCaller(p, FEE, MAX_FEE, FINALITY, DEST_CALLER, HOOK);

        vm.expectRevert(IOutboundForwarder.NotOperator.selector);
        fwd.recoverNative();

        vm.expectRevert(IOutboundForwarder.NotOperator.selector);
        fwd.recoverNative(1);
    }

    // ── native recovery ──

    // OS-20
    function test_RecoverNative_All() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.Recovered(INJ, AMOUNT_IN);
        vm.prank(operator);
        fwd.recoverNative();

        assertEq(sender.balance, AMOUNT_IN);
        assertEq(address(fwd).balance, 0);

        vm.expectRevert(IOutboundForwarder.ZeroAmount.selector);
        vm.prank(operator);
        fwd.recoverNative();
    }

    // OS-21
    function test_RecoverNative_Partial() public {
        vm.prank(operator);
        fwd.recoverNative(4 ether);
        assertEq(sender.balance, 4 ether);
        assertEq(address(fwd).balance, AMOUNT_IN - 4 ether);

        vm.expectRevert(IOutboundForwarder.ZeroAmount.selector);
        vm.prank(operator);
        fwd.recoverNative(0);

        vm.expectRevert(IOutboundForwarder.NativeTransferFailed.selector);
        vm.prank(operator);
        fwd.recoverNative(AMOUNT_IN);
    }

    // OS-22
    function test_RecoverNative_SenderRejects_Reverts() public {
        OutboundForwarder f = _deploy(address(new RejectsNative()));
        vm.deal(address(f), 1 ether);

        vm.expectRevert(IOutboundForwarder.NativeTransferFailed.selector);
        vm.prank(operator);
        f.recoverNative();
        assertEq(address(f).balance, 1 ether);
    }

    // OS-23: INJ sent by a plain transfer is swappable like any other balance.
    function test_DirectNativeTransfer_AcceptedAndSwappable() public {
        vm.prank(operator);
        fwd.recoverNative();
        assertEq(address(fwd).balance, 0);

        vm.deal(address(this), AMOUNT_IN);
        (bool ok,) = address(fwd).call{value: AMOUNT_IN}("");
        assertTrue(ok);
        assertEq(address(fwd).balance, AMOUNT_IN);

        _swapAndSend(INJ);
        assertEq(address(fwd).balance, 0);
        assertEq(relayer.lastTransferAmount(), OUT - FEE);
    }

    // OS-23b
    function test_UnknownCallStillRejected() public {
        vm.deal(address(this), 1 ether);

        (bool ok, bytes memory data) = address(fwd).call{value: 1 ether}(hex"deadbeef");
        assertFalse(ok);
        assertEq(bytes4(data), IOutboundForwarder.NativeNotAccepted.selector);

        (ok, data) = address(fwd).call(hex"deadbeef");
        assertFalse(ok);
        assertEq(bytes4(data), IOutboundForwarder.NativeNotAccepted.selector);
    }

    // ── upgrade ──

    // OS-24
    function test_BeaconUpgrade_KeepsRouteAndSwapWorks() public {
        usdc.mint(address(fwd), 50e6);
        factory.upgradeForwarderImplementation(
            address(new OutboundForwarder(address(usdc), address(relayer), operator))
        );

        assertEq(fwd.version(), 3);
        assertEq(fwd.sender(), sender);
        assertEq(fwd.destinationDomain(), DEST_DOMAIN);
        assertEq(fwd.mintRecipient(), MINT_RECIPIENT);

        _swapAndSend(address(tin));
        assertEq(relayer.lastTransferAmount(), OUT - FEE);

        vm.prank(operator);
        fwd.requestTransfer(40e6, FEE, MAX_FEE, FINALITY, HOOK);
        assertEq(relayer.lastTransferAmount(), 40e6);

        vm.prank(operator);
        fwd.recoverERC20(address(usdc));
        assertEq(usdc.balanceOf(sender), 50e6 - 40e6 - FEE);
    }
}
