// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerOracleTest } from "./ThalerOracle.t.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/**
 * THE NO-KEEPER MODEL.
 *
 * Thaler ships with no privileged keeper and no funded bot: `poke()` is
 * permissionless and whoever needs a fresh price produces one. That is a
 * deliberate choice, and it rests on properties this file holds to account.
 *
 * The one it is written for is the property that nearly went unnoticed. The
 * rolling liquidity minimum — the thing that stops debt capacity being
 * inflated by flash liquidity — is fed ONLY by `poke()` and by the vault's own
 * price call. A day with neither empties the 24h window, and an empty window
 * used to mean "no history", which `maxSafeDebt` resolved by trusting raw
 * current depth. So the protection switched itself off exactly when nobody was
 * watching, and the first caller back could borrow against liquidity they flash
 * in themselves: their own call pushes the inflated sample before anything
 * reads it, so even a one-sample fallback would have read the inflated number.
 *
 * It was never reachable at launch, because the hard debt ceiling binds far
 * below the depth-derived cap. It becomes reachable the moment that ceiling is
 * raised to where the depth cap is the real constraint, which is the entire
 * point of raising it.
 */
contract NoKeeperLiquidityTest is ThalerOracleTest {
    uint256 internal constant HONEST_DEPTH = uint256(R_STABLE) * 5;

    function _inflate(uint256 multiple) internal {
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(uint112(uint256(R_WPLS) * multiple), uint112(uint256(R_STABLE) * multiple));
        }
    }

    /// @dev THE REGRESSION. Quiet for longer than LIQUIDITY_WINDOW, then one
    ///      caller arrives with flash liquidity in hand.
    function test_AQuietDayDoesNotReopenTheFlashLiquidityHole() public {
        uint256 honest = oracle.maxSafeDebt();
        assertEq(honest, HONEST_DEPTH * oracle.SAFE_CAPACITY_MULTIPLIER(), "precondition: honest capacity");

        // Nobody calls anything for a day and an hour. Every sample in the ring
        // is now older than the window.
        vm.warp(block.timestamp + oracle.LIQUIDITY_WINDOW() + 1 hours);

        _inflate(10);
        assertEq(oracle.maxSafeDebt(), honest, "an empty window must not credit flashed depth");

        // And the caller's own poke, which pushes the inflated sample, must not
        // change that either: the honest samples the ring still holds remain in
        // the minimum.
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        oracle.poke();
        assertEq(oracle.maxSafeDebt(), honest, "nor may pushing the inflated sample itself");
    }

    /// @dev The other half of the guarantee, or the fix would just be a freeze:
    ///      depth that is REAL — that persists across the window — is credited.
    function test_DepthThatPersistsIsCredited() public {
        uint256 honest = oracle.maxSafeDebt();
        _inflate(10);

        // Nine samples at the sample interval, which is more than fills the
        // eight-slot ring and spans the whole window.
        uint256 clock = block.timestamp;
        for (uint256 i; i < 9; i++) {
            clock += oracle.LIQUIDITY_SAMPLE_INTERVAL();
            vm.warp(clock);
            for (uint256 j; j < 5; j++) {
                pairs[j].sync();
            }
            oracle.poke();
        }

        assertEq(oracle.maxSafeDebt(), honest * 10, "depth held for a full window is real depth");
    }

    /// @dev And the fallback is a floor, not a ceiling: depth that FALLS is
    ///      recognised immediately, quiet window or not. Capacity may always
    ///      shrink without waiting.
    function test_DepthThatFallsIsRecognisedImmediately() public {
        uint256 honest = oracle.maxSafeDebt();
        vm.warp(block.timestamp + oracle.LIQUIDITY_WINDOW() + 1 hours);

        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, uint112(uint256(R_STABLE) / 2));
        }
        assertEq(oracle.maxSafeDebt(), honest / 2, "a fall needs no confirmation");
    }
}

/**
 * The second property the no-keeper model rests on: no SINGLE poke is
 * dangerous. The worry is specific — a poke refreshes the freshness clock, so
 * one poke arriving into a crash re-enables minting while the committed price
 * is still up where the staircase left it.
 *
 * It cannot, because the same call publishes `pendingTarget()`, and the vault
 * borrows at the MINIMUM of the committed price and that target
 * (`_conservativePrice`, proven vault-side in ConservativeBorrowPriceTest).
 * This file proves the oracle half: that the target is published by the very
 * first poke, long before the staircase commits to anything.
 */
contract NoKeeperSinglePokeTest is ThalerOracleTest {
    function test_OnePokeIntoACrashPublishesTheTargetBeforeCommittingToIt() public {
        assertEq(oracle.lastPrice(), P0, "precondition");
        assertEq(oracle.pendingTarget(), 0, "precondition: nothing pending");

        // The market fell 40% and stayed there for twenty hours with nobody
        // calling, so the TWAP over that silence is the crashed price.
        uint256 crashed = (P0 * 60) / 100;
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * crashed) / 1e18));
        }
        vm.warp(block.timestamp + 20 hours);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        oracle.poke();

        // The committed price has not moved: a 40% fall is far past
        // TARGET_SHIFT_BPS, so it has to be confirmed and then walked down.
        assertEq(oracle.lastPrice(), P0, "the staircase commits to nothing on one poke");
        // But the number the vault borrows against already has.
        assertApproxEqAbs(oracle.pendingTarget(), crashed, 2, "the target is published immediately");
    }

    /// @dev The asymmetry, stated as a test. The same single poke into a RISE
    ///      publishes a target too, and it grants nothing: the vault takes the
    ///      minimum, so an unconfirmed rise is simply ignored until the
    ///      staircase commits. Manipulating `pendingTarget` can only ever
    ///      tighten borrowing, which is why reading an unconfirmed value is
    ///      safe at all.
    function test_OnePokeIntoARisePublishesATargetThatGrantsNothing() public {
        uint256 risen = (P0 * 140) / 100;
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * risen) / 1e18));
        }
        vm.warp(block.timestamp + 20 hours);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        oracle.poke();

        assertEq(oracle.lastPrice(), P0, "unchanged, as with a fall");
        assertGt(oracle.pendingTarget(), P0, "the target is above the committed price");
        // min(committed, pending) == committed, so nothing is granted. The
        // vault-side proof is test_APendingRiseGrantsNothing.
    }
}

/**
 * `ThalerLens.pokeStatus()` is part of the no-keeper model rather than a
 * convenience: it is how a UI or a community-written bot sees, in one call,
 * that the oracle is behind and what calling `poke()` would do about it.
 */
contract NoKeeperPokeStatusTest is ThalerVaultTestBase {
    function test_PokeStatusReportsWhatACallerNeeds() public {
        oracle.setPendingTarget((PLS_PRICE * 80) / 100);
        oracle.setPokeState(false, 1200, 9, 12);
        oracle.setMedianAge(vault.MAX_MEDIAN_AGE() + 1);

        (
            uint256 committed,
            uint256 target,
            uint256 ageSeconds,
            bool pokeable,
            uint256 untilPokeable,
            uint256 behindPeriods,
            uint256 behindCapped,
            bool mintable
        ) = lens.pokeStatus();

        assertEq(committed, PLS_PRICE, "the committed price");
        assertEq(target, (PLS_PRICE * 80) / 100, "the unconfirmed target, already in force for borrowing");
        assertEq(ageSeconds, vault.MAX_MEDIAN_AGE() + 1, "how stale the median is");
        assertFalse(pokeable, "inside the cooldown");
        assertEq(untilPokeable, 1200, "and how long until it is not");
        assertEq(behindPeriods, 9, "periods a call would consume");
        assertEq(behindCapped, 12, "and the cap on them");
        assertFalse(mintable, "a median past MAX_MEDIAN_AGE gates minting");
    }

    /// @dev The boundary itself, because this is the exact gate a poke button
    ///      exists to clear and a UI that shows it one second wrong is worse
    ///      than one that shows nothing. The check is `>`, so a median of
    ///      EXACTLY MAX_MEDIAN_AGE still lends; one second more does not.
    function test_TheMintingGateIsInclusiveAtMaxMedianAge() public {
        oracle.setMedianAge(vault.MAX_MEDIAN_AGE());
        (,,,,,,, bool atTheLimit) = lens.pokeStatus();
        assertTrue(atTheLimit, "exactly MAX_MEDIAN_AGE is still fresh enough");

        oracle.setMedianAge(vault.MAX_MEDIAN_AGE() + 1);
        (,,,,,,, bool pastIt) = lens.pokeStatus();
        assertFalse(pastIt, "one second past it is not");
    }

    /// @dev The state a UI shows when nothing needs doing.
    function test_PokeStatusOnAFreshOracle() public {
        (,, uint256 ageSeconds, bool pokeable,, uint256 behindPeriods,, bool mintable) = lens.pokeStatus();
        assertEq(ageSeconds, 0, "fresh");
        assertTrue(pokeable, "and callable");
        assertEq(behindPeriods, 0, "with nothing to catch up");
        assertTrue(mintable, "so the vault will lend");
    }
}
