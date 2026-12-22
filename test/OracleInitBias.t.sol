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
        // and brings each pool inside MAX_PRICE_AGE so it counts.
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
}
