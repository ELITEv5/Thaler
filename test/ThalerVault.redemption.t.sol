// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

contract ThalerVaultRedemptionTest is ThalerVaultTestBase {
    function setUp() public override {
        super.setUp();
        // Three borrowers at different ratios. Dave holds THLR to redeem with.
        _open(carol, 3000e18, 1000e18); // 300% — safest
        _open(bob, 2000e18, 1000e18); // 200%
        _open(alice, 1500e18, 1000e18); // 150% — riskiest, redeemed first
        _open(dave, 40_000e18, 5000e18); // the redeemer's own THLR
    }

    function _maxFee() internal pure returns (uint256) {
        return 10_000;
    }

    // ── ordering ─────────────────────────────────────────────────────────────

    function test_ListIsOrderedByRiskAndAliceIsTheTarget() public view {
        assertEq(sorted.getLast(), alice, "the riskiest vault must be the redemption target");
        assertEq(sorted.getFirst(), dave, "the safest vault must be last to be touched");
    }

    function test_RedemptionHitsTheRiskiestVaultFirst() public {
        uint256 bobDebtBefore = vault.debtOf(bob);

        vm.prank(dave);
        vault.redeem(500e18, 10, _maxFee(), address(0), address(0));

        assertApproxEqRel(vault.debtOf(alice), 500e18, 1e15, "Alice should have been redeemed against");
        assertEq(vault.debtOf(bob), bobDebtBefore, "Bob should be untouched");
    }

    function test_RedemptionWalksOnWhenTheFirstVaultIsExhausted() public {
        vm.prank(dave);
        vault.redeem(1500e18, 10, _maxFee(), address(0), address(0));

        assertEq(vault.debtOf(alice), 0, "Alice fully redeemed");
        assertApproxEqRel(vault.debtOf(bob), 500e18, 1e15, "and the walk continued to Bob");
    }

    // ── what the redeemer receives ───────────────────────────────────────────

    function test_RedeemerGetsCollateralWorthTheTHLRLessTheFee() public {
        uint256 amount = 500e18;
        uint256 feeBps = vault.redemptionFeeBps();
        uint256 expectedGross = (amount * 1e18) / oracle.price();
        uint256 expectedNet = expectedGross - (expectedGross * feeBps) / 10_000;

        uint256 before = dave.balance;
        vm.prank(dave);
        vault.redeem(amount, 10, _maxFee(), address(0), address(0));

        assertApproxEqRel(dave.balance - before, expectedNet, 1e15);
    }

    function test_RedemptionBurnsExactlyWhatWasRedeemed() public {
        uint256 supplyBefore = thlr.totalSupply();
        uint256 daveBefore = thlr.balanceOf(dave);

        vm.prank(dave);
        vault.redeem(500e18, 10, _maxFee(), address(0), address(0));

        assertEq(daveBefore - thlr.balanceOf(dave), 500e18);
        assertEq(supplyBefore - thlr.totalSupply(), 500e18);
    }

    /// @dev The property that makes redeeming from the riskiest vault fair: the
    ///      borrower loses equal VALUE of debt and collateral, so any vault
    ///      above 100% ends with a HIGHER ratio than it started.
    function test_RedemptionLeavesTheBorrowerSafer() public {
        uint256 before = vault.collateralRatio(alice);
        vm.prank(dave);
        vault.redeem(400e18, 10, _maxFee(), address(0), address(0));
        assertGt(vault.collateralRatio(alice), before, "redemption must not make a vault riskier");
    }

    /// Alice at 150% with $1500 of collateral: redeeming 400 leaves her at 183%,
    /// still riskier than Bob's 200%, so she correctly stays the tail. Redeeming
    /// 700 takes her to 266% and Bob inherits the tail.
    function test_RedeemedVaultMovesAwayFromTheTail() public {
        vm.prank(dave);
        vault.redeem(400e18, 10, _maxFee(), address(0), address(0));
        assertEq(sorted.getLast(), alice, "183% is still the riskiest");

        _warp(vault.REDEMPTION_DECAY_WINDOW()); // let the fee relax
        vm.prank(dave);
        vault.redeem(300e18, 10, _maxFee(), address(0), address(0));

        assertTrue(sorted.contains(alice));
        assertEq(sorted.getLast(), bob, "now Bob is the riskiest");
        assertGt(vault.collateralRatio(alice), vault.collateralRatio(bob));
    }

    // ── closing out ──────────────────────────────────────────────────────────

    function test_FullyRedeemedVaultClosesAndLeavesSurplusClaimable() public {
        (uint256 colBefore,,,) = vault.vaults(alice);
        uint256 debt = vault.debtOf(alice);

        vm.prank(dave);
        vault.redeem(debt, 10, _maxFee(), address(0), address(0));

        assertEq(vault.debtOf(alice), 0);
        (uint256 colAfter,,,) = vault.vaults(alice);
        assertEq(colAfter, 0, "a closed vault holds nothing");
        assertFalse(sorted.contains(alice));

        uint256 surplus = vault.collateralSurplus(alice);
        assertGt(surplus, 0, "the borrower keeps the collateral above their debt");
        assertLt(surplus, colBefore);

        uint256 before = alice.balance;
        vm.prank(alice);
        vault.claimCollateralSurplus();
        assertEq(alice.balance, before + surplus);
        assertEq(vault.collateralSurplus(alice), 0);
    }

    function test_ClaimingNothingReverts() public {
        vm.prank(bob);
        vm.expectRevert(ThalerVault.NothingToWithdraw.selector);
        vault.claimCollateralSurplus();
    }

    /// A partial redemption must never leave a vault below the usable minimum.
    function test_RedemptionNeverLeavesDust() public {
        uint256 debt = vault.debtOf(alice);
        uint256 leaveDust = debt - 1e18; // would leave 1 THLR

        vm.prank(dave);
        vault.redeem(leaveDust, 10, _maxFee(), address(0), address(0));

        uint256 left = vault.debtOf(alice);
        assertTrue(left == 0 || left >= vault.MIN_DEBT(), "dust left behind");
    }

    // ── what redemption must not touch ───────────────────────────────────────

    /// @dev A vault below the liquidation ratio belongs to a liquidator. Letting
    ///      a redeemer take it at face value would front-run every liquidation
    ///      in the system and strip the auction bonus liquidators are paid with.
    function test_RedemptionSkipsLiquidatableVaults() public {
        oracle.setPrice((PLS_PRICE * 70) / 100); // Alice 150% -> 105%
        (bool canLiq,,) = lens.isLiquidatable(alice);
        assertTrue(canLiq, "precondition: Alice is liquidatable");

        uint256 aliceDebt = vault.debtOf(alice);
        vm.prank(dave);
        vault.redeem(300e18, 10, _maxFee(), address(0), address(0));

        assertEq(vault.debtOf(alice), aliceDebt, "a liquidatable vault must be left alone");
        assertLt(vault.debtOf(bob), 1000e18, "and the walk must continue past it");
    }

    // ── fees and the base rate ───────────────────────────────────────────────

    function test_FeeStartsAtTheFloor() public view {
        assertEq(vault.redemptionFeeBps(), vault.REDEMPTION_FEE_FLOOR_BPS());
    }

    function test_FeeRisesWithVolumeAndDecaysToZero() public {
        vm.prank(dave);
        vault.redeem(1000e18, 10, _maxFee(), address(0), address(0));

        uint256 bumped = vault.redemptionFeeBps();
        assertGt(bumped, vault.REDEMPTION_FEE_FLOOR_BPS(), "a burst must cost more");

        _warp(vault.REDEMPTION_DECAY_WINDOW() / 2);
        uint256 half = vault.redemptionFeeBps();
        assertLt(half, bumped);
        assertGt(half, vault.REDEMPTION_FEE_FLOOR_BPS());

        _warp(vault.REDEMPTION_DECAY_WINDOW());
        assertEq(vault.redemptionFeeBps(), vault.REDEMPTION_FEE_FLOOR_BPS(), "and relax back to the floor");
    }

    function test_FeeIsCapped() public {
        // Redeem repeatedly without letting the rate decay.
        for (uint256 i; i < 3; i++) {
            if (sorted.getSize() == 0) break;
            vm.prank(dave);
            try vault.redeem(1000e18, 10, _maxFee(), address(0), address(0)) { } catch { break; }
        }
        assertLe(vault.redemptionFeeBps(), vault.MAX_REDEMPTION_FEE_BPS());
    }

    /// The caller must be able to refuse a rate somebody else just bumped.
    function test_MaxFeeProtectsTheCaller() public {
        vm.prank(dave);
        vault.redeem(1000e18, 10, _maxFee(), address(0), address(0));

        uint256 floorOnly = vault.REDEMPTION_FEE_FLOOR_BPS();
        assertGt(vault.redemptionFeeBps(), floorOnly, "precondition: the rate was bumped");
        vm.prank(dave);
        vm.expectRevert(ThalerVault.ExcessiveRedemptionFee.selector);
        vault.redeem(100e18, 10, floorOnly, address(0), address(0));
    }

    function test_FeeGoesToStabilityDepositorsWhenThePoolIsNotEmpty() public {
        vm.prank(carol);
        vault.provideToStabilityPool(500e18);
        uint256 gainBefore = vault.getDepositorCollateralGain(carol);

        vm.prank(dave);
        vault.redeem(500e18, 10, _maxFee(), address(0), address(0));

        assertGt(vault.getDepositorCollateralGain(carol), gainBefore, "the fee belongs to depositors");
    }

    function test_FeeWaitsAsProtocolCollateralWhenThePoolIsEmpty() public {
        vm.prank(dave);
        vault.redeem(500e18, 10, _maxFee(), address(0), address(0));
        uint256 held = vault.protocolCollateral();
        assertGt(held, 0);

        vm.prank(carol);
        vault.provideToStabilityPool(500e18);
        vault.sweepProtocolCollateral();

        assertEq(vault.protocolCollateral(), 0);
        assertGt(vault.getDepositorCollateralGain(carol), 0, "and reaches depositors once there are any");
    }

    // ── availability ─────────────────────────────────────────────────────────

    /// @dev Redemption is the peg's floor, so it must work hardest exactly when
    ///      the system is under stress. It is deliberately NOT gated on
    ///      `isUXSafe()`, which stops new borrowing.
    function test_RedemptionWorksWhileBorrowingIsShutOff() public {
        // Past the freshness gate that stops new debt, well short of the death
        // threshold that stops everything.
        oracle.setMedianAge(vault.MAX_MEDIAN_AGE() + 1);
        assertFalse(vault.isUXSafe(), "precondition: borrowing is shut off");

        vm.prank(dave);
        vault.redeem(300e18, 10, _maxFee(), address(0), address(0));
        assertLt(vault.debtOf(alice), 1000e18, "redemption must still work");
    }

    /// And with system health genuinely under the floor. A uniform price fall
    /// drags every ratio down together, so the only vault still above the
    /// liquidation line here is the most conservatively collateralised one —
    /// which is exactly who should be redeemed against when everyone is hurting.
    function test_RedemptionWorksWhileSystemHealthIsUnderTheFloor() public {
        _open(carol, 200_000e18, 1000e18); // 20,000%: survives anything
        oracle.setPrice(PLS_PRICE / 50);
        assertLt(vault.systemHealth(), vault.MIN_SYSTEM_HEALTH(), "precondition: unhealthy");
        assertFalse(vault.isUXSafe());

        uint256 carolBefore = vault.debtOf(carol);
        vm.prank(dave);
        vault.redeem(100e18, 10, _maxFee(), address(0), address(0));
        assertLt(vault.debtOf(carol), carolBefore, "the one solvent vault absorbed the redemption");
    }

    function test_RedemptionStopsWhenTheOracleIsDead() public {
        oracle.setMedianAge(vault.ORACLE_DEAD_THRESHOLD() + 1);
        vm.prank(dave);
        vm.expectRevert(ThalerVault.OracleDead.selector);
        vault.redeem(100e18, 10, _maxFee(), address(0), address(0));
    }

    function test_MaxIterationsBoundsTheWalk() public {
        // One iteration can only reach Alice, so the rest goes unfilled.
        vm.prank(dave);
        vault.redeem(5000e18, 1, _maxFee(), address(0), address(0));
        assertEq(vault.debtOf(alice), 0);
        assertEq(vault.debtOf(bob), 1000e18, "the walk must stop where it was told to");
    }

    function test_RedeemingNothingReverts() public {
        oracle.setPrice((PLS_PRICE * 70) / 100); // every vault liquidatable or skipped
        oracle.setPrice(PLS_PRICE / 10);
        vm.prank(dave);
        vm.expectRevert(ThalerVault.NothingRedeemed.selector);
        vault.redeem(100e18, 10, _maxFee(), address(0), address(0));
    }
}

contract ThalerVaultRedemptionWalkTest is ThalerVaultTestBase {
    /// @dev More than one vault can be PARTIALLY redeemed in a single walk:
    ///      whenever cancelling the full amount would leave a vault under
    ///      MIN_DEBT, the cancellation is trimmed to leave exactly the minimum
    ///      and the walk carries on with THLR still in hand. That is why
    ///      `redeem` computes its own re-insert hints instead of taking one
    ///      pair from the caller — a single pair would be right for at most the
    ///      first of them.
    function test_WalkCanPartiallyRedeemSeveralVaults() public {
        // Three vaults each holding only a little over the minimum, so any
        // meaningful redemption against one must be trimmed.
        uint256 min = vault.MIN_DEBT();
        _open(carol, 100e18, min + 1e18);
        _open(bob, 90e18, min + 1e18);
        _open(alice, 80e18, min + 1e18);
        _open(dave, 50_000e18, 5000e18);

        uint256 before = sorted.getSize();
        assertEq(before, 4);

        vm.prank(dave);
        vault.redeem(3e18, 10, 10_000, address(0), address(0));

        // Each vault the walk touched is still a usable position, and the
        // ordering is intact.
        address cur = sorted.getFirst();
        uint256 seen;
        uint256 last = type(uint256).max;
        while (cur != address(0)) {
            uint256 debt = vault.debtOf(cur);
            if (debt > 0) assertGe(debt, min, "the walk left a dust position");
            uint256 nicr = vault.nominalCollateralRatio(cur);
            assertLe(nicr, last, "the walk corrupted the ordering");
            last = nicr;
            cur = sorted.getNext(cur);
            seen++;
            assertLe(seen, sorted.getSize(), "cycle");
        }
        assertEq(seen, sorted.getSize());
    }

    /// A walk long enough to touch every vault must not leave the ordering or
    /// the collateral accounting inconsistent.
    function test_LongWalkKeepsEverythingConsistent() public {
        _open(carol, 3000e18, 1000e18);
        _open(bob, 2500e18, 1000e18);
        _open(alice, 2000e18, 1000e18);
        _open(dave, 80_000e18, 10_000e18);

        vm.prank(dave);
        vault.redeem(2500e18, 10, 10_000, address(0), address(0));

        (uint256 b, uint256 sp, uint256 sur, uint256 prot, uint256 held) = lens.collateralBuckets();
        assertEq(held, b + sp + sur + prot, "collateral must stay fully accounted for");

        address cur = sorted.getFirst();
        uint256 last = type(uint256).max;
        while (cur != address(0)) {
            assertLe(vault.nominalCollateralRatio(cur), last);
            last = vault.nominalCollateralRatio(cur);
            cur = sorted.getNext(cur);
        }
    }
}
