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
