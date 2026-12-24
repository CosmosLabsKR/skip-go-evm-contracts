// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, stdError} from "forge-std/Test.sol";

import {Affiliate, AffiliateFees} from "../src/libraries/AffiliateFees.sol";

contract AffiliateFeesTest is Test {
    /// @dev External so that expectRevert sees a call.
    function compute(Affiliate[] memory a, uint256 minOut) external view returns (uint256[] memory, uint256) {
        return AffiliateFees.compute(a, minOut);
    }

    function _list(uint256 count, uint256 feeBPS) internal pure returns (Affiliate[] memory a) {
        a = new Affiliate[](count);
        for (uint256 i; i < count; ++i) {
            a[i] = Affiliate(address(uint160(0x1000 + i)), feeBPS);
        }
    }

    // FT-01
    function test_EmptyList_NoFee() public {
        (uint256[] memory fees, uint256 total) = this.compute(new Affiliate[](0), 1e18);
        assertEq(fees.length, 0);
        assertEq(total, 0);
    }

    // FT-01
    function test_FloorsEachFee() public {
        Affiliate[] memory a = _list(3, 0);
        (a[0].feeBPS, a[1].feeBPS, a[2].feeBPS) = (40, 10, 0);
        (uint256[] memory fees, uint256 total) = this.compute(a, 123_456_789);
        assertEq(fees[0], 493_827); // 493,827.156
        assertEq(fees[1], 123_456); // 123,456.789
        assertEq(fees[2], 0);
        assertEq(total, 617_283, "sum of the floored fees");
    }

    // FT-02
    function test_TotalCap() public {
        (, uint256 total) = this.compute(_list(1, 1000), 10_000);
        assertEq(total, 1000);
        (, total) = this.compute(_list(10, 100), 10_000);
        assertEq(total, 1000);

        vm.expectRevert(abi.encodeWithSelector(AffiliateFees.AffiliateFeeTooHigh.selector, 1001));
        this.compute(_list(1, 1001), 10_000);

        Affiliate[] memory a = _list(10, 100);
        a[9].feeBPS = 101;
        vm.expectRevert(abi.encodeWithSelector(AffiliateFees.AffiliateFeeTooHigh.selector, 1001));
        this.compute(a, 10_000);
    }

    // FT-02
    function test_CountCap() public {
        (uint256[] memory fees,) = this.compute(_list(10, 1), 10_000);
        assertEq(fees.length, 10);
        vm.expectRevert(abi.encodeWithSelector(AffiliateFees.TooManyAffiliates.selector, 11));
        this.compute(_list(11, 0), 10_000);
    }

    // FT-03
    function test_InvalidRecipient() public {
        address[2] memory bad = [address(0), address(this)];
        for (uint256 i; i < 2; ++i) {
            Affiliate[] memory a = _list(2, 10);
            a[1].recipient = bad[i];
            vm.expectRevert(AffiliateFees.InvalidAffiliate.selector);
            this.compute(a, 10_000);
        }
    }

    // FT-03: two entries whose bps would wrap back under the cap, and a minOut that overflows the product.
    function test_HugeInputs() public {
        Affiliate[] memory a = _list(2, 1);
        a[1].feeBPS = type(uint256).max;
        vm.expectRevert(abi.encodeWithSelector(AffiliateFees.AffiliateFeeTooHigh.selector, type(uint256).max));
        this.compute(a, 1);

        vm.expectRevert(stdError.arithmeticError);
        this.compute(_list(1, 2), type(uint256).max);
    }

    // FT-19
    function testFuzz_TotalIsSumAndCapped(uint256 minOut, uint256 seed, uint8 count) public {
        minOut = bound(minOut, 0, 1e36);
        Affiliate[] memory a = _list(count % 11, 0);
        for (uint256 i; i < a.length; ++i) {
            a[i].feeBPS = uint256(keccak256(abi.encode(seed, i))) % 101;
        }
        (uint256[] memory fees, uint256 total) = this.compute(a, minOut);
        uint256 sum;
        for (uint256 i; i < fees.length; ++i) {
            assertEq(fees[i], minOut * a[i].feeBPS / 10_000);
            sum += fees[i];
        }
        assertEq(total, sum);
        assertLe(total, minOut / 10);
    }
}
