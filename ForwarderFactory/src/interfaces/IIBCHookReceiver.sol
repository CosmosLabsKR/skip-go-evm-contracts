// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Callback of Injective's ICS-20 EVM hook (available since v1.21.0). The chain calls it from 0x…69 after the
///      transfer was credited to `receiver`; a revert undoes the credit and refunds the sender on the source chain.
interface IIBCHookReceiver {
    function onIBCTransfer(
        string calldata destChannelId,
        string calldata packetSender, // as written by the source chain, not authenticated
        address token, // address(0) for INJ
        uint256 amount,
        address receiver,
        bytes calldata payload
    ) external returns (bytes memory);
}
