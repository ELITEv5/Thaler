// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerOracleTest } from "./ThalerOracle.t.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";
import { ThalerVault } from "../src/ThalerVault.sol";

/**
 * MAX_CONFIRMATION_FREEZE: the bound on how long the oracle may refuse to
 * converge.
 *
 * ── THE ARGUMENT THIS FILE ENCODES ────────────────────────────────────────
 *
 * The strict rule is "a target that has moved materially restarts the clock" —
 * never chase a market that is still moving. The intent is sound and is kept
 * below MAX_CONFIRMATION_FREEZE, verbatim.
 *
 * As an UNCONDITIONAL rule it has one fatal property, and
 * `test_APinnedMarketWasNeverWhatTheRestartCaughtAnyway` is the proof: the
 * rule keys off whether the price is SETTLED, and a manipulator pinning the
 * pools produces the steadiest price series that can exist, while an honest
 * crash produces a moving one. So it admitted the attacker it was written to
 * stop and rejected the market it was written to track.
 *
 * None of this makes manipulation cheaper. A pin costs CONFIRM_TIME_DOWN plus
 * the staircase, exactly as before. A drag now costs MAX_CONFIRMATION_FREEZE
 * plus the staircase, which is longer than the unconditional rule demands.
 */
contract OracleBoundedFreezeTest is ThalerOracleTest {
    /// @dev EXPLICIT storage clock, never `vm.warp(block.timestamp + x)` in a
    ///      loop. Under viaIR the optimizer treats TIMESTAMP as pure and hoists
    ///      it, so every iteration warps to the same instant — which is how a
    ///      whole earlier invariant campaign in this repo ran to completion
    ///      without ever advancing time. A test that silently stops moving the
    ///      clock asserts nothing.
    uint256 internal clock;

    function _pokeAt(uint256 market) internal {
        if (clock == 0) clock = block.timestamp;
        clock += 30 minutes;
        uint112 r1 = uint112((uint256(R_WPLS) * market) / 1e18);
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, r1);
        }
        vm.warp(clock);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        oracle.poke();
    }

    /// One poke per MIN_POKE_INTERVAL, the market dropping `dropBps` each time.
    function _fallingPoke(uint256 current, uint256 dropBps) internal returns (uint256 next) {
        next = (current * (10_000 - dropBps)) / 10_000;
        _pokeAt(next);
    }

    // ── The failure the bound removes ────────────────────────────────────────

    /// @dev A market falling faster than TARGET_SHIFT_BPS per poke restarted
    ///      the confirmation on EVERY poke, so `_stepTowardTarget()` was never
    ///      reached and the committed price did not move at all — for as long
    ///      as the fall continued. The harder the crash, the more completely
    ///      the oracle refused to admit it.
    function test_ASustainedFallIsEventuallyTracked() public {
        uint256 market = P0;

        // 11 hours of 4%-per-poke decline: inside the bound, so the strict
        // rule holds and the committed price is still pinned where it started.
        for (uint256 i; i < 22; i++) {
            market = _fallingPoke(market, 400);
        }
        assertLt(market, (P0 * 45) / 100, "precondition: the market really has collapsed");
        assertEq(oracle.lastPrice(), P0, "inside the bound the oracle holds, by the strict rule");
        assertGt(oracle.confirmationEpochStart(), 0, "the epoch has been running the whole time");

        // Crossing MAX_CONFIRMATION_FREEZE, the oracle stops waiting for a
        // settlement that is not coming.
        for (uint256 i; i < 4; i++) {
            market = _fallingPoke(market, 400);
        }
        assertLt(oracle.lastPrice(), P0, "past the bound the staircase runs");
    }

    /// And it keeps running, all the way down, instead of stalling again.
    function test_OnceForcedItConvergesOnTheMarket() public {
        uint256 market = P0;
        // 36 pokes = 18 hours at 4% per poke. Stops deliberately short of the
        // point where the pools themselves fall under MIN_RESERVE_USD and the
        // oracle correctly refuses to price at all — that is the depth floor
        // doing its job, and it is a different test.
        for (uint256 i; i < 36; i++) {
            market = _fallingPoke(market, 400);
        }
        assertLt(oracle.lastPrice(), (P0 * 70) / 100, "the oracle has tracked the collapse");
        assertGt(oracle.lastPrice(), market, "but is still above it: a staircase, not a chase");
    }

    // ── What the bound must NOT change ───────────────────────────────────────

    /// @dev The strict rule, preserved. Inside the bound a moving target still
    ///      restarts the clock and the committed price does not budge.
    function test_InsideTheBoundTheOracleStillRefusesToChase() public {
        uint256 market = P0;
        for (uint256 i; i < 10; i++) {
            market = _fallingPoke(market, 400);
        }
        assertEq(oracle.lastPrice(), P0, "no chasing");
    }

    /// @dev The forced branch retargets on every poke once the bound is passed.
    ///      It must not therefore grant a step on every poke: the rate limit is
    ///      STEP_SIZE_DOWN_BPS per STEP_PERIOD and forcing does not touch it.
    function test_ForcingDoesNotBypassTheStepRateLimit() public {
        uint256 market = P0;
        for (uint256 i; i < 26; i++) {
            market = _fallingPoke(market, 400);
        }
        uint256 afterFirstForce = oracle.lastPrice();
        assertLt(afterFirstForce, P0, "precondition: the bound has been crossed");

        // One more poke, one more period: at most one step of 3%.
        market = _fallingPoke(market, 400);
        uint256 moved = afterFirstForce - oracle.lastPrice();
        assertLe(moved, (afterFirstForce * oracle.STEP_SIZE_DOWN_BPS()) / 10_000, "one period, one step");
    }

    /// @dev A price that comes back through the committed value ends the
    ///      disagreement this epoch was about. The epoch must reset, or a choppy
    ///      market that merely crosses back and forth would accumulate epoch
    ///      time and force a step on noise.
    function test_AReversalResetsTheEpoch() public {
        uint256 market = P0;
        for (uint256 i; i < 10; i++) {
            market = _fallingPoke(market, 400);
        }
        uint256 duringFall = oracle.confirmationEpochStart();
        assertGt(duringFall, 0);

        // Back up through the committed price and far enough above it to be a
        // large move in its own right, so a fresh confirmation opens.
        _pokeAt((P0 * 130) / 100);

        assertGt(oracle.confirmationEpochStart(), duringFall, "a new epoch, not the old one continued");
    }

    /// @dev Convergence clears the epoch, so the next disagreement gets its own
    ///      full MAX_CONFIRMATION_FREEZE rather than inheriting a spent one.
    function test_ConvergenceClearsTheEpoch() public {
        // A move large enough to need confirmation, then held still so the
        // staircase can walk all the way onto it.
        uint256 held = (P0 * 97) / 100;
        _pokeAt(held);
        assertGt(oracle.confirmationEpochStart(), 0, "disagreeing");

        for (uint256 i; i < 10; i++) {
            _pokeAt(held);
        }
        // Within a wei or two: the mock's reserves are integers, so the median
        // the oracle derives is not bit-identical to the price asked for.
        assertApproxEqAbs(oracle.lastPrice(), held, 10, "converged");
        assertEq(oracle.confirmationEpochStart(), 0, "and the epoch is closed");
    }

    // ── Why the unbounded rule was backwards ─────────────────────────────────

    /// @dev THE POINT. An attacker pinning the pools is paying to hold a
    ///      specific number, which is the most stable series possible, so the
    ///      target never shifts and the restart never fires. The unbounded rule
    ///      cost this attacker nothing: they wait CONFIRM_TIME_DOWN and the
    ///      staircase starts, exactly as if the rule were not there. Every
    ///      second of freeze it bought was paid for by honest volatility.
    function test_APinnedMarketWasNeverWhatTheRestartCaughtAnyway() public {
        uint256 pinned = (P0 * 82) / 100; // 18% below, held dead flat

        _pokeAt(pinned);
        uint256 epoch = oracle.confirmationEpochStart();

        // Four hours of pinning. The target never moves, so nothing restarts.
        for (uint256 i; i < 8; i++) {
            _pokeAt(pinned);
        }

        assertEq(oracle.confirmationEpochStart(), epoch, "not one restart in four hours of pinning");
        assertLt(oracle.lastPrice(), P0, "the staircase ran on schedule for the attacker");
    }
}

// ─────────────────────────────────────────────────────────────────────────────

/**
 * The vault side of the same change: new debt is sized off the LOWER of the
 * committed price and any price a confirmation is holding out for.
 *
 * Why it is needed at all: the freshness gate keys off `medianAge()` (is
 * anyone maintaining the oracle?) rather than off the age of the committed
 * price, which is what stops a maintained oracle from looking "stale" for four
 * hours on every real move. The cost of that fix is that the oracle now stays
 * FRESH for the whole of a confirmation — so without this, minting would run
 * at the pre-move price for up to MAX_CONFIRMATION_FREEZE.
 */
contract ConservativeBorrowPriceTest is ThalerVaultTestBase {
    /// @dev The shape of the guarantee: a pending target BELOW the committed
    ///      price tightens how much may be borrowed, immediately, without the
    ///      oracle committing to that target.
    function test_APendingDropTightensBorrowingAtOnce() public {
        uint256 col = _collateralWorth(1500e18);
        vm.deal(alice, col);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));

        // At the committed price this collateral supports 1,000 of debt.
        oracle.setPendingTarget((PLS_PRICE * 70) / 100);

        // At 70% of it, it supports 700. The committed price has NOT moved.
        assertEq(oracle.price(), PLS_PRICE, "the oracle has committed to nothing");
        vm.prank(alice);
        vm.expectRevert(ThalerVault.InsufficientCollateral.selector);
        vault.mint(1000e18, address(0), address(0));

        vm.prank(alice);
        vault.mint(600e18, address(0), address(0));
        assertEq(vault.debtOf(alice), 600e18);
    }

    /// @dev A pending target ABOVE the committed price must grant nothing. The
    ///      minimum is what makes reading an unconfirmed value safe: the only
    ///      thing manipulating it can buy is a tighter limit.
    function test_APendingRiseGrantsNothing() public {
        uint256 col = _collateralWorth(1500e18);
        vm.deal(alice, col);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));

        oracle.setPendingTarget(PLS_PRICE * 10);

        vm.prank(alice);
        vm.expectRevert(ThalerVault.InsufficientCollateral.selector);
        vault.mint(1200e18, address(0), address(0));
    }

    /// @dev Withdrawals are held to the same conservative price, or collateral
    ///      could be pulled out against a valuation the market has left.
    function test_WithdrawalUsesTheConservativePriceToo() public {
        _open(alice, 1500e18, 500e18);
        _warp(vault.WITHDRAW_COOLDOWN() + 1);
        oracle.setPendingTarget((PLS_PRICE * 70) / 100);

        uint256 col = _collateralWorth(1500e18);
        vm.prank(alice);
        vm.expectRevert(ThalerVault.InsufficientCollateral.selector);
        vault.withdrawPLS(col / 3, address(0), address(0));
    }

    /// @dev And redemptions are NOT, deliberately. There a lower price pays out
    ///      MORE collateral per THLR, so honouring an unconfirmed target would
    ///      hand a manipulator an instant payout with no staircase to sit
    ///      through. Redemptions price off the committed value only.
    function test_RedemptionIgnoresTheUnconfirmedTarget() public {
        _open(alice, 3000e18, 1000e18);
        _open(bob, 1600e18, 1000e18);

        // The REDEEMER receives the collateral, so it is alice's balance that
        // measures what the redemption was priced at.
        uint256 before = alice.balance;
        oracle.setPendingTarget((PLS_PRICE * 50) / 100);

        vm.prank(alice);
        vault.redeem(100e18, 10, 10_000, address(0), address(0));

        // Priced at the committed value, a 100 THLR redemption draws ~100/price
        // of PLS less the fee — not the ~200/price a halved price would pay.
        uint256 atCommitted = (100e18 * 1e18) / PLS_PRICE;
        uint256 paid = alice.balance - before;
        assertGt(paid, 0, "the redemption happened");
        assertLt(paid, atCommitted, "fee comes off the top");
        assertGt(paid, (atCommitted * 80) / 100, "but it is the committed price, not half of it");
    }
}
