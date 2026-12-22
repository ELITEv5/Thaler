// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/**
 * The retained loss reserve.
 *
 * Raising INTEREST_BPS to 100 and keeping a quarter of it is only worth
 * anything if the quarter cannot be taken back out again. `surplusBuffer`
 * could not hold a reserve, because `sweepSurplusToPool()` is a permissionless
 * drain that hands the entire balance to depositors the moment there are any —
 * so a reserve kept there would be emptied by any passer-by, for ever.
 *
 * These tests pin the three properties that make `lossReserve` a reserve:
 * it accrues, it cannot be paid out, and it is spent on bad debt before
 * depositors' money is.
 */
contract LossReserveTest is ThalerVaultTestBase {
    function test_AQuarterOfInterestIsRetained() public {
        _open(alice, 2000e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();

        // 1% of 1,000 is 10; a quarter of that is 2.5.
        assertApproxEqRel(vault.lossReserve(), 2.5e18, 0.01e18, "the reserve takes 25%");
        assertApproxEqRel(vault.surplusBuffer(), 7.5e18, 0.01e18, "depositors keep 75%");
    }

    /// Both balances are real tokens this contract holds, not notional
    /// counters. The whole reason interest is minted on accrual is that a
    /// counter cannot settle anybody's debt.
    function test_BothBalancesAreRealHeldTokens() public {
        _open(alice, 2000e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();

        assertEq(
            vault.lossReserve() + vault.surplusBuffer(),
            thlr.balanceOf(address(vault)),
            "the ledgers must match the custody"
        );
    }

    /// THE property the separate balance exists for.
    function test_NoPathPaysTheReserveToDepositors() public {
        _open(alice, 4000e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();

        uint256 reserved = vault.lossReserve();
        assertGt(reserved, 0, "precondition: something to protect");

        // The drain that would have emptied a reserve kept in `surplusBuffer`.
        vm.prank(alice);
        vault.provideToStabilityPool(500e18);
        vault.sweepSurplusToPool();

        assertEq(vault.surplusBuffer(), 0, "the buffer is swept, as it should be");
        assertEq(vault.lossReserve(), reserved, "the reserve is not");
    }

    /// Accrual stops at 5% of outstanding debt rather than growing without
    /// bound, because there is no governance here to decide when it is enough.
    function test_TheReserveStopsAtItsCap() public {
        _open(alice, 20_000e18, 1000e18);

        // 25% of 1%/yr is 0.25%/yr of debt, so the 5% cap needs ~20 years.
        _warp(40 * 365 days);
        vault.realizeInterest();

        uint256 cap = vault.lossReserveCap();
        assertGt(cap, 0);
        assertEq(vault.lossReserve(), cap, "accrual must stop exactly at the cap");

        // Once capped, accrual is THROTTLED TO THE CAP'S OWN GROWTH rather
        // than stopped outright, because the cap is 5% of outstanding debt and
        // debt keeps growing with interest. That is the intended behaviour: a
        // reserve meant to be a fixed share of debt has to track it.
        //
        // What matters is that this cannot run away. At the cap the reserve
        // can only take 5% x 1% = 0.05% of debt per year, against the 0.25% it
        // would take unconstrained — so the throttle is a factor of five, and
        // the reserve converges on the cap instead of compounding past it.
        uint256 held = vault.lossReserve();
        uint256 debtBefore = vault.totalDebt();
        _warp(365 days);
        vault.realizeInterest();

        assertEq(vault.lossReserve(), vault.lossReserveCap(), "it must stay pinned to the cap");

        uint256 grew = vault.lossReserve() - held;
        uint256 unconstrained = ((debtBefore / 100) * RESERVE_CUT_BPS) / 10_000;
        assertLt(grew, unconstrained / 4, "a capped reserve must take far less than its full share");
        assertGt(vault.surplusBuffer(), 0, "and the rest of the fee must reach depositors");
    }

    uint256 internal constant RESERVE_CUT_BPS = 2500;

    /// @dev THE WIND-DOWN PROPERTY, and the defect that made the valve
    ///      necessary. Interest is minted the moment it is owed, so supply
    ///      always equals debt — which means any token held somewhere
    ///      unreachable is a token some borrower needs and cannot obtain.
    ///      Without `releaseExcessReserve()` the shortfall was permanent and
    ///      the last borrowers could never clear their positions at any price.
    ///
    ///      It cannot be zero while a reserve exists, and should not be: the
    ///      reserve is doing a job. What matters is that it is BOUNDED by the
    ///      cap and SHRINKS with the debt, so repayment always makes room for
    ///      more repayment.
    function test_TheUnreachableShareIsBoundedByTheCap() public {
        _open(alice, 20_000e18, 5000e18);
        _warp(365 days);
        vault.realizeInterest();
        vault.releaseExcessReserve();

        assertEq(vault.badDebtAccumulated(), 0, "precondition: nothing is written off");

        uint256 unreachable = thlr.totalSupply() - vault.lossReserve();
        assertLt(unreachable, vault.totalDebt(), "a reserve does withhold something");
        assertLe(vault.lossReserve(), vault.lossReserveCap(), "but never more than the cap");
    }

    /// And the shrinking half: repay, and the cap falls with the debt, so the
    /// reserve hands back what it is no longer entitled to hold. Repeated,
    /// this converges on zero debt and zero reserve — which is what makes a
    /// full wind-down possible at all.
    function test_RepayingDebtReleasesReserveToFundMoreRepayment() public {
        _open(alice, 200_000e18, 50_000e18);
        // Long enough that the reserve is substantial against the debt.
        _warp(20 * 365 days);
        vault.realizeInterest();

        uint256 before = vault.lossReserve();
        assertGt(before, 0, "precondition: a reserve exists");

        // Alice repays what she borrowed, cutting the debt hard.
        uint256 held = thlr.balanceOf(alice);
        vm.prank(alice);
        vault.repay(held, address(0), address(0));

        uint256 poolBefore = vault.surplusBuffer();
        vault.releaseExcessReserve();

        assertLt(
            vault.lossReserve(), before, "the reserve must give back what the cap no longer covers"
        );
        assertEq(
            vault.lossReserve(), vault.lossReserveCap(), "and must land exactly on the new cap"
        );
        assertEq(
            vault.surplusBuffer() - poolBefore,
            before - vault.lossReserve(),
            "every released token must arrive somewhere reachable"
        );
    }

    /// The protected portion is NOT releasable, which is what keeps this from
    /// being the `sweepSurplusToPool()` drain all over again.
    function test_ReleasingCannotTouchTheProtectedPortion() public {
        _open(alice, 20_000e18, 5000e18);
        _warp(365 days);
        vault.realizeInterest();

        uint256 held = vault.lossReserve();
        assertGt(held, 0);
        assertLt(held, vault.lossReserveCap(), "precondition: below the cap, so nothing is excess");

        vault.releaseExcessReserve();
        assertEq(vault.lossReserve(), held, "a reserve under its cap must be untouchable");
    }

    /// @dev Spent before depositors' money is. Reaching past a provisioned
    ///      reserve into money depositors are owed would charge them for a
    ///      loss the protocol had already set aside for.
    ///
    ///      THE LOSS MUST BE SMALLER THAN THE RESERVE or this proves nothing:
    ///      a loss large enough to exhaust the reserve AND bite into the
    ///      surplus leaves the same final state whichever order they were
    ///      consumed in. An earlier version of this test made exactly that
    ///      mistake and passed regardless of the ordering it claimed to pin.
    function test_TheReserveIsSpentOnBadDebtBeforeTheSurplus() public {
        (uint256 reserveBefore, uint256 bufferBefore, uint256 bad) =
            _smallLossAgainstALargeReserve();

        assertLt(bad, reserveBefore, "the loss must be smaller than the reserve to prove an order");
        assertEq(vault.lossReserve(), reserveBefore - bad, "the reserve pays, exactly");
        assertEq(vault.surplusBuffer(), bufferBefore, "and depositors' money is not touched at all");
        assertEq(vault.badDebtAccumulated(), 0, "the loss is fully absorbed");
    }

    /// @dev Reconciliation BURNS. Netting the two counters and burning nothing
    ///      would leave the unbacked supply in circulation and the repair
    ///      purely notional.
    ///
    ///      Accounted EXACTLY, separating the two burns. A liquidation burns
    ///      the THLR the liquidator repaid as well, so a lower bound on the
    ///      total reduction is satisfied by that burn alone and says nothing
    ///      about whether reconciliation burned anything — which is what an
    ///      earlier version of this test actually asserted.
    function test_ReconcilingBurnsSupplyRatherThanNettingCounters() public {
        (uint256 reserveBefore,, uint256 bad) = _smallLossAgainstALargeReserve();
        uint256 reconciled = reserveBefore - vault.lossReserve();

        assertEq(reconciled, bad, "the whole loss came out of the reserve");
        assertEq(
            thlr.totalSupply(),
            supplyBeforeLiquidation - lastRepaid - reconciled,
            "supply must fall by the repayment AND the reconciliation, separately"
        );
    }

    uint256 internal supplyBeforeLiquidation;
    uint256 internal lastRepaid;

    /// Builds a reserve far larger than the loss it then inflicts, so the
    /// ordering and the burn are both observable. Returns the reserve and
    /// buffer as they stood immediately before the liquidation, and the bad
    /// debt it produced.
    function _smallLossAgainstALargeReserve()
        internal
        returns (uint256 reserveBefore, uint256 bufferBefore, uint256 bad)
    {
        // A large, long-lived position: twenty years of interest on 50,000
        // builds a reserve in the thousands.
        _open(bob, 200_000e18, 50_000e18);
        // And a position barely above MIN_DEBT, whose total loss is single
        // digits — orders of magnitude under the reserve.
        _open(alice, 12e18, 8e18);

        _warp(20 * 365 days);
        vault.realizeInterest();
        vault.releaseExcessReserve();

        reserveBefore = vault.lossReserve();
        bufferBefore = vault.surplusBuffer();

        // Strip Alice's collateral entirely while debt remains: a PARTIAL
        // liquidation at a price that leaves the collateral worth far less
        // than the debt. A full one cancels all the debt by definition.
        uint256 repayAmount = vault.debtOf(alice) / 5; // the 20% partial floor
        _fundInterest(bob, repayAmount);
        oracle.setPrice(PLS_PRICE / 100);

        // `_fundInterest` mints from a whale, which realizes interest again
        // and moves both balances, so everything is re-read immediately
        // before the liquidation rather than carried across it.
        reserveBefore = vault.lossReserve();
        bufferBefore = vault.surplusBuffer();
        supplyBeforeLiquidation = thlr.totalSupply();

        vm.prank(bob);
        vault.liquidate(alice, repayAmount, address(0), address(0));
        lastRepaid = repayAmount;

        bad = reserveBefore - vault.lossReserve();
    }

    /// @dev THE ACCEPTANCE CRITERION: a complete, finite exit. Zero debt,
    ///      zero reserve, nothing stranded, collateral returned — using only
    ///      permitted operations, with no fresh borrowing and no manufactured
    ///      bad debt to unlock it.
    ///
    ///      It needed three separate things to be true, and none of them was:
    ///      the reserve had to release (a one-way reserve is a trap), the cap
    ///      had to collapse below MIN_DEBT (convergence is useless when the
    ///      contract forbids the intermediate states), and claimless pool
    ///      residue had to become settleable (supply equals debt, so a token
    ///      nobody can claim is debt nobody can repay).
    ///
    ///      The loop is also the real procedure a last borrower follows.
    ///
    ///      Convergence toward zero is not enough on its own, because the
    ///      contract forbids the intermediate states. `repay` rejects a
    ///      remainder under MIN_DEBT and `closeVault` wants the whole debt in
    ///      hand, so a reserve holding 5% at the bottom leaves a borrower who
    ///      can neither repay partially nor close. That is why the cap
    ///      collapses to zero below MIN_DEBT rather than merely shrinking.
    ///
    ///      The loop is also the real procedure a last borrower would follow,
    ///      and it is worth noticing that it needs the Stability Pool: the
    ///      buffer can only be moved by `sweepSurplusToPool()`, which needs a
    ///      depositor, and the borrower can be that depositor with the THLR
    ///      they already hold.
    function test_ASoleBorrowerCanCompletelyExit() public {
        _open(alice, 4000e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();

        assertGt(vault.lossReserve(), 0, "precondition: a reserve exists to get in the way");
        assertGt(vault.surplusBuffer(), 0, "precondition: and a buffer too");
        uint256 plsBefore = alice.balance;
        (uint256 colOwed,,,) = vault.vaults(alice);
        assertGt(colOwed, 0, "precondition: there is collateral to get back");

        uint256 rounds;
        for (; rounds < 10; rounds++) {
            if (vault.debtOf(alice) == 0) break;

            vault.releaseExcessReserve();

            // Residue first: once nothing in the pool is claimable it has to
            // stop being counted as somebody's, or it is debt that can never
            // be settled.
            if (vault.stabilityDepositorCount() == 0 && vault.totalStabilityDeposits() > 0) {
                vault.absorbPoolResidue();
            }

            // Then the buffer, which only a depositor can move. The borrower
            // can be that depositor with the THLR they already hold.
            if (
                vault.surplusBuffer() > 0
                    && vault.totalStabilityDeposits() < vault.MIN_PAYABLE_POOL()
            ) {
                uint256 spare = thlr.balanceOf(alice);
                uint256 seed = vault.MIN_PAYABLE_POOL() * 10;
                if (spare >= seed) {
                    vm.prank(alice);
                    vault.provideToStabilityPool(seed);
                }
            }
            if (
                vault.surplusBuffer() > 0
                    && vault.totalStabilityDeposits() >= vault.MIN_PAYABLE_POOL()
            ) {
                vault.sweepSurplusToPool();
            }
            if (vault.getCompoundedStabilityDeposit(alice) > 0) {
                _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
                // REALIZE FIRST, then read, then withdraw, all at one
                // timestamp: `withdrawFromStabilityPool` realizes interest
                // itself, so reading beforehand leaves a cooldown's worth of
                // freshly credited fees behind every single time. Read before
                // the prank too — a staticcall consumes it.
                vault.realizeInterest();
                uint256 deposited = vault.getCompoundedStabilityDeposit(alice);
                vm.prank(alice);
                vault.withdrawFromStabilityPool(deposited);
            }

            vault.realizeInterest();
            uint256 debt = vault.debtOf(alice);
            uint256 held = thlr.balanceOf(alice);

            if (held >= debt) {
                vm.prank(alice);
                vault.closeVault();
                break;
            }

            // Leave a hair above MIN_DEBT: the share conversion rounds up, so
            // repaying exactly `debt - MIN_DEBT` can land a wei under the
            // floor and be refused.
            uint256 floor_ = vault.MIN_DEBT() + 1e15;
            uint256 headroom = debt > floor_ ? debt - floor_ : 0;

            // KEEP A SEED. `sweepSurplusToPool()` needs a depositor, and the
            // only way to become one is to hold THLR — so a borrower who
            // repays down to a zero balance while the buffer still holds
            // tokens can no longer reach them, and with no other holder in
            // existence nobody can do it for them. Retaining a dust amount
            // avoids it. This is a real liveness quirk of the buffer, not of
            // the reserve, and it predates both; it is recorded here because
            // this is the test that would have hidden it.
            uint256 seed = 1e15;
            uint256 spendable = held > seed ? held - seed : 0;
            uint256 amount = spendable < headroom ? spendable : headroom;
            if (amount == 0) break; // stuck: the assertions below will say so
            vm.prank(alice);
            vault.repay(amount, address(0), address(0));
        }

        // ── THE COMPLETE EXIT ───────────────────────────────────────────────
        // Zero debt, zero reserve, nothing stranded, collateral back in the
        // borrower's hands — reached by a finite sequence of permitted calls,
        // with no fresh borrowing and no manufactured bad debt.
        assertEq(vault.debtOf(alice), 0, "the borrower must be able to finish");
        assertEq(vault.totalDebt(), 0, "the system must reach zero debt");
        assertEq(vault.lossReserve(), 0, "nothing left in the reserve");
        assertEq(vault.badDebtAccumulated(), 0, "and nothing written off to get there");
        assertEq(vault.stabilityDepositorCount(), 0, "and no phantom depositor left behind");

        // A last wei of residue survives the final sweep. It is settleable by
        // the same rule as any other, and once the debt is zero it is simply
        // supply with nothing behind it rather than a claim on anybody.
        if (vault.totalStabilityDeposits() > 0) vault.absorbPoolResidue();
        assertEq(vault.totalStabilityDeposits(), 0, "nothing stranded in the pool");
        assertLt(thlr.totalSupply(), 1e6, "and what supply remains is dust, owed to no one");

        (uint256 col,,,) = vault.vaults(alice);
        assertEq(col, 0, "the position must be closed");

        // ALL of it, not merely some. `assertGt` would pass on a single wei.
        // Nothing else in this scenario pays Alice PLS — there is no
        // liquidation, so she earns no collateral gain as a depositor — so
        // the increase must be exactly the collateral the vault held.
        assertEq(
            alice.balance - plsBefore,
            colOwed,
            "every wei of collateral must come back, not just a positive amount"
        );
        assertEq(vault.collateralSurplus(alice), 0, "and none left behind unclaimed");
        assertEq(vault.totalCollateral(), 0, "the vault must hold no borrower collateral");
    }

    /// @dev PROVENANCE CHECK for the residue the exit test runs into. I had
    ///      claimed it was inherited from the Liquity port rather than caused
    ///      by the reserve; that was an assertion, not a measurement, so here
    ///      is the measurement.
    ///
    ///      Nothing here touches `lossReserve`: one depositor, fee
    ///      distribution, one full withdrawal. If the pool still holds
    ///      something no depositor can claim, the residue is a property of
    ///      `_creditFeeToPool`'s rounding and predates every reserve change.
    function test_WhereThePoolResidueComesFrom() public {
        _open(alice, 40_000e18, 10_000e18);
        vm.prank(alice);
        vault.provideToStabilityPool(1000e18);

        _warp(365 days);
        vault.realizeInterest();

        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);

        // REALIZE FIRST. `withdrawFromStabilityPool` realizes interest itself,
        // which credits fresh fees to this very depositor AFTER the amount was
        // read — so reading before realizing always leaves a cooldown's worth
        // of interest behind, and repeating the cycle never catches up.
        vault.realizeInterest();
        uint256 deposited = vault.getCompoundedStabilityDeposit(alice);
        vm.prank(alice);
        vault.withdrawFromStabilityPool(deposited);

        assertEq(vault.getCompoundedStabilityDeposit(alice), 0, "the sole depositor is fully out");

        // ...and the pool is NOT empty. A thousand wei, owed to nobody, with
        // no reserve involved in producing it. The residue is a property of
        // `_creditFeeToPool`'s rounding, which the reserve work did not touch
        // — the reserve only changes how much flows through it. What the
        // reserve DID add is a second consumer of the faulty `deposits == 0`
        // test, which is how a thousand wei comes to strand whole THLR.
        assertEq(vault.totalStabilityDeposits(), 1000, "an unowned residue is left behind");
    }

    /// @dev SEVERITY PROBE. Is the claimless-pool problem confined to
    ///      wind-down, or does it leak revenue during ordinary operation?
    ///      Once ANY depositor has fully withdrawn, residue remains, so
    ///      `deposits == 0` reads false for ever after — and every subsequent
    ///      distribution while the pool is otherwise empty is credited to
    ///      nobody. Measured rather than asserted.
    function test_RevenueIsNotDestroyedWhileThePoolIsClaimless() public {
        _open(alice, 40_000e18, 10_000e18);

        // A depositor comes and goes, leaving residue behind.
        vm.prank(alice);
        vault.provideToStabilityPool(1000e18);
        // TWO distributions: residue is per-distribution rounding, so a single
        // one leaves none and would hide the effect entirely.
        _warp(365 days);
        vault.realizeInterest();
        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vault.realizeInterest();
        uint256 deposited = vault.getCompoundedStabilityDeposit(alice);
        vm.prank(alice);
        vault.withdrawFromStabilityPool(deposited);

        assertEq(vault.getCompoundedStabilityDeposit(alice), 0, "depositor fully out");
        uint256 residue = vault.totalStabilityDeposits();
        assertGt(residue, 0, "precondition: residue remains");

        // Now a year of interest with nobody in the pool.
        uint256 bufferBefore = vault.surplusBuffer();
        _warp(365 days);
        vault.realizeInterest();

        uint256 earned = vault.surplusBuffer() - bufferBefore;
        uint256 absorbed = vault.totalStabilityDeposits() - residue;

        // Before the fix this measured 75 THLR absorbed and nothing earned:
        // a full year of depositor revenue destroyed by 1,000 wei of residue,
        // during ordinary operation rather than at wind-down.
        assertEq(absorbed, 0, "nothing may be credited to a pool nobody can claim");
        assertGt(earned, 0, "the revenue must reach the buffer instead");
        assertApproxEqRel(earned, 75e18, 0.01e18, "and all of it, not part");
    }

    /// @dev `absorbPoolResidue()` moves other people's money, so the thing
    ///      that matters most about it is what it REFUSES to do. A live
    ///      depositor must make it revert, and their claim must be untouched.
    function test_ResidueCannotBeAbsorbedWhileADepositorExists() public {
        _open(alice, 40_000e18, 10_000e18);
        vm.prank(alice);
        vault.provideToStabilityPool(1000e18);
        _warp(365 days);
        vault.realizeInterest();

        assertEq(vault.stabilityDepositorCount(), 1, "precondition: somebody is owed");
        uint256 claim = vault.getCompoundedStabilityDeposit(alice);
        assertGt(claim, 0);

        vm.expectRevert(ThalerVault.DepositorsRemain.selector);
        vault.absorbPoolResidue();

        assertEq(vault.getCompoundedStabilityDeposit(alice), claim, "the claim must be untouched");
        assertGt(vault.totalStabilityDeposits(), 0, "and the pool still holds it");
    }

    /// And the count must survive the paths that can zero a deposit without a
    /// withdrawal, or it would read zero while somebody is still owed.
    function test_TheDepositorCountTracksRealDepositors() public {
        _open(alice, 40_000e18, 10_000e18);
        assertEq(vault.stabilityDepositorCount(), 0, "nobody yet");

        vm.prank(alice);
        vault.provideToStabilityPool(1000e18);
        assertEq(vault.stabilityDepositorCount(), 1, "one depositor");

        vm.prank(alice);
        vault.provideToStabilityPool(500e18);
        assertEq(vault.stabilityDepositorCount(), 1, "topping up is not a second depositor");

        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vault.realizeInterest();
        uint256 half = vault.getCompoundedStabilityDeposit(alice) / 2;
        vm.prank(alice);
        vault.withdrawFromStabilityPool(half);
        assertEq(vault.stabilityDepositorCount(), 1, "a partial exit is still a depositor");

        vault.realizeInterest();
        uint256 rest = vault.getCompoundedStabilityDeposit(alice);
        vm.prank(alice);
        vault.withdrawFromStabilityPool(rest);
        assertEq(vault.stabilityDepositorCount(), 0, "and a full one is not");
    }

    /// @dev Pins MIN_PAYABLE_POOL, which unlike RESERVE_CUT_BPS and
    ///      RESERVE_CAP_BPS has no behavioural coverage elsewhere — those two
    ///      are exercised by the expected-payout assertions above, which would
    ///      fail if either changed. This one is only ever compared against, so
    ///      its value needs an assertion of its own, plus the boundary either
    ///      side of it.
    function test_ThePayablePoolThresholdIsPinnedAtItsBoundary() public {
        assertEq(vault.MIN_PAYABLE_POOL(), 1e14, "a hundred trillion wei");

        _open(alice, 40_000e18, 10_000e18);

        // One wei under the threshold: the pool cannot be paid, so interest
        // must go to the buffer instead of being credited to nobody.
        //
        // The threshold is hoisted into a local FIRST. A getter evaluated as
        // an argument is a contract call, and a contract call between the
        // prank and its target consumes the prank — the deposit would come
        // from the test contract, which holds no THLR.
        uint256 threshold = vault.MIN_PAYABLE_POOL();
        vm.prank(alice);
        vault.provideToStabilityPool(threshold - 1);
        _warp(365 days);
        vault.realizeInterest();
        assertGt(vault.surplusBuffer(), 0, "under the threshold, revenue waits in the buffer");

        uint256 buffered = vault.surplusBuffer();

        // Top up to exactly the threshold: now it is payable.
        vm.prank(alice);
        vault.provideToStabilityPool(1);
        assertEq(vault.totalStabilityDeposits(), threshold, "exactly at it");

        _warp(365 days);
        vault.realizeInterest();
        assertEq(vault.surplusBuffer(), buffered, "at the threshold, revenue reaches depositors");
    }

    function test_TheCapTracksOutstandingDebt() public {
        _open(alice, 2000e18, 1000e18);
        assertApproxEqRel(vault.lossReserveCap(), 50e18, 0.01e18, "5% of 1,000 of debt");

        uint256 col = _collateralWorth(2000e18);
        vm.deal(alice, col);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(1000e18, address(0), address(0));

        assertApproxEqRel(vault.lossReserveCap(), 100e18, 0.01e18, "and 5% of 2,000");
    }
}
