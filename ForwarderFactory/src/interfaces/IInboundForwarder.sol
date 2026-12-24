// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Affiliate} from "../libraries/AffiliateFees.sol";

/**
 * @dev Interface for the InboundForwarder: receives a CCTP v2 message on Injective EVM, which mints USDC to the
 *      forwarder, and sends it onward through the Injective IBC precompile in the same transaction.
 */
interface IInboundForwarder {
    /// @notice Distinguishes the two refund situations recorded by the Refunded event.
    enum RefundKind {
        MintTime, // mintAndRefund: minted then immediately refunded (never routed)
        PostRoute, // refund()/refund(amount): sweeping funds left on the forwarder after a route attempt
        SwapFailed // mintAndSwapRoute/mintAndSwap: the swap failed, so the minted USDC was refunded instead
    }

    /// @notice Swap parameters carried in mintAndSwapRoute's and mintAndSwap's hookData.
    struct SwapParams {
        address tokenOut; // token to send onward; address(0) for INJ
        string marketId; // 0x-prefixed 32-byte hex spot market id
        uint256 minOut; // minimum tokenOut after affiliate fees, in its smallest unit
        Affiliate[] affiliates; // paid in tokenOut out of the swap output; empty for none
    }

    // ── Errors ──
    error ZeroAddress();
    error EmptyRoute(); // initialize: empty destinationChainId/destinationReceiver
    error EmptyHookRoute(); // mintAndRoute/mintAndSwapRoute: decoded hookData has empty channelId/receiver
    error NotOperator();
    error Reentrancy();
    error NativeNotAccepted();
    error ReceiveFailed(); // transmitter.receiveMessage returned false
    error NothingMinted(); // balance delta after receiveMessage was zero
    error WrongDestination(); // message.destinationDomain != INJECTIVE_DOMAIN
    error NotBurnMessage(); // message.recipient != tokenMessenger (a generic CCTP message)
    error WrongRecipient(); // burn.mintRecipient != address(this)
    error ZeroAmount();
    error MissingBalance(); // refund amount exceeds current balance
    error InvalidSwapRouteTag(); // mintAndSwapRoute: hookData is not a swap route
    error InvalidSwapOnlyTag(); // mintAndSwap: hookData is not a swap-only message
    error InvalidSwapParams(); // mintAndSwapRoute/mintAndSwap: zero minOut, or tokenOut is USDC
    error SwapOutputBelowMinimum(uint256 received, uint256 minOut); // minOut here includes the affiliate fees
    error SwapFailedWithoutReason(); // swap precompile reverted without data, e.g. out of gas
    error UseUsdcRefund(); // refundToken: USDC goes through refund()
    error NativeTransferFailed(); // refundRecipient or an affiliate rejected INJ

    // ── Events ──
    /// @notice Emitted after a successful precompile transfer, carrying the arguments it was called with.
    ///         (sourceChannel, sequence) identifies the IBC packet; sourceNonce is the CCTP message it came from.
    ///         topic0 = keccak256("IBCTransferSent(bytes32,uint64,string,string,address,uint256,uint64,string)")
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

    /// @notice Emitted after a successful swap: by mintAndSwapRoute before IBCTransferSent, by mintAndSwap before
    ///         SwapDelivered. amountIn is the USDC the swap spent; unspent is the rest of the minted USDC,
    ///         returned in the same call (UnspentReturned). amountOut is before affiliate fees.
    event SwapExecuted(
        bytes32 indexed sourceNonce,
        address indexed tokenOut,
        string marketId,
        uint256 amountIn,
        uint256 amountOut,
        uint256 unspent
    );

    /// @notice Emitted after SwapExecuted when unspent > 0: that USDC was sent to refundRecipient. Not a Refunded,
    ///         because the transfer itself still goes out. token is always USDC.
    event UnspentReturned(address indexed token, address indexed to, uint256 amount);

    /// @notice Emitted after SwapExecuted, once per non-zero affiliate fee. token is the swap's tokenOut.
    event AffiliateFeePaid(address indexed token, address indexed recipient, uint256 amount);

    /// @notice Emitted by mintAndSwap: the swap output, less affiliate fees, was paid to refundRecipient on
    ///         Injective EVM.
    event SwapDelivered(bytes32 indexed sourceNonce, address indexed to, address token, uint256 amount);

    /// @notice Emitted by mintAndSwapRoute/mintAndSwap when the swap precompile reverted with a reason. Followed by
    ///         Refunded(kind = SwapFailed) for the minted amount; nothing is sent over IBC.
    event SwapFailed(bytes32 indexed sourceNonce, string marketId, bytes reason);

    /// @notice Emitted by refundToken. Refunded covers USDC only.
    event TokenRefunded(address indexed token, address indexed to, uint256 amount);

    /// @notice Accounting signal for refunds. Distinct from IBCTransferSent so a refund is never conflated with
    ///         a transfer.
    event Refunded(bytes32 indexed sourceNonce, address indexed to, uint256 amount, RefundKind kind);

    // ── State-changing (operator-only) ──
    function mintAndRoute(bytes calldata message, bytes calldata attestation) external;
    function mintAndSwapRoute(bytes calldata message, bytes calldata attestation) external;
    function mintAndSwap(bytes calldata message, bytes calldata attestation) external;
    function mintAndRefund(bytes calldata message, bytes calldata attestation) external;
    function refund() external;
    function refund(uint256 amount) external;
    function refundToken(address token, uint256 amount) external;

    // ── Views ──
    function getRoute()
        external
        view
        returns (
            address sender,
            string memory destinationChainId,
            string memory destinationReceiver,
            address refundRecipient
        );
}
