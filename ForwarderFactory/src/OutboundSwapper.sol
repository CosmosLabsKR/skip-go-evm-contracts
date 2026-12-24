// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "openzeppelin-contracts/access/Ownable.sol";
import {Ownable2Step} from "openzeppelin-contracts/access/Ownable2Step.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/utils/ReentrancyGuard.sol";

import {ICCTPV2Relayer} from "./interfaces/ICCTPV2Relayer.sol";
import {IIBCHookReceiver} from "./interfaces/IIBCHookReceiver.sol";
import {IOutboundSwapper} from "./interfaces/IOutboundSwapper.sol";
import {ISwapModule} from "./interfaces/ISwapModule.sol";
import {Affiliate, AffiliateFees} from "./libraries/AffiliateFees.sol";

/**
 * @title OutboundSwapper
 * @notice Swaps a deposit to USDC through the Injective swap precompile, with terms signed by the user:
 *         - onIBCTransfer: tokens arriving over IBC; the USDC goes to an OutboundForwarder.
 *         - swapAndRequestTransfer: INJ sent on Injective; the USDC is burned through the PaymentContract.
 *         Affiliate fees are paid in USDC out of the swap output.
 * @dev Shared by all users, so each call moves only its own deposit; any failure reverts the whole call.
 *      Not upgradeable: replace it by deploying a new one.
 */
contract OutboundSwapper is IOutboundSwapper, IIBCHookReceiver, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Injective swap precompile (chain-fixed address).
    address public constant SWAP_PRECOMPILE = 0x0000000000000000000000000000000000000068;
    /// @notice Caller of onIBCTransfer. Only the chain itself can call from this address.
    address public constant IBC_HOOK_CALLER = 0x0000000000000000000000000000000000000069;

    IERC20 public immutable usdc;
    ICCTPV2Relayer public immutable paymentContract;

    constructor(address usdc_, address paymentContract_) Ownable(msg.sender) {
        if (usdc_ == address(0) || paymentContract_ == address(0)) revert ZeroAddress();
        if (address(ICCTPV2Relayer(paymentContract_).usdc()) != usdc_) revert UsdcMismatch();
        usdc = IERC20(usdc_);
        paymentContract = ICCTPV2Relayer(paymentContract_);
    }

    function version() external pure returns (uint256) {
        return 1;
    }

    /// @notice ICS-20 hook: swap the tokens this packet delivered and pay the USDC to an OutboundForwarder.
    /// @param payload abi.encode(address forwarder, string marketId, uint256 minOut, address refundRecipient,
    ///        Affiliate[] affiliates)
    /// @return abi.encode(address forwarder, uint256 usdcOut), usdcOut after affiliate fees
    function onIBCTransfer(
        string calldata,
        string calldata,
        address token,
        uint256 amount,
        address receiver,
        bytes calldata payload
    ) external nonReentrant returns (bytes memory) {
        if (msg.sender != IBC_HOOK_CALLER) revert NotIBCHook();
        // The hook also runs when the packet credited another account; `amount` was not deposited here then.
        if (receiver != address(this)) revert InvalidReceiver();

        (
            address forwarder,
            string memory marketId,
            uint256 minOut,
            address refundRecipient,
            Affiliate[] memory affiliates
        ) = abi.decode(payload, (address, string, uint256, address, Affiliate[]));
        if (forwarder == address(0) || forwarder == address(this)) revert InvalidForwarder();
        if (refundRecipient == address(0) || refundRecipient == address(this)) revert InvalidRefundRecipient();

        // No deadline: the packet timeout and minOut already bound a late delivery.
        uint256 net = _swapToUsdc(token, marketId, amount, minOut, 0, affiliates, refundRecipient);
        usdc.safeTransfer(forwarder, net);
        emit SwapForwarded(forwarder, net);
        return abi.encode(forwarder, net);
    }

    /// @notice Swap the INJ sent with this call and burn the USDC over CCTP v2, less the relay fee.
    function swapAndRequestTransfer(SwapParams calldata swap, BurnParams calldata burn) external payable nonReentrant {
        if (swap.amountIn != msg.value) revert AmountMismatch(swap.amountIn, msg.value);
        // Required: a burn made after the fee quote expired is not relayed.
        if (swap.deadline == 0) revert InvalidSwapParams();
        if (burn.feeAmount == 0) revert ZeroFee();
        if (burn.minFinalityThreshold != 1000 && burn.minFinalityThreshold != 2000) revert InvalidFinalityThreshold();

        uint256 net = _swapToUsdc(
            address(0), swap.marketId, swap.amountIn, swap.minOut, swap.deadline, swap.affiliates, msg.sender
        );
        if (net <= burn.feeAmount) revert FeeExceedsSwapOutput(net, burn.feeAmount);
        uint256 transferAmount = net - burn.feeAmount;
        if (burn.maxFee >= transferAmount) revert InvalidMaxFee();

        usdc.forceApprove(address(paymentContract), net);
        paymentContract.requestCCTPTransferWithCaller(
            transferAmount,
            burn.destinationDomain,
            burn.mintRecipient,
            address(usdc),
            burn.feeAmount,
            burn.maxFee,
            burn.minFinalityThreshold,
            burn.destinationCaller,
            burn.hookData
        );
        emit TransferRequested(
            transferAmount, burn.feeAmount, burn.maxFee, burn.minFinalityThreshold, burn.destinationCaller
        );
    }

    /// @notice Return funds that arrived outside the two entry points, e.g. an IBC transfer without the hook memo.
    function refund(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (_balanceOf(token) < amount) revert MissingBalance();
        _payOut(token, to, amount);
        emit TokenRefunded(token, to, amount);
    }

    /// @dev Swap this call's deposit (`amountIn` of `tokenIn`) to USDC held here, return what the swap leaves unspent
    ///      to `refundRecipient`, and pay the affiliate fees. The caller must move all of `net` out: it is this swap's
    ///      whole output less those fees. Other balances held here never move.
    function _swapToUsdc(
        address tokenIn,
        string memory marketId,
        uint256 amountIn,
        uint256 minOut,
        uint256 deadline,
        Affiliate[] memory affiliates,
        address refundRecipient
    ) private returns (uint256 net) {
        // The output is always USDC, so USDC as input would make the balance delta meaningless.
        if (tokenIn == address(usdc) || amountIn == 0 || minOut == 0) revert InvalidSwapParams();
        (uint256[] memory fees, uint256 totalFee) = AffiliateFees.compute(affiliates, minOut);
        // minOut is what the user gets, so the swap has to clear the fees on top of it.
        uint256 grossMin = minOut + totalFee;

        uint256 inBefore = _balanceOf(tokenIn);
        // Not an equality check: anyone could then block every swap by leaving 1 wei here.
        if (inBefore < amountIn) revert AmountMismatch(amountIn, inBefore);
        uint256 usdcBefore = usdc.balanceOf(address(this));

        // The return values are decoded but unused; decoding is what makes a call to a codeless (inactive)
        // precompile revert.
        ISwapModule(SWAP_PRECOMPILE).swapExactInputV2(tokenIn, marketId, amountIn, grossMin, address(this), deadline);

        // Balance deltas, not the returned values: bank movements can differ from them by one unit.
        uint256 received = usdc.balanceOf(address(this)) - usdcBefore;
        if (received < grossMin) revert SwapOutputBelowMinimum(received, grossMin);

        // Checked on purpose: spending more than amountIn would use funds that belong to someone else.
        uint256 spent = inBefore - _balanceOf(tokenIn);
        uint256 unspent = amountIn - spent;
        emit SwapExecuted(tokenIn, marketId, spent, received, unspent);
        if (unspent != 0) {
            // A failed return reverts everything: user funds must not stay here.
            _payOut(tokenIn, refundRecipient, unspent);
            emit UnspentReturned(tokenIn, refundRecipient, unspent);
        }

        for (uint256 i; i < fees.length; ++i) {
            if (fees[i] == 0) continue;
            usdc.safeTransfer(affiliates[i].recipient, fees[i]);
            emit AffiliateFeePaid(address(usdc), affiliates[i].recipient, fees[i]);
        }
        return received - totalFee;
    }

    /// @dev Pay `amount` of `token` (address(0) for INJ) to `to`. Callers are nonReentrant.
    function _payOut(address token, address to, uint256 amount) private {
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    function _balanceOf(address token) private view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }
}
