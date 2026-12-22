// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

/**
 * Pins MAX_TWAP_PAIR_AGE, which was raised from 300s to 900s after measuring
 * that 300s left the oracle able to update only about half the time on live
 * PulseChain. These tests fix the boundary so a future change to the constant
 * has to be deliberate.
 *
 * The cutoff is a LAG bound, not a manipulation bound: an attacker's pool is
 * always maximally fresh, because manipulating a pool means trading it.
 */
contract TwapPairAgeTest is Test {
    ThalerOracle internal oracle;
    MockPair[5] internal pairs;
    address internal wpls;
    address internal stable18;
    address internal vault = makeAddr("vault");

    uint256 internal constant START = 1_700_000_000;
    uint112 constant R_WPLS = 1e28;
    uint112 constant R_STABLE = 5e22;
    uint256 constant P0 = 5e12;

    function setUp() public {
        vm.warp(START);
        wpls = address(new MockERC20(18));
        stable18 = address(new MockERC20(18));
        for (uint256 i; i < 5; i++) {
            pairs[i] = new MockPair(wpls, stable18, R_WPLS, R_STABLE);
        }
        oracle = new ThalerOracle(
            address(pairs[0]),
            address(pairs[1]),
            address(pairs[2]),
            address(pairs[3]),
            address(pairs[4]),
            wpls,
            5
        );
        oracle.linkVault(vault);
    }

    function test_TheCutoffIsFifteenMinutes() public view {
        assertEq(oracle.MAX_TWAP_PAIR_AGE(), 15 minutes, "raised from 300s deliberately");
    }

    /// Every pool quiet for `quietFor`, then the oracle reads. A median is only
    /// recorded if enough pools still count, and `medianAge() == 0` is the
    /// signal that one was.
    function _medianWasReadAfterQuietPeriod(uint256 quietFor) internal returns (bool) {
        // Give the accumulators a real window first, so the only variable is
        // how long ago each pool last traded.
        vm.warp(block.timestamp + 120);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        vm.prank(vault);
        oracle.getPriceWithTimestamp();

        vm.warp(block.timestamp + quietFor);
        vm.prank(vault);
        oracle.getPriceWithTimestamp();
        return oracle.medianAge() == 0;
    }

    function test_APoolQuietForTenMinutesStillCounts() public {
        assertTrue(
            _medianWasReadAfterQuietPeriod(10 minutes),
            "10 minutes is inside the cutoff; under the old 300s it was not"
        );
    }

    function test_APoolQuietForFourteenMinutesStillCounts() public {
        assertTrue(_medianWasReadAfterQuietPeriod(14 minutes), "just inside");
    }

    function test_APoolQuietForSixteenMinutesIsExcluded() public {
        assertFalse(
            _medianWasReadAfterQuietPeriod(16 minutes),
            "past the cutoff the pool must stop counting, or the bound is not a bound"
        );
    }
}
