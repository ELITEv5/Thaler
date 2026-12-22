// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

contract ThalerVaultLiquidationTest is ThalerVaultTestBase {
    function setUp() public override {
        super.setUp();
        // Bob is the liquidator: a deliberately over-collateralised position so
        // he still holds THLR and stays healthy through the crash below.
        _open(bob, 20_000e18, 1000e18);
        // Alice is the target, opened at the minimum ratio.
        _open(alice, 1500e18, 1000e18);
    }

    /// Drop the price until Alice is below the liquidation ratio.
    function _crash() internal {
        oracle.setPrice((PLS_PRICE * 70) / 100); // 150% -> 105%
    }

    // ── eligibility ──────────────────────────────────────────────────────────

    function test_SafeVaultCannotBeLiquidated() public {
        vm.prank(bob);
        vm.expectRevert(ThalerVault.VaultIsSafe.selector);
        vault.liquidate(alice, 1000e18, address(0), address(0));
    }

    function test_CannotSelfLiquidate() public {
        _crash();
        vm.prank(alice);
        vm.expectRevert(ThalerVault.SelfLiquidation.selector);
        vault.liquidate(alice, 1000e18, address(0), address(0));
    }

    function test_PartialBelowTheFloorIsRejected() public {
        _crash();
        vm.prank(bob);
        vm.expectRevert(ThalerVault.LiquidationTooSmall.selector);
        vault.liquidate(alice, 100e18, address(0), address(0)); // 10% of 1000
    }

    function test_PartialLeavingDustIsRejected() public {
        _crash();
        uint256 debt = vault.debtOf(alice);
        vm.prank(bob);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.liquidate(alice, debt - 1e18, address(0), address(0));
    }

    // ── the reward curve ─────────────────────────────────────────────────────

    function test_FullLiquidationPaysPrincipalPlusOpeningBonus() public {
        _crash();
        uint256 debt = vault.debtOf(alice);
        uint256 price = oracle.price();
        uint256 expectedBase = (debt * 1e18) / price;

        uint256 before = bob.balance;
        vm.prank(bob);
        vault.liquidate(alice, debt, address(0), address(0));
        uint256 paid = bob.balance - before;

        assertApproxEqRel(paid, (expectedBase * 10_200) / 10_000, 1e15, "2% at the start of the auction");
        assertEq(vault.debtOf(alice), 0);
        assertFalse(sorted.contains(alice));
    }

    function test_BonusMaturesOverTheAuction() public {
        _crash();
        vault.markUndercollateralized(alice);
        _warp(vault.AUCTION_TIME());
        _fundInterest(bob, 10e18); // three hours of interest Bob never borrowed

        uint256 debt = vault.debtOf(alice);
        uint256 expectedBase = (debt * 1e18) / oracle.price();

        uint256 before = bob.balance;
        vm.prank(bob);
        vault.liquidate(alice, debt, address(0), address(0));
        uint256 paid = bob.balance - before;

        assertApproxEqRel(paid, (expectedBase * 10_500) / 10_000, 1e15, "5% once the auction has run");
    }

    /// @dev REGRESSION. Clearing `undercollateralizedSince` only inside
    ///      `_finalizeLiquidation` leaves a vault that recovered on its own with a
    ///      running clock. Three hours later the next liquidator — on a dip that
    ///      lasted one block — collected a fully matured 5% bonus on a position
    ///      that had been healthy the whole time.
    function test_AuctionClockResetsWhenAVaultRecovers() public {
        _crash();
        vault.markUndercollateralized(alice);
        (,,, uint64 since) = vault.vaults(alice);
        assertGt(since, 0, "the clock should be running");

        // Alice rescues her own position with more collateral.
        uint256 rescue = _collateralWorth(2000e18);
        vm.prank(alice);
        vault.depositPLS{ value: rescue }(address(0), address(0));

        (,,, uint64 after_) = vault.vaults(alice);
        assertEq(after_, 0, "a recovered vault must not keep a running auction clock");
    }

    function test_AuctionClockResetsOnRepayment() public {
        _crash();
        vault.markUndercollateralized(alice);
        _fundInterest(alice, 900e18);

        vm.prank(alice);
        vault.repay(900e18, address(0), address(0));

        (,,, uint64 since) = vault.vaults(alice);
        assertEq(since, 0);
    }

    function test_MarkingASafeVaultReverts() public {
        vm.expectRevert(ThalerVault.VaultIsSafe.selector);
        vault.markUndercollateralized(alice);
    }

    // ── Stability Pool path ──────────────────────────────────────────────────

    function test_StabilityPoolAbsorbsAndPaysDepositors() public {
        vm.prank(bob);
        vault.provideToStabilityPool(1000e18);
        _crash();

        uint256 debt = vault.debtOf(alice);
        uint256 carolBefore = carol.balance;

        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));

        assertEq(vault.debtOf(alice), 0, "the pool must have absorbed the whole debt");
        assertGt(carol.balance, carolBefore, "the caller must get a tip for the gas");
        assertGt(vault.getDepositorCollateralGain(bob), 0, "depositors must receive the collateral");
        assertLt(vault.getCompoundedStabilityDeposit(bob), 1000e18, "and their THLR must be consumed");
    }

    function test_StabilityPoolPathNeedsAPool() public {
        _crash();
        vm.prank(carol);
        vm.expectRevert(ThalerVault.StabilityPoolEmpty.selector);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));
    }

    /// A pool that can almost but not quite cover the vault must not leave a
    /// remainder too small to liquidate later.
    function test_PartialPoolCoverageLeavesAUsableRemainder() public {
        vm.prank(bob);
        vault.provideToStabilityPool(998e18); // just short of Alice's 1000
        _crash();

        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));

        uint256 left = vault.debtOf(alice);
        assertGt(left, 0);
        assertGe(left, vault.MIN_DEBT(), "the leftover must still be worth liquidating");
    }

    function test_DepositorCanClaimCollateralGain() public {
        vm.prank(bob);
        vault.provideToStabilityPool(1000e18);
        _crash();
        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));

        uint256 gain = vault.getDepositorCollateralGain(bob);
        assertGt(gain, 0);
        uint256 before = bob.balance;
        vm.prank(bob);
        vault.claimCollateralGain();
        assertEq(bob.balance, before + gain);
        assertEq(vault.getDepositorCollateralGain(bob), 0);
    }

    /// @dev REGRESSION: a depositor wiped out by liquidations still owns the
    ///      collateral those liquidations paid them. Harvesting first and then
    ///      reverting on the zero balance rolls the payout back with it.
    function test_WipedDepositorStillGetsTheirCollateral() public {
        vm.prank(bob);
        vault.provideToStabilityPool(1000e18);
        _crash();
        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));

        // Bob's deposit was entirely consumed covering Alice.
        assertEq(vault.getCompoundedStabilityDeposit(bob), 0, "precondition: wiped out");
        uint256 gain = vault.getDepositorCollateralGain(bob);
        assertGt(gain, 0, "precondition: there is collateral to collect");

        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        uint256 before = bob.balance;
        vm.prank(bob);
        vault.withdrawFromStabilityPool(type(uint256).max);
        assertEq(bob.balance, before + gain, "a wiped depositor must still be paid");
    }

    // ── bad debt ─────────────────────────────────────────────────────────────

    function test_ClearBadDebtRequiresBeingUnderwater() public {
        _crash(); // 105%: liquidatable, but not yet underwater
        vm.prank(bob);
        vm.expectRevert(ThalerVault.NotUnderwater.selector);
        vault.clearBadDebt(alice, 100e18);
    }

    function test_ClearBadDebtPaysProRataWithNoBonus() public {
        oracle.setPrice((PLS_PRICE * 60) / 100); // 150% -> 90%: underwater
        (uint256 colBefore,,,) = vault.vaults(alice);
        uint256 debt = vault.debtOf(alice);

        uint256 before = bob.balance;
        vm.prank(bob);
        vault.clearBadDebt(alice, debt / 2);
        uint256 received = bob.balance - before;

        assertApproxEqRel(received, colBefore / 2, 1e15, "exactly pro-rata, never a bonus");
        assertApproxEqRel(vault.debtOf(alice), debt / 2, 1e15);
    }

    /// An underwater vault has less collateral than debt by definition, so a
    /// full pro-rata clear takes all of it and there is never a surplus. The
    /// surplus path exists for redemption, where the vault is healthy.
    function test_FullClearTakesAllCollateralAndClosesThePosition() public {
        oracle.setPrice((PLS_PRICE * 60) / 100);
        uint256 debt = vault.debtOf(alice);
        _fundInterest(bob, debt);

        vm.prank(bob);
        vault.clearBadDebt(alice, debt);

        assertEq(vault.debtOf(alice), 0);
        (uint256 col,,,) = vault.vaults(alice);
        assertEq(col, 0, "the position must be emptied");
        assertFalse(sorted.contains(alice));
    }

    /// Bad debt appears when a liquidation exhausts the collateral while debt
    /// remains — which needs a PARTIAL liquidation: a full one cancels all the
    /// debt by definition, however little collateral comes back for it.
    function test_PartialLiquidationThatExhaustsCollateralRecordsBadDebt() public {
        oracle.setPrice(PLS_PRICE / 100); // collateral worth ~$15 against $1000
        uint256 debt = vault.debtOf(alice);
        _fundInterest(bob, debt);

        vm.prank(bob);
        vault.liquidate(alice, debt / 2, address(0), address(0));

        uint256 bad = vault.badDebtAccumulated();
        assertGt(bad, 0, "stripping all collateral must record bad debt");
        assertEq(vault.debtOf(alice), 0, "and must not leave an unreachable position");
        assertFalse(sorted.contains(alice));

        _fundInterest(carol, bad);
        vm.prank(carol);
        vault.settleDebt(bad);
        assertEq(vault.badDebtAccumulated(), 0);
    }
}

contract ThalerVaultAccountingTest is ThalerVaultTestBase {
    /// @dev REGRESSION. `claimCollateralSurplus` zeroed the claimant's balance
    ///      but never reduced `totalCollateralSurplus`, so the bucket went on
    ///      claiming collateral that had already been paid out. Nothing
    ///      reverted; the vault simply believed it was holding more than it
    ///      was. The invariant that would have caught it was passing because
    ///      the campaign never created a surplus to claim.
    function test_ClaimingSurplusReducesTheBucketTotal() public {
        _open(carol, 4000e18, 1000e18);
        _open(alice, 1500e18, 1000e18);
        _open(dave, 40_000e18, 5000e18);

        uint256 debt = vault.debtOf(alice);
        vm.prank(dave);
        vault.redeem(debt, 10, 10_000, address(0), address(0));

        uint256 surplus = vault.collateralSurplus(alice);
        assertGt(surplus, 0, "precondition: a surplus exists");
        assertEq(vault.totalCollateralSurplus(), surplus);

        vm.prank(alice);
        vault.claimCollateralSurplus();

        assertEq(vault.totalCollateralSurplus(), 0, "the bucket must fall with the balance");

        (uint256 b, uint256 sp, uint256 sur, uint256 prot, uint256 held) = lens.collateralBuckets();
        assertEq(held, b + sp + sur + prot, "every wei of WPLS must be claimed exactly once");
    }

    /// The same reconciliation after a liquidation, a pool payout and a
    /// redemption have all touched the buckets.
    function test_BucketsReconcileAfterEveryKindOfMovement() public {
        _open(bob, 50_000e18, 5000e18);
        _open(alice, 1500e18, 1000e18);
        _open(carol, 4000e18, 1000e18);

        vm.prank(bob);
        vault.provideToStabilityPool(2000e18);

        vm.prank(bob);
        vault.redeem(500e18, 10, 10_000, address(0), address(0)); // fee into the pool

        // The redemption above left Alice safer (200%), so the fall has to be
        // deeper than usual to put her under the liquidation line.
        oracle.setPrice(PLS_PRICE / 2);
        vm.prank(bob);
        vault.liquidateFromStabilityPool(alice, address(0), address(0)); // collateral to depositors

        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vm.prank(bob);
        vault.withdrawFromStabilityPool(type(uint256).max); // and out again

        (uint256 b, uint256 sp, uint256 sur, uint256 prot, uint256 held) = lens.collateralBuckets();
        assertEq(held, b + sp + sur + prot);
    }
}
