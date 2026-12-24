// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "openzeppelin-contracts/proxy/utils/Initializable.sol";
import {IERC20} from "openzeppelin-contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";

import {IReceiver} from "./interfaces/IReceiver.sol";
import {IInboundForwarder} from "./interfaces/IInboundForwarder.sol";
import {IIBCModule} from "./interfaces/IIBCModule.sol";
import {ISwapModule} from "./interfaces/ISwapModule.sol";
import {Affiliate, AffiliateFees} from "./libraries/AffiliateFees.sol";
import {CCTPV2Message} from "./libraries/CCTPV2Message.sol";

/**
 * @title InboundForwarder
 * @notice Per-route inbound conduit (logic impl behind a BeaconProxy), bound to the *final intent*
 *         (sender, destinationChainId, destinationReceiver). Receives a CCTP v2 message, which mints USDC to this
 *         address.
 *
 *         mintAndRoute mints and sends the minted amount onward through the Injective IBC precompile in the same
 *         transaction; a precompile failure reverts the whole call, mint included, so the CCTP nonce stays usable.
 *         mintAndSwapRoute does the same with a USDC swap through the Injective swap precompile in between.
 *         mintAndSwap swaps without the IBC transfer and pays the output to refundRecipient on Injective EVM.
 *
 *         Routing model v2: the address commits to the stable final intent; the volatile per-transfer route
 *         (channelId, receiver, memo) rides in attestation-backed hookData and is decoded here (D-2/D-3).
 *         destinationChainId/destinationReceiver never appear in the CCTP message, so destination integrity is
 *         pure-trust on the source burner (D-1) — the attestation only prevents hookData redirection.
 * @dev config (usdc/transmitter/tokenMessenger/operator/INJECTIVE_DOMAIN) is impl immutable and shared by all
 *      instances (rotated in bulk via a beacon upgrade). Per-route values live in proxy storage. All entry points are
 *      operator-only and non-reentrant.
 */
contract InboundForwarder is IInboundForwarder, Initializable {
    using SafeERC20 for IERC20;
    using CCTPV2Message for bytes;

    // ── deploy-fixed constants (build-time) ──
    /// @notice Injective ICS-20 transfer precompile (chain-fixed address).
    address public constant IBC_PRECOMPILE = 0x0000000000000000000000000000000000000069;
    /// @notice Injective swap precompile (chain-fixed address).
    address public constant SWAP_PRECOMPILE = 0x0000000000000000000000000000000000000068;
    /// @notice First word of mintAndSwapRoute's inner hookData. Off-chain encoders depend on it. Together with
    ///         SWAP_ONLY_TAG it makes the three hookData shapes mutually undecodable, so no entry point can execute
    ///         another's message.
    bytes32 public constant SWAP_ROUTE_TAG = keccak256("skip.InboundForwarder.SwapRoute.v2");
    /// @notice First word of mintAndSwap's inner hookData (swap only, no route).
    bytes32 public constant SWAP_ONLY_TAG = keccak256("skip.InboundForwarder.Swap.v2");

    // ── config (impl immutable, shared by all instances; injected by Deployment) ──
    IERC20 public immutable usdc;
    IReceiver public immutable transmitter; // CCTP v2 MessageTransmitter
    address public immutable tokenMessenger; // CCTP v2 TokenMessenger (binding check)
    address public immutable operator; // single trusted entity
    uint32 public immutable INJECTIVE_DOMAIN; // CCTP destination domain (binding check)

    // ── per-route (proxy storage; salt inputs = the stable final intent) ──
    address public sender; // route key #1 — namespace, not a verified claim (see _validateBinding)
    string public destinationChainId; // final destination chain id (route key #2 · address-engraved)
    string public destinationReceiver; // final-hop recipient        (route key #3 · address-engraved)
    /// @notice Refund sink for both mintAndRefund and refund(). Fixed to `sender` at initialize and never writable
    ///         afterwards (D-20). Note this is the route's `sender`, not the burn's actual depositor — those can
    ///         differ now that messageSender is unbound, so a refund follows the route, not the origin.
    address public refundRecipient;

    uint256 private _reentrant;
    // append-only: add new state variables before __gap and shrink __gap (never prepend).
    uint256[48] private __gap;

    modifier nonReentrant() {
        if (_reentrant == 1) revert Reentrancy();
        _reentrant = 1;
        _;
        _reentrant = 0;
    }

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    constructor(
        address usdc_,
        address transmitter_,
        address tokenMessenger_,
        address operator_,
        uint32 injectiveDomain_
    ) {
        if (
            usdc_ == address(0) || transmitter_ == address(0) || tokenMessenger_ == address(0) || operator_ == address(0)
        ) revert ZeroAddress();
        usdc = IERC20(usdc_);
        transmitter = IReceiver(transmitter_);
        tokenMessenger = tokenMessenger_;
        operator = operator_;
        INJECTIVE_DOMAIN = injectiveDomain_;
        _disableInitializers();
    }

    /// @notice Called once by the factory right after deployment to inject the route identity values.
    function initialize(address _sender, string calldata _destinationChainId, string calldata _destinationReceiver)
        external
        initializer
    {
        if (_sender == address(0)) revert ZeroAddress();
        if (bytes(_destinationChainId).length == 0 || bytes(_destinationReceiver).length == 0) revert EmptyRoute();
        sender = _sender;
        destinationChainId = _destinationChainId;
        destinationReceiver = _destinationReceiver;
        refundRecipient = _sender; // fixed to sender (D-20); no setter exists
    }

    function version() external pure virtual returns (uint256) {
        return 4;
    }

    /// @notice Mint via CCTP and send the minted amount onward over IBC through the precompile.
    /// @dev Only the minted delta moves, so a balance left from earlier refunds is untouched. A later ack error or
    ///      timeout refunds to this forwarder (the packet sender) and is recovered with refund().
    function mintAndRoute(bytes calldata message, bytes calldata attestation) external onlyOperator nonReentrant {
        uint256 minted = _receiveAndValidate(message, attestation);

        // Per-transfer IBC route comes from the attestation-backed hookData (D-2), not proxy storage.
        (string memory channelId, string memory receiver, bytes memory memo) = _decodeHook(message._getHookData());
        _sendIBC(message._getNonce(), channelId, receiver, address(usdc), minted, memo);
    }

    /// @notice Mint via CCTP, swap the USDC for hookData's tokenOut, and send the output onward over IBC.
    /// @dev Swap failure handling is _swap's. Beyond that the IBC transfer reverts the whole call with the mint. Once
    ///      sent, an ack error or timeout returns tokenOut (not USDC) to this forwarder, recovered with refundToken().
    function mintAndSwapRoute(bytes calldata message, bytes calldata attestation) external onlyOperator nonReentrant {
        uint256 minted = _receiveAndValidate(message, attestation);
        (string memory channelId, string memory receiver, bytes memory memo, SwapParams memory swap) =
            _decodeSwapHook(message._getHookData());

        bytes32 nonce = message._getNonce();
        (bool swapped, uint256 received) = _swap(nonce, minted, swap);
        if (swapped) _sendIBC(nonce, channelId, receiver, swap.tokenOut, received, memo);
    }

    /// @notice Mint via CCTP, swap the USDC for hookData's tokenOut, and pay the output to refundRecipient on
    ///         Injective EVM (SwapDelivered). No IBC. The recipient is fixed at initialize, never taken from hookData.
    /// @dev Swap failure handling is _swap's. A refundRecipient that rejects INJ reverts the whole call with the mint,
    ///      so the message can still go through mintAndRefund.
    function mintAndSwap(bytes calldata message, bytes calldata attestation) external onlyOperator nonReentrant {
        uint256 minted = _receiveAndValidate(message, attestation);
        SwapParams memory swap = _decodeSwapOnlyHook(message._getHookData());

        bytes32 nonce = message._getNonce();
        (bool swapped, uint256 received) = _swap(nonce, minted, swap);
        if (swapped) {
            address to = refundRecipient;
            _payOut(swap.tokenOut, to, received);
            emit SwapDelivered(nonce, to, swap.tokenOut, received);
        }
    }

    /// @notice Mint and immediately return the funds to refundRecipient, skipping the route entirely.
    function mintAndRefund(bytes calldata message, bytes calldata attestation) external onlyOperator nonReentrant {
        uint256 minted = _receiveAndValidate(message, attestation);
        _refund(message._getNonce(), minted, RefundKind.MintTime);
    }

    /// @notice Sweep the forwarder's whole USDC balance to refundRecipient: IBC ack-error/timeout refunds, which
    ///         arrive as an ERC20-paired bank coin (G5), plus anything parked by pre-precompile mintAndRoute calls.
    ///         Not tied to a CCTP message, hence sourceNonce 0.
    function refund() external onlyOperator nonReentrant {
        uint256 bal = usdc.balanceOf(address(this));
        if (bal == 0) revert ZeroAmount();
        _refund(bytes32(0), bal, RefundKind.PostRoute);
    }

    /// @notice Refund a specific amount.
    function refund(uint256 amount) external onlyOperator nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (usdc.balanceOf(address(this)) < amount) revert MissingBalance();
        _refund(bytes32(0), amount, RefundKind.PostRoute);
    }

    /// @notice Refund a token other than USDC: swapped funds an IBC ack error or timeout returned here.
    /// @param token address(0) for INJ.
    function refundToken(address token, uint256 amount) external onlyOperator nonReentrant {
        if (token == address(usdc)) revert UseUsdcRefund();
        if (amount == 0) revert ZeroAmount();
        if (_balanceOf(token) < amount) revert MissingBalance();
        address to = refundRecipient;
        _payOut(token, to, amount);
        emit TokenRefunded(token, to, amount);
    }

    /// @dev Single path for Refunded: always to refundRecipient. `nonce` is 0 when no CCTP message is involved.
    function _refund(bytes32 nonce, uint256 amount, RefundKind kind) private {
        address to = refundRecipient;
        usdc.safeTransfer(to, amount);
        emit Refunded(nonce, to, amount, kind);
    }

    function getRoute() external view returns (address, string memory, string memory, address) {
        return (sender, destinationChainId, destinationReceiver, refundRecipient);
    }

    // ── internal (CCTP v2 message handling) ──

    /// @dev Validate the route binding, run receiveMessage, and return the minted balance delta.
    function _receiveAndValidate(bytes calldata message, bytes calldata attestation) internal returns (uint256 minted) {
        _validateBinding(message);
        uint256 balBefore = usdc.balanceOf(address(this));
        if (!transmitter.receiveMessage(message, attestation)) revert ReceiveFailed();
        minted = usdc.balanceOf(address(this)) - balBefore;
        if (minted == 0) revert NothingMinted();
    }

    /// @dev G4 binding: the message must mint to THIS forwarder, on the Injective domain. mintRecipient ==
    ///      address(this) — itself CREATE2(salt(sender, destinationChainId, destinationReceiver)) — is what commits
    ///      the final intent and keeps a message on its route.
    ///
    ///      burn.messageSender is deliberately NOT compared against `sender`. It is bytes32, and non-EVM source
    ///      domains (Solana, Sui, Aptos) use all 32 bytes, so matching it against a 20-byte address would reject
    ///      every message from them. Dropping it makes `sender` a route key rather than an enforced claim: anyone
    ///      can burn to this forwarder, and those funds follow the route's committed destination. Nothing the route
    ///      owner holds is at risk — the destination is fixed by the address — but provenance is no longer proven
    ///      on-chain, and D-19 (sourceDomain left out of the salt because the sender field covered it) no longer
    ///      has that backstop.
    ///
    ///      ⚠️ Do NOT add a `burnToken == usdc` check. `burnToken` is a SOURCE-domain address, so it can never equal
    ///      this chain's `usdc` and the check would reject every legitimate message. Token identity is already
    ///      enforced more strongly downstream: `_receiveAndValidate` reverts unless THIS chain's balance grew.
    function _validateBinding(bytes calldata message) internal view {
        message.validateLength();
        if (message._getDestinationDomain() != INJECTIVE_DOMAIN) revert WrongDestination();
        // Circle attests arbitrary messages too. Any other recipient would run its own code inside receiveMessage and
        // could mint someone else's burn here, which the balance delta would credit to this message's route.
        if (message._getRecipient() != _toBytes32(tokenMessenger)) revert NotBurnMessage();
        if (message._getMintRecipient() != _toBytes32(address(this))) revert WrongRecipient();
    }

    /// @dev Decode the attestation-backed hookData into the per-transfer IBC route (D-2/D-3):
    ///        abi.encode(address relayer, bytes inner), inner = abi.encode(string channelId, string receiver, bytes memo)
    ///      receiver is the NEXT hop (a PFM intermediate under multi-hop), generally not destinationReceiver.
    ///
    ///      `relayer` is a discovery tag the off-chain monitor filters burns by — read and dropped, never validated
    ///      or stored. Malformed input reverts inside abi.decode, rolling the mint back. Attestation-backed, so none
    ///      of it is forgeable by the operator (D-22 ③).
    function _decodeHook(bytes calldata hookData)
        internal
        pure
        returns (string memory channelId, string memory receiver, bytes memory memo)
    {
        // Strip the discovery envelope; `relayer` is monitor-only and deliberately dropped.
        (, bytes memory inner) = abi.decode(hookData, (address, bytes));
        (channelId, receiver, memo) = abi.decode(inner, (string, string, bytes));
        if (bytes(channelId).length == 0 || bytes(receiver).length == 0) revert EmptyHookRoute();
    }

    /// @dev Swap variant of _decodeHook, same envelope:
    ///        inner = abi.encode(bytes32 SWAP_ROUTE_TAG, string channelId, string receiver, bytes memo, SwapParams)
    function _decodeSwapHook(bytes calldata hookData)
        internal
        view
        returns (string memory channelId, string memory receiver, bytes memory memo, SwapParams memory swap)
    {
        (, bytes memory inner) = abi.decode(hookData, (address, bytes));
        // Tag first, so a message of another shape fails with a named error instead of a bare decode revert.
        if (_tagOf(inner) != SWAP_ROUTE_TAG) revert InvalidSwapRouteTag();
        (, channelId, receiver, memo, swap) = abi.decode(inner, (bytes32, string, string, bytes, SwapParams));
        if (bytes(channelId).length == 0 || bytes(receiver).length == 0) revert EmptyHookRoute();
        _checkSwapParams(swap);
    }

    /// @dev Swap-only variant, same envelope: inner = abi.encode(bytes32 SWAP_ONLY_TAG, SwapParams)
    function _decodeSwapOnlyHook(bytes calldata hookData) internal view returns (SwapParams memory swap) {
        (, bytes memory inner) = abi.decode(hookData, (address, bytes));
        if (_tagOf(inner) != SWAP_ONLY_TAG) revert InvalidSwapOnlyTag();
        (, swap) = abi.decode(inner, (bytes32, SwapParams));
        _checkSwapParams(swap);
    }

    function _tagOf(bytes memory inner) private pure returns (bytes32) {
        return inner.length < 32 ? bytes32(0) : bytes32(inner);
    }

    function _checkSwapParams(SwapParams memory swap) private view {
        if (swap.minOut == 0 || swap.tokenOut == address(usdc)) revert InvalidSwapParams();
    }

    // ── internal (swap) ──

    /// @dev Swap all of `minted` USDC for swap.tokenOut into this forwarder. Returns (false, 0) when the swap was
    ///      refunded, (true, net) when the caller should deliver `net`, the output less affiliate fees. USDC a
    ///      successful swap left unspent is returned to refundRecipient (UnspentReturned).
    ///
    ///      A swap precompile revert with a reason (output below minOut, market not allowlisted, ...) sends the minted
    ///      USDC to refundRecipient in this call, and the CCTP message is consumed. Any other failure reverts the whole
    ///      call with the mint, so the message can be retried or sent through mintAndRefund:
    ///      - a reasonless swap revert, which is how running out of gas shows up. Refunding it would let a caller
    ///        that sets the gas too low turn a swappable transfer into a refund.
    ///      - invalid affiliates, a fee payment that fails, or the output check below.
    function _swap(bytes32 nonce, uint256 minted, SwapParams memory swap) private returns (bool swapped, uint256 net) {
        (uint256[] memory fees, uint256 totalFee) = AffiliateFees.compute(swap.affiliates, swap.minOut);
        // minOut is what gets delivered, so the swap has to clear the fees on top of it.
        uint256 grossMin = swap.minOut + totalFee;

        uint256 parkedUsdc = usdc.balanceOf(address(this)) - minted;
        uint256 parkedOut = _balanceOf(swap.tokenOut);

        // No deadline: attestation can be slow, and minOut already bounds the price.
        try ISwapModule(SWAP_PRECOMPILE)
            .swapExactInputV2(address(usdc), swap.marketId, minted, grossMin, address(this), 0) {}
        catch (bytes memory reason) {
            if (reason.length == 0) revert SwapFailedWithoutReason();
            emit SwapFailed(nonce, swap.marketId, reason);
            _refund(nonce, minted, RefundKind.SwapFailed);
            return (false, 0);
        }

        // Amounts come from balance deltas, not the returned values: the bank movement can differ from them by one
        // unit, and a market that pays some other token than tokenOut shows up here as a zero delta.
        uint256 received = _balanceOf(swap.tokenOut) - parkedOut;
        if (received < grossMin) revert SwapOutputBelowMinimum(received, grossMin);

        // Fills are floored to the market's quantity tick and may be partial, so some USDC is normally left over.
        // It goes back to refundRecipient here so it does not pile up on the forwarder.
        uint256 unspent = usdc.balanceOf(address(this)) - parkedUsdc;

        emit SwapExecuted(nonce, swap.tokenOut, swap.marketId, minted - unspent, received, unspent);
        if (unspent != 0) {
            // Not a Refunded: the transfer itself still goes out.
            address to = refundRecipient;
            usdc.safeTransfer(to, unspent);
            emit UnspentReturned(address(usdc), to, unspent);
        }

        for (uint256 i; i < fees.length; ++i) {
            if (fees[i] == 0) continue;
            address recipient = swap.affiliates[i].recipient;
            _payOut(swap.tokenOut, recipient, fees[i]);
            emit AffiliateFeePaid(swap.tokenOut, recipient, fees[i]);
        }
        return (true, received - totalFee);
    }

    // ── internal (Injective precompiles) ──

    /// @dev Send `amount` of `token` (address(0) for INJ) over IBC.
    function _sendIBC(
        bytes32 nonce,
        string memory channelId,
        string memory receiver,
        address token,
        uint256 amount,
        bytes memory memo
    ) private {
        // IBC timeout_timestamp is unix nanoseconds (uint64), computed on-chain rather than taken from hookData.
        // block.timestamp * 1e9 ≈ 1.78e18 today, well under uint64 max (~1.84e19) until ~year 2554.
        uint64 timeout = uint64((block.timestamp + 1 days) * 1e9);

        // Revert propagates on purpose: it rolls back the mint and keeps the CCTP nonce reusable. The return value
        // must be decoded — that is what makes a call to a codeless (inactive) precompile revert instead of passing.
        uint64 sequence = IIBCModule(IBC_PRECOMPILE)
            .transfer(channelId, receiver, token, amount, IIBCModule.TimeoutHeight(0, 0), timeout, string(memo));

        emit IBCTransferSent(nonce, sequence, channelId, receiver, token, amount, timeout, string(memo));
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

    function _toBytes32(address a) private pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    /// @notice Reject direct native transfers. INJ from a swap or an IBC refund arrives as a bank balance change,
    ///         which does not invoke this.
    receive() external payable {
        revert NativeNotAccepted();
    }

    fallback() external payable {
        revert NativeNotAccepted();
    }
}
