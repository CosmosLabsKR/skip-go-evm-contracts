// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "openzeppelin-contracts/proxy/utils/Initializable.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";

import {ICCTPV2Relayer} from "./interfaces/ICCTPV2Relayer.sol";
import {IOutboundForwarder} from "./interfaces/IOutboundForwarder.sol";
import {ISwapModule} from "./interfaces/ISwapModule.sol";

/**
 * @title OutboundForwarder
 * @notice Per-route fund conduit (logic impl behind a BeaconProxy), bound to (sender, destinationDomain,
 *         mintRecipient). Delegates held USDC to the PaymentContract (CCTPV2Relayer) over that fixed route;
 *         the operator supplies maxFee/minFinalityThreshold/hookData (+destinationCaller) per call.
 *         Other held tokens, INJ included, can be swapped for USDC through the Injective swap precompile and sent
 *         the same way; USDC is the only asset that leaves over the route.
 * @dev config (usdc/paymentContract/operator) is impl immutable and shared by all instances (rotated in bulk via a
 *      beacon upgrade). Per-route values live in proxy storage. All entry points are operator-only and non-reentrant.
 */
contract OutboundForwarder is IOutboundForwarder, Initializable {
    using SafeERC20 for IERC20;

    /// @notice Injective swap precompile (chain-fixed address).
    address public constant SWAP_PRECOMPILE = 0x0000000000000000000000000000000000000068;
    /// @dev Gas forwarded when returning unspent INJ. Bounded so a sender contract cannot starve the transfer.
    uint256 private constant NATIVE_RETURN_GAS = 50_000;

    // ── config (impl immutable, shared by all instances; injected by Deployment) ──
    IERC20 public immutable usdc;
    ICCTPV2Relayer public immutable paymentContract;
    /// @notice Authorized caller. To rotate, deploy a new impl and apply it in bulk via beacon.upgradeTo.
    address public immutable operator;

    // ── per-route (proxy storage) ──
    /// @notice Route identifier and fund owner / recovery recipient.
    address public sender;
    uint32 public destinationDomain;
    // Packs into slot 0 with sender + destinationDomain. Keep this width: a wider type takes its own slot and shifts
    // everything after it, which the beacon upgrade model forbids once proxies hold the layout. Layout constraint
    // only — measured, packed `bool` / own-slot `uint256` 0/1 / OZ's 1/2 all land within ~20 gas of each other.
    bool private _reentrant;
    bytes32 public mintRecipient;

    // append-only: add new state variables before __gap and shrink __gap (never prepend). 2 slots used above.
    uint256[48] private __gap;

    modifier nonReentrant() {
        if (_reentrant) revert Reentrancy();
        _reentrant = true;
        _;
        _reentrant = false;
    }

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    constructor(address usdc_, address paymentContract_, address operator_) {
        if (usdc_ == address(0) || paymentContract_ == address(0) || operator_ == address(0)) revert ZeroAddress();
        // Enforce usdc == paymentContract.usdc == burnToken at deploy time (blocks an immutable+beacon mismatch).
        if (address(ICCTPV2Relayer(paymentContract_).usdc()) != usdc_) revert UsdcMismatch();
        usdc = IERC20(usdc_);
        paymentContract = ICCTPV2Relayer(paymentContract_);
        operator = operator_;
        _disableInitializers();
    }

    /// @notice Called once by the factory right after deployment to inject the identity values.
    function initialize(address _sender, uint32 _destinationDomain, bytes32 _mintRecipient) external initializer {
        if (_sender == address(0)) revert ZeroAddress();
        if (_mintRecipient == bytes32(0)) revert ZeroAddress();
        sender = _sender;
        destinationDomain = _destinationDomain;
        mintRecipient = _mintRecipient;
    }

    function version() external pure virtual returns (uint256) {
        return 3;
    }

    /// @dev Shared by both transfer entry points: v2 validity checks + approval to the PaymentContract.
    ///      maxFee is excluded from the approval — it is deducted from the minted amount on the destination, not pulled here.
    function _prepare(uint256 transferAmount, uint256 feeAmount, uint256 maxFee, uint32 minFinalityThreshold) internal {
        if (transferAmount == 0) revert ZeroAmount();
        if (feeAmount == 0) revert ZeroFee();
        if (maxFee >= transferAmount) revert InvalidMaxFee();
        // CCTP v2 accepts only 1000 (fast/soft) or 2000 (standard/hard).
        if (minFinalityThreshold != 1000 && minFinalityThreshold != 2000) revert InvalidFinalityThreshold();
        usdc.forceApprove(address(paymentContract), transferAmount + feeAmount);
    }

    /// @notice Send held USDC over the fixed route via CCTP v2. destinationCaller = any.
    function requestTransfer(
        uint256 transferAmount,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes calldata hookData
    ) external onlyOperator nonReentrant {
        _prepare(transferAmount, feeAmount, maxFee, minFinalityThreshold);
        paymentContract.requestCCTPTransfer(
            transferAmount,
            destinationDomain,
            mintRecipient,
            address(usdc),
            feeAmount,
            maxFee,
            minFinalityThreshold,
            hookData
        );
        emit TransferRequested(transferAmount, feeAmount, maxFee, minFinalityThreshold, bytes32(0));
    }

    /// @notice Same as above but restricts who may call receiveMessage on the destination (destinationCaller).
    function requestTransferWithCaller(
        uint256 transferAmount,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes32 destinationCaller,
        bytes calldata hookData
    ) external onlyOperator nonReentrant {
        _prepare(transferAmount, feeAmount, maxFee, minFinalityThreshold);
        paymentContract.requestCCTPTransferWithCaller(
            transferAmount,
            destinationDomain,
            mintRecipient,
            address(usdc),
            feeAmount,
            maxFee,
            minFinalityThreshold,
            destinationCaller,
            hookData
        );
        emit TransferRequested(transferAmount, feeAmount, maxFee, minFinalityThreshold, destinationCaller);
    }

    /// @notice Swap held tokenIn for USDC and send the proceeds over the fixed route via CCTP v2.
    /// @dev Only the swap proceeds move; USDC already held is untouched. tokenIn the swap left unspent goes back to
    ///      sender. Any failure reverts the whole call, so the input stays here for a retry or a recovery.
    function swapAndRequestTransfer(
        SwapParams calldata swap,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes calldata hookData
    ) external onlyOperator nonReentrant {
        uint256 transferAmount = _swapAndPrepare(swap, feeAmount, maxFee, minFinalityThreshold);
        paymentContract.requestCCTPTransfer(
            transferAmount,
            destinationDomain,
            mintRecipient,
            address(usdc),
            feeAmount,
            maxFee,
            minFinalityThreshold,
            hookData
        );
        emit TransferRequested(transferAmount, feeAmount, maxFee, minFinalityThreshold, bytes32(0));
    }

    /// @notice Same as above but restricts who may call receiveMessage on the destination (destinationCaller).
    function swapAndRequestTransferWithCaller(
        SwapParams calldata swap,
        uint256 feeAmount,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes32 destinationCaller,
        bytes calldata hookData
    ) external onlyOperator nonReentrant {
        uint256 transferAmount = _swapAndPrepare(swap, feeAmount, maxFee, minFinalityThreshold);
        paymentContract.requestCCTPTransferWithCaller(
            transferAmount,
            destinationDomain,
            mintRecipient,
            address(usdc),
            feeAmount,
            maxFee,
            minFinalityThreshold,
            destinationCaller,
            hookData
        );
        emit TransferRequested(transferAmount, feeAmount, maxFee, minFinalityThreshold, destinationCaller);
    }

    /// @dev Swap counterpart of _prepare: validate, swap, derive transferAmount from the proceeds, approve.
    function _swapAndPrepare(SwapParams calldata swap, uint256 feeAmount, uint256 maxFee, uint32 minFinalityThreshold)
        private
        returns (uint256 transferAmount)
    {
        if (feeAmount == 0) revert ZeroFee();
        if (minFinalityThreshold != 1000 && minFinalityThreshold != 2000) revert InvalidFinalityThreshold();

        uint256 received = _swapToUsdc(swap);

        // Same rule as CCTPV2Relayer._swapAndForward: the fee comes out of the proceeds.
        if (received <= feeAmount) revert FeeExceedsSwapOutput(received, feeAmount);
        transferAmount = received - feeAmount;
        if (maxFee >= transferAmount) revert InvalidMaxFee();

        usdc.forceApprove(address(paymentContract), received);
    }

    /// @dev Swap swap.amountIn of swap.tokenIn for USDC into this forwarder and return the USDC received.
    function _swapToUsdc(SwapParams calldata swap) private returns (uint256 received) {
        // The output is always USDC, so USDC as input would make the balance delta meaningless.
        if (swap.tokenIn == address(usdc) || swap.amountIn == 0 || swap.minOut == 0) revert InvalidSwapParams();

        uint256 usdcBefore = usdc.balanceOf(address(this));
        uint256 inBefore = _balanceOf(swap.tokenIn);
        // Otherwise `unspent` below could exceed what is actually left here.
        if (swap.amountIn > inBefore) revert InvalidSwapParams();

        // Reverts propagate: nothing irreversible has happened yet. The return values are decoded but unused;
        // decoding is what makes a call to a codeless (inactive) precompile revert.
        ISwapModule(SWAP_PRECOMPILE)
            .swapExactInputV2(swap.tokenIn, swap.marketId, swap.amountIn, swap.minOut, address(this), swap.deadline);

        // Balance deltas, not the returned values: bank movements can differ from them by one unit, and a market
        // that pays some token other than USDC shows up here as a zero delta.
        received = usdc.balanceOf(address(this)) - usdcBefore;
        if (received < swap.minOut) revert SwapOutputBelowMinimum(received, swap.minOut);

        // Checked on purpose: spending more than amountIn would eat tokenIn already parked here.
        uint256 spent = inBefore - _balanceOf(swap.tokenIn);
        uint256 unspent = swap.amountIn - spent;
        emit SwapExecuted(swap.tokenIn, swap.marketId, spent, received, unspent);
        if (unspent != 0) _returnUnspent(swap.tokenIn, unspent);
    }

    /// @dev Send this call's unspent tokenIn back to sender so tick dust and partial fills do not pile up here.
    function _returnUnspent(address token, uint256 amount) private {
        address to = sender;
        if (token == address(0)) {
            // Best effort: a sender that rejects INJ must not block the transfer. The remainder then stays here.
            // Capped gas and no returndata copy, so a sender contract cannot use up the gas the transfer needs.
            bool ok;
            assembly ("memory-safe") {
                ok := call(NATIVE_RETURN_GAS, to, amount, 0, 0, 0, 0)
            }
            if (!ok) return;
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
        emit UnspentReturned(token, to, amount);
    }

    function _balanceOf(address token) private view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    /// @notice Escape hatch — recover the entire `token` balance to sender.
    function recoverERC20(address token) external onlyOperator nonReentrant {
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (bal == 0) revert ZeroAmount();
        _recover(token, bal);
    }

    /// @notice Partial recovery to sender. An amount exceeding the balance reverts inside safeTransfer.
    function recoverERC20(address token, uint256 amount) external onlyOperator nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _recover(token, amount);
    }

    /// @dev Shared recovery core — prevents drift between the two entry points.
    function _recover(address token, uint256 amount) private {
        IERC20(token).safeTransfer(sender, amount);
        emit Recovered(token, amount);
    }

    /// @notice Recover the entire INJ balance to sender.
    function recoverNative() external onlyOperator nonReentrant {
        uint256 bal = address(this).balance;
        if (bal == 0) revert ZeroAmount();
        _recoverNative(bal);
    }

    /// @notice Partial INJ recovery to sender.
    function recoverNative(uint256 amount) external onlyOperator nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _recoverNative(amount);
    }

    function _recoverNative(uint256 amount) private {
        (bool ok,) = sender.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
        emit Recovered(address(0), amount);
    }

    /// @notice Accept INJ deposits: swapped to USDC by swapAndRequestTransfer*, or returned by recoverNative.
    receive() external payable {}

    /// @notice Calls that match no function are rejected, with or without value.
    fallback() external payable {
        revert NativeNotAccepted();
    }
}
