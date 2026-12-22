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

    /// Spent before depositors' money is. The reserve was set aside for this
    /// loss; reaching past it into the buffer would charge depositors for a
    /// loss the protocol had already provisioned.
    function test_TheReserveIsSpentOnBadDebtBeforeTheSurplus() public {
        _open(bob, 40_000e18, 2000e18);
        _open(alice, 1500e18, 1000e18);

        _warp(365 days);
        vault.realizeInterest();
        uint256 reserved = vault.lossReserve();
        uint256 buffered = vault.surplusBuffer();
        assertGt(reserved, 0);
        assertGt(buffered, 0);

        // Strip Alice's collateral entirely while debt remains: a PARTIAL
        // liquidation at a price that leaves the collateral worth far less
        // than the debt. A full one cancels all the debt by definition.
        oracle.setPrice(PLS_PRICE / 100);
        uint256 debt = vault.debtOf(alice);
        _fundInterest(bob, debt);
        vm.prank(bob);
        vault.liquidate(alice, debt / 2, address(0), address(0));

        // `_applyLiquidation` records the bad debt and reconciles in the same
        // call, so the reserve has already been spent by the time we look.
        assertEq(vault.lossReserve(), 0, "the reserve must have been consumed first");
        assertLt(vault.surplusBuffer(), buffered, "and the buffer only afterwards");
    }

    /// Reconciliation BURNS. Netting the two counters and burning nothing would
    /// leave the unbacked supply in circulation and the repair purely notional.
    function test_ReconcilingBurnsSupplyRatherThanNettingCounters() public {
        _open(bob, 40_000e18, 2000e18);
        _open(alice, 1500e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();

        uint256 reserved = vault.lossReserve();
        uint256 supplyBefore = thlr.totalSupply();

        oracle.setPrice(PLS_PRICE / 100);
        uint256 debt = vault.debtOf(alice);
        _fundInterest(bob, debt);
        uint256 minted = thlr.totalSupply() - supplyBefore; // what _fundInterest added

        vm.prank(bob);
        vault.liquidate(alice, debt / 2, address(0), address(0));

        // The liquidation burns the repaid THLR as well, so the reserve's
        // contribution is asserted as a lower bound on the total reduction.
        assertLe(
            thlr.totalSupply(),
            supplyBefore + minted - reserved,
            "at least the reserve must have left the supply"
        );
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
