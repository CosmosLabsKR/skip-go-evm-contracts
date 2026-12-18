// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Injective swap precompile at 0x…68, vendored from Injective's precompile spec (method available since
///      v1.21.0). Runs an atomic spot order on the exchange module and debits the caller's balance directly (no
///      approval).
interface ISwapModule {
    /// @dev Fills what the book can absorb: unspent input stays with the caller, and only an output below `minOut`
    ///      reverts. Output is credited as a bank balance, so an INJ recipient's receive() is not invoked.
    function swapExactInputV2(
        address tokenIn, // address(0) for INJ
        string calldata marketId, // 0x-prefixed 32-byte hex; must be allowlisted by the exchange module
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256 deadline // unix seconds, 0 disables it
    ) external returns (uint256 amountInSpent, uint256 amountOut);
}
