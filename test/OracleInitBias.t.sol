// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console2 } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

/**
 * Does the constructor's TWAP baseline describe the same instant as the
 * timestamp stored beside it?
 *
 * `_initPair` records `priceCumulativeLast` as the pair reports it — a value
 * accurate as of the pair's OWN last `_update`, which may be hours old — and
 * stores `block.timestamp` as the moment it was taken. The first `_tryTWAP`
 * then divides a numerator covering [pairLastUpdate, now] by a denominator
 * covering [deployTime, now]. When the pool was quiet before deployment the
 * numerator spans the longer interval, and the first average comes out
 * inflated by the ratio between them — upward, which is the dangerous
 * direction for collateral.
 */
contract OracleInitBiasTest is Test {
    // Also covers the other end of `_tryTWAP`'s clock handling: the pair's
    // `blockTimestampLast` is a TRUNCATED uint32, so the freshness arm has to
    // compare it modularly or every pool reads as infinitely stale after the
    // 2106 rollover.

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
    }

    /// The price never moves. Not once, anywhere, at any point in this test.
    function test_AQuietPoolBeforeDeploymentDoesNotBiasTheFirstTWAP() public {
        // Six hours in which nobody trades. The pairs' accumulators do not
        // advance, because UniswapV2 only accrues inside `_update`.
        vm.warp(block.timestamp + 6 hours);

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

        // Bootstrap is a SPOT median, so it is correct.
        assertEq(oracle.lastPrice(), P0, "bootstrap price");

        // Two minutes after deployment, the pools trade again at the very same
        // price. That trade flushes six hours of accumulation into the pair,
        // and brings each pool inside MAX_TWAP_PAIR_AGE so it counts.
        vm.warp(block.timestamp + 120);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        // The vault reads the price, which runs the first real TWAP.
        vm.prank(vault);
        oracle.getPriceWithTimestamp();

        uint256 target = oracle.pendingTarget();
        console2.log("true price      :", P0);
        console2.log("pending target  :", target);
        if (target != 0) console2.log("inflation factor:", target / P0);

        assertEq(target, 0, "an unchanged price must not produce a pending target");
    }

    /// After the uint32 rollover a pool that traded seconds ago must still read
    /// as fresh. Comparing a full-width `block.timestamp` against the pair's
    /// truncated clock makes every pool look stale, which drops the valid count
    /// under MIN_VALID_POOLS and silently stops the oracle updating at all.
    function test_PoolsStillReadAsFreshAfterTheUint32Rollover() public {
        uint256 afterWrap = uint256(type(uint32).max) + 1 + 10_000;
        vm.warp(afterWrap);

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

        // Two minutes later every pool trades, so each is seconds old.
        vm.warp(block.timestamp + 120);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        vm.prank(vault);
        oracle.getPriceWithTimestamp();

        // A median was read this block, so its age is zero. If the freshness
        // comparison were full-width, every pool would have been discarded and
        // `lastMedianTime` would still sit at the deployment timestamp.
        assertEq(oracle.medianAge(), 0, "a recently traded pool must count after the rollover");
        // 1 wei off P0 is Q112 fixed-point rounding in the TWAP, not drift.
        assertApproxEqAbs(oracle.lastPrice(), P0, 1, "and the price it yields is unchanged");
    }
}
