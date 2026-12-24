// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {OutboundForwarder} from "../src/OutboundForwarder.sol";
import {OutboundForwarderFactory} from "../src/OutboundForwarderFactory.sol";
import {IOutboundForwarder} from "../src/interfaces/IOutboundForwarder.sol";
import {MockToken, ForceSend} from "./mocks/SwapMocks.sol";
import {MockCCTPV2Relayer} from "./OutboundForwarderFactory.t.sol";

/// @dev Stands in for a `sender` that cannot receive INJ.
contract RejectsNative {}

/// @dev INJ on an OutboundForwarder: it can arrive by a bank or IBC transfer, and only recoverNative moves it.
contract OutboundForwarderNativeTest is Test {
    address constant INJ = address(0);
    uint256 constant DEPOSIT = 10 ether;
    uint32 constant DEST_DOMAIN = 5;
    bytes32 constant MINT_RECIPIENT = bytes32(uint256(0xBEEF));

    address operator = address(0xA11CE);
    address sender = address(0xABCD);

    MockToken usdc;
    MockCCTPV2Relayer relayer;
    OutboundForwarderFactory factory;
    OutboundForwarder fwd;

    function setUp() public {
        usdc = new MockToken("USDC");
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
        _bankSend(address(fwd), DEPOSIT);
    }

    // ── helpers ──

    function _deploy(address sender_) internal returns (OutboundForwarder) {
        return OutboundForwarder(payable(factory.createForwarder(sender_, DEST_DOMAIN, MINT_RECIPIENT)));
    }

    /// @dev Credits INJ without calling the recipient, like a bank or IBC transfer.
    function _bankSend(address to, uint256 amount) internal {
        vm.deal(address(this), amount);
        new ForceSend{value: amount}(payable(to));
    }

    // ── recovery ──

    function test_RecoverNative_All() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.Recovered(INJ, DEPOSIT);
        vm.prank(operator);
        fwd.recoverNative();

        assertEq(sender.balance, DEPOSIT);
        assertEq(address(fwd).balance, 0);

        vm.expectRevert(IOutboundForwarder.ZeroAmount.selector);
        vm.prank(operator);
        fwd.recoverNative();
    }

    function test_RecoverNative_Partial() public {
        vm.expectEmit(true, true, true, true, address(fwd));
        emit IOutboundForwarder.Recovered(INJ, 4 ether);
        vm.prank(operator);
        fwd.recoverNative(4 ether);
        assertEq(sender.balance, 4 ether);
        assertEq(address(fwd).balance, DEPOSIT - 4 ether);

        vm.expectRevert(IOutboundForwarder.ZeroAmount.selector);
        vm.prank(operator);
        fwd.recoverNative(0);

        vm.expectRevert(IOutboundForwarder.NativeTransferFailed.selector);
        vm.prank(operator);
        fwd.recoverNative(DEPOSIT);
    }

    function test_RecoverNative_SenderRejects_Reverts() public {
        OutboundForwarder f = _deploy(address(new RejectsNative()));
        _bankSend(address(f), 1 ether);

        vm.expectRevert(IOutboundForwarder.NativeTransferFailed.selector);
        vm.prank(operator);
        f.recoverNative();
        assertEq(address(f).balance, 1 ether);
    }

    function test_RecoverNative_OnlyOperator() public {
        vm.expectRevert(IOutboundForwarder.NotOperator.selector);
        fwd.recoverNative();

        vm.expectRevert(IOutboundForwarder.NotOperator.selector);
        fwd.recoverNative(1);
    }

    /// @dev INJ deposited before the forwarder exists is recoverable once it is deployed.
    function test_RecoverNative_DepositBeforeDeployment() public {
        address early = address(0xE4517);
        address predicted = factory.getForwarderAddress(early, DEST_DOMAIN, MINT_RECIPIENT);
        _bankSend(predicted, 1 ether);

        OutboundForwarder f = _deploy(early);
        assertEq(address(f), predicted);
        vm.prank(operator);
        f.recoverNative();
        assertEq(early.balance, 1 ether);
    }

    // ── everything else stays closed ──

    function test_UnknownCallsRejected() public {
        vm.deal(address(this), 1 ether);

        (bool ok, bytes memory data) = address(fwd).call{value: 1 ether}(hex"deadbeef");
        assertFalse(ok);
        assertEq(bytes4(data), IOutboundForwarder.NativeNotAccepted.selector);

        (ok, data) = address(fwd).call(hex"deadbeef");
        assertFalse(ok);
        assertEq(bytes4(data), IOutboundForwarder.NativeNotAccepted.selector);
    }

    /// @dev v3's operator-only swap entry points are gone in v4.
    function test_RemovedSwapEntryPoints_Rejected() public {
        string[2] memory removed = [
            "swapAndRequestTransfer((address,string,uint256,uint256,uint256),uint256,uint256,uint32,bytes)",
            "swapAndRequestTransferWithCaller((address,string,uint256,uint256,uint256),uint256,uint256,uint32,bytes32,bytes)"
        ];
        for (uint256 i; i < removed.length; ++i) {
            vm.prank(operator);
            (bool ok, bytes memory data) = address(fwd).call(abi.encodeWithSignature(removed[i]));
            assertFalse(ok);
            assertEq(bytes4(data), IOutboundForwarder.NativeNotAccepted.selector);
        }
    }
}
