// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console2 } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

/**
 * Does a well-kept oracle ever report itself stale?
 *
 * A keeper poking every 30 minutes without fail is the maintained case. If
 * `lastUpdateTimestamp` goes an hour without moving while that keeper is doing
 * its job, then every freshness check built on it -- a one-hour isUXSafe(),
 * priceWithStatus().stale, the 24h STALE_FALLBACK_AFTER -- cannot
 * tell "nobody is calling me" from "I am deliberately holding the price".
 */
contract OracleFreshnessTest is Test {
    uint256 internal constant START = 1_700_000_000;
    uint112 constant R_WPLS = 1e28;
    uint112 constant R_STABLE = 5e22;

    uint256 internal nowTs;   // explicit clock: block.timestamp is NOT a snapshot under viaIR
    ThalerOracle internal oracle;
    MockPair[5] internal pairs;
    address internal wpls;

    function setUp() public {
        nowTs = START;
        vm.warp(nowTs);
        wpls = address(new MockERC20(18));
        address stable = address(new MockERC20(18));
        for (uint256 i; i < 5; i++) pairs[i] = new MockPair(wpls, stable, R_WPLS, R_STABLE);
        oracle = new ThalerOracle(
            address(pairs[0]), address(pairs[1]), address(pairs[2]),
            address(pairs[3]), address(pairs[4]), wpls, 5
        );
        oracle.linkVault(address(this));
    }

    function _move(uint256 bps) internal {
        for (uint256 i; i < 5; i++) pairs[i].setPriceBps(bps);
    }

    function _keep(uint256 cycles) internal {
        for (uint256 i; i < cycles; i++) {
            nowTs += 30 minutes;
            vm.warp(nowTs);
            for (uint256 j; j < 5; j++) pairs[j].sync(); // pools keep trading
            oracle.poke();
        }
    }

    /// An oracle nobody feeds SHOULD go stale and fall back. The point of the
    /// split clock is to distinguish this from the held-price case, not to
    /// suppress it.
    function test_AbandonedOracleDoesGoStale() public {
        _keep(2);
        (,, bool freshStale,,,) = oracle.priceWithStatus();
        assertFalse(freshStale);

        nowTs += 25 hours;
        vm.warp(nowTs);
        (,, bool stale, bool fellBack, uint256 age,) = oracle.priceWithStatus();
        assertTrue(stale, "25h without a median must read as stale");
        assertTrue(fellBack, "stale must fall back to the clamped spot");
        assertEq(age, 25 hours);
    }

    /// The held price is not held forever: once the confirmation ripens the
    /// staircase moves, and the price clock catches back up to the median clock.
    function test_HeldPriceResumesAfterConfirmation() public {
        _keep(2);
        uint256 settled = oracle.lastPrice();
        _move(8000);
        _keep(8); // four hours: CONFIRM_TIME_DOWN
        assertEq(oracle.lastPrice(), settled, "nothing may commit before the clock ripens");

        _keep(1); // first step past the confirmation
        assertLt(oracle.lastPrice(), settled, "the staircase must move once ripe");
        assertEq(oracle.medianAge(), 0);
        (,,,, uint256 age,) = oracle.priceWithStatus();
        assertEq(age, 0);
    }

    function test_PerfectKeeperNeverReportsStale() public {
        // Let the TWAP settle on the starting price.
        _keep(2);
        uint256 settled = oracle.lastPrice();
        assertGt(settled, 0);

        // Collateral falls 20% -- a real move, well past the 1% instant floor
        // and the 3% recovery band, so the staircase holds a confirmation.
        _move(8000);

        // The keeper does its job perfectly for four hours.
        for (uint256 i; i < 8; i++) {
            _keep(1);
            (,, bool stale,, uint256 medianAgeSecs, bool holding) = oracle.priceWithStatus();
            console2.log("after poke", i + 1);
            console2.log("   price age ", nowTs - oracle.lastUpdateTimestamp());
            console2.log("   median age", medianAgeSecs);
            console2.log("   price     ", oracle.lastPrice());
            if (stale) console2.log("   >>> REPORTS STALE");
            if (holding) console2.log("   (holding: confirmation pending)");

            // The liveness signal must stay fresh for a keeper doing its job,
            // whatever the staircase is holding back.
            assertLt(medianAgeSecs, 1 hours, "a maintained oracle looked unmaintained");
            assertFalse(stale, "a maintained oracle reported itself stale");
        }
    }
}
