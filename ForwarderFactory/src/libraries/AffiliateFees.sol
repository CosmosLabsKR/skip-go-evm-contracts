// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @dev Same shape as SkipGoSwapRouter.Affiliate.
struct Affiliate {
    address recipient;
    uint256 feeBPS;
}

/// @dev Swap fee rules shared by OutboundSwapper and InboundForwarder. Callers pay the fees themselves.
library AffiliateFees {
    uint256 internal constant MAX_TOTAL_BPS = 1000; // 10%
    uint256 internal constant MAX_AFFILIATES = 10; // each payment costs gas

    error TooManyAffiliates(uint256 count);
    error AffiliateFeeTooHigh(uint256 feeBPS); // the total, or one entry that exceeds the cap alone
    error InvalidAffiliate(); // recipient is zero or the paying contract

    /// @dev Fees are a share of minOut, not of the actual output, so they are fixed when the user signs.
    function compute(Affiliate[] memory affiliates, uint256 minOut)
        internal
        view
        returns (uint256[] memory fees, uint256 totalFee)
    {
        uint256 count = affiliates.length;
        if (count > MAX_AFFILIATES) revert TooManyAffiliates(count);

        fees = new uint256[](count);
        uint256 totalBPS;
        for (uint256 i; i < count; ++i) {
            address recipient = affiliates[i].recipient;
            if (recipient == address(0) || recipient == address(this)) revert InvalidAffiliate();
            uint256 feeBPS = affiliates[i].feeBPS;
            // Checked per entry, before the sum: an oversized feeBPS gets the named error, not an overflow panic.
            if (feeBPS > MAX_TOTAL_BPS) revert AffiliateFeeTooHigh(feeBPS);
            totalBPS += feeBPS;
            fees[i] = minOut * feeBPS / 10_000;
            totalFee += fees[i];
        }
        if (totalBPS > MAX_TOTAL_BPS) revert AffiliateFeeTooHigh(totalBPS);
    }
}
