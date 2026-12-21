// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

/// `SAFE_CAPACITY_MULTIPLIER` moved from a compile-time constant to a bounded
/// deploy-time immutable. These cover the bound, since a deploy-time parameter
/// with no bound is a way of removing the check while appearing to keep it.
contract CapacityMultiplierTest is Test {
    MockPair[5] internal pairs;
    address internal wpls;

    uint112 constant R_WPLS = 1e28;
    uint112 constant R_STABLE = 5e22; // $50,000 a side

    function setUp() public {
        vm.warp(1_700_000_000);
        wpls = address(new MockERC20(18));
        address stable = address(new MockERC20(18));
        for (uint256 i; i < 5; i++) pairs[i] = new MockPair(wpls, stable, R_WPLS, R_STABLE);
    }

    function _deploy(uint256 multiplier) internal returns (ThalerOracle) {
        return new ThalerOracle(
            address(pairs[0]),
            address(pairs[1]),
            address(pairs[2]),
            address(pairs[3]),
            address(pairs[4]),
            wpls,
            multiplier
        );
    }

    function test_ZeroMultiplierIsRejected() public {
        vm.expectRevert(ThalerOracle.InvalidCapacityMultiplier.selector);
        _deploy(0);
    }

    function test_AMultiplierOverTheBoundIsRejected() public {
        ThalerOracle probe = _deploy(1);
        uint256 max = probe.MAX_CAPACITY_MULTIPLIER();

        vm.expectRevert(ThalerOracle.InvalidCapacityMultiplier.selector);
        _deploy(max + 1);

        // The bound itself is permitted.
        assertEq(_deploy(max).SAFE_CAPACITY_MULTIPLIER(), max);
    }

    /// @dev The whole point of the change: capacity is the chosen multiple of
    ///      real depth, and the figure is per-deployment rather than welded in.
    function test_CapacityIsTheChosenMultipleOfObservedDepth() public {
        uint256 depth = uint256(R_STABLE) * 5; // five pools, $50k a side

        assertEq(_deploy(5).maxSafeDebt(), depth * 5, "five");
        assertEq(_deploy(20).maxSafeDebt(), depth * 20, "twenty");
        assertEq(_deploy(1).maxSafeDebt(), depth * 1, "one");
    }

    /// @dev And the property that makes it not a growth limit: the SAME
    ///      deployment reports more capacity once the pools get deeper, with no
    ///      redeploy and nobody's permission. Growth is credited only once the
    ///      deeper depth has PERSISTED across the whole liquidity ring, which is
    ///      the flash-liquidity guard doing its job - so both halves are
    ///      asserted here, because a test that only showed the rise would be
    ///      describing a protocol this is not.
    function test_CapacityRisesWithPersistedDepthButNotWithFlashedDepth() public {
        ThalerOracle oracle = _deploy(5);
        uint256 before = oracle.maxSafeDebt();

        // Liquidity arrives: every pool doubles on the stable side.
        for (uint256 i; i < 5; i++) pairs[i].setReserves(R_WPLS * 2, R_STABLE * 2);

        // Not credited yet. The ring still holds the shallower observation, and
        // `maxSafeDebt` takes the minimum of that and current depth.
        assertEq(oracle.maxSafeDebt(), before, "depth that just appeared buys no capacity");

        // It is credited once the deeper depth has survived the whole ring.
        uint256 clock = block.timestamp;
        for (uint256 i; i < oracle.LIQUIDITY_BUF_SIZE(); i++) {
            clock += oracle.LIQUIDITY_SAMPLE_INTERVAL();
            vm.warp(clock);
            oracle.poke();
        }

        assertEq(oracle.maxSafeDebt(), before * 2, "persisted depth raises capacity on its own");
    }
}
