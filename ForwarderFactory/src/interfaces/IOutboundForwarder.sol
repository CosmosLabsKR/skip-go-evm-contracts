// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @dev Interface for the OutboundForwarder: a per-route conduit that delegates its held USDC to the
 *      PaymentContract (CCTPV2Relayer) over a fixed route (destinationDomain, mintRecipient).
 */
interface IOutboundForwarder {
    /// @notice Swap input for swapAndRequestTransfer*. The output token is always USDC and is not a parameter.
    struct SwapParams {
        address tokenIn; // token to sell; address(0) for INJ
        string marketId; // 0x-prefixed 32-byte hex spot market id
        uint256 amountIn; // tokenIn to offer, in its smallest unit
        uint256 minOut; // minimum USDC out
        uint256 deadline; // unix seconds, 0 disables it
    }

    // ── Errors ──
    error ZeroAddress();
    error UsdcMismatch(); // paymentContract.usdc() != usdc (blocks deploying a mismatched impl)
    error NotOperator();
    error ZeroAmount();
    error ZeroFee(); // CCTP v2 disallows feeAmount == 0
    error InvalidMaxFee(); // CCTP v2 requires maxFee < transferAmount
    error InvalidFinalityThreshold(); // must be 1000 (fast) or 2000 (standard)
    error Reentrancy();
    error NativeNotAccepted(); // fallback: a call that matches no function
    error InvalidSwapParams(); // tokenIn is USDC, zero amountIn/minOut, or amountIn above the balance
    error SwapOutputBelowMinimum(uint256 received, uint256 minOut); // USDC balance grew by less than minOut
    error FeeExceedsSwapOutput(uint256 received, uint256 feeAmount); // swap output does not clear the relay fee
    error NativeTransferFailed(); // recoverNative: sender rejected INJ

    // ── Events ──
    event TransferRequested(
        uint256 transferAmount,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes32 destinationCaller
    );
    /// @notice token is address(0) for INJ.
    event Recovered(address indexed token, uint256 amount);
    /// @notice Emitted after the swap, before TransferRequested. amountIn is the tokenIn actually spent; unspent is
    ///         the rest of the requested amountIn, returned to sender in the same call (see UnspentReturned).
    event SwapExecuted(address indexed tokenIn, string marketId, uint256 amountIn, uint256 amountOut, uint256 unspent);
    /// @notice Emitted when a swap's unspent tokenIn was sent back to sender. token is address(0) for INJ. A swap
    ///         with unspent > 0 and no such event means the INJ return failed (sender rejected it or needed more
    ///         gas than the return forwards) and the remainder stayed on the forwarder.
    event UnspentReturned(address indexed token, address indexed to, uint256 amount);

    // ── State-changing (operator-only) ──
    function requestTransfer(
        uint256 transferAmount,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes calldata hookData
    ) external;

    function requestTransferWithCaller(
        uint256 transferAmount,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes32 destinationCaller,
        bytes calldata hookData
    ) external;

    function swapAndRequestTransfer(
        SwapParams calldata swap,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes calldata hookData
    ) external;

    function swapAndRequestTransferWithCaller(
        SwapParams calldata swap,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes32 destinationCaller,
        bytes calldata hookData
    ) external;

    function recoverERC20(address token) external;
    function recoverERC20(address token, uint256 amount) external;
    function recoverNative() external;
    function recoverNative(uint256 amount) external;

    // ── Views ──
    function sender() external view returns (address);
    function destinationDomain() external view returns (uint32);
    function mintRecipient() external view returns (bytes32);
}
