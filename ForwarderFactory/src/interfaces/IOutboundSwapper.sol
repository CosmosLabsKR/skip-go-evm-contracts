// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Affiliate} from "../libraries/AffiliateFees.sol";

/**
 * @dev Interface for the OutboundSwapper: swaps a deposit to USDC on Injective and either hands it to an
 *      OutboundForwarder (IBC, see IIBCHookReceiver) or burns it through the PaymentContract (INJ sent directly).
 */
interface IOutboundSwapper {
    struct SwapParams {
        string marketId; // 0x-prefixed 32-byte hex spot market id
        uint256 amountIn; // INJ to swap; must equal msg.value
        uint256 minOut; // minimum USDC after affiliate fees, before the relay fee
        uint256 deadline; // unix seconds, required: no later than the relay fee quote's expiry
        Affiliate[] affiliates; // paid in USDC out of the swap output; empty for none
    }

    struct BurnParams {
        uint32 destinationDomain;
        bytes32 mintRecipient;
        bytes32 destinationCaller;
        uint256 feeAmount; // relay fee, taken out of the swap output
        uint256 maxFee;
        uint32 minFinalityThreshold;
        bytes hookData;
    }

    // ── Errors ──
    error ZeroAddress();
    error UsdcMismatch(); // paymentContract.usdc() != usdc
    error NotIBCHook(); // onIBCTransfer: caller is not the chain's hook address
    error InvalidReceiver(); // onIBCTransfer: the packet credited another account
    error InvalidForwarder(); // zero, or this contract
    error InvalidRefundRecipient(); // zero, or this contract
    error AmountMismatch(uint256 requested, uint256 deposited); // the requested amount is not what was deposited
    error InvalidSwapParams(); // tokenIn is USDC, zero amountIn/minOut, or no deadline on a direct swap
    error SwapOutputBelowMinimum(uint256 received, uint256 minOut); // minOut here includes the affiliate fees
    error FeeExceedsSwapOutput(uint256 received, uint256 feeAmount); // received is after affiliate fees
    error ZeroFee(); // CCTP v2 disallows feeAmount == 0
    error InvalidMaxFee(); // CCTP v2 requires maxFee < transferAmount
    error InvalidFinalityThreshold(); // must be 1000 (fast) or 2000 (standard)
    error ZeroAmount();
    error MissingBalance(); // refund amount exceeds current balance
    error NativeTransferFailed(); // recipient rejected INJ

    // ── Events ── (token is address(0) for INJ)
    /// @notice amountIn is the tokenIn actually spent; unspent is the rest of the deposit, returned in the same call.
    ///         amountOut is before affiliate fees.
    event SwapExecuted(address indexed tokenIn, string marketId, uint256 amountIn, uint256 amountOut, uint256 unspent);
    event UnspentReturned(address indexed token, address indexed to, uint256 amount);
    /// @notice One per non-zero affiliate fee. token is always USDC.
    event AffiliateFeePaid(address indexed token, address indexed recipient, uint256 amount);
    /// @notice IBC path: `amount` USDC was paid to `forwarder`, which may not be deployed yet.
    event SwapForwarded(address indexed forwarder, uint256 amount);
    /// @notice Direct path: the USDC was handed to the PaymentContract for burning. Same shape as OutboundForwarder's.
    event TransferRequested(
        uint256 transferAmount,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes32 destinationCaller
    );
    event TokenRefunded(address indexed token, address indexed to, uint256 amount);

    // ── State-changing ──
    function swapAndRequestTransfer(SwapParams calldata swap, BurnParams calldata burn) external payable;

    /// @dev Owner only.
    function refund(address token, address to, uint256 amount) external;
}
