// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console2 } from "forge-std/Test.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/**
 * Ten dollars to billions, exercised at both ends of the range rather than
 * asserted about. The same code path has to carry a position worth less than a
 * cup of coffee and one worth more than the chain's market cap, and the places
 * that break are precision at the bottom and overflow at the top.
 */
contract ThalerVaultScaleTest is ThalerVaultTestBase {
    /// A billion dollars of PLS at the modelled price.
    uint256 internal constant BILLION = 1_000_000_000e18;

    function _debtCeiling() internal pure override returns (uint256) {
        return 1e40;
    }

    function _allowBillions() internal {
        oracle.setSafeDebt(1e40); // the fixed DEBT_CEILING then binds
    }

    // ── the bottom of the range ──────────────────────────────────────────────

    /// The full borrower lifecycle on the smallest allowed position.
    function test_TenDollarPositionFullLifecycle() public {
        uint256 col = _collateralWorth(10e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(6e18, address(0), address(0));

        assertEq(vault.debtOf(alice), 6e18);
        assertTrue(sorted.contains(alice));

        // It can be liquidated like any other position.
        _open(bob, 1_000_000e18, 100_000e18);
        oracle.setPrice((PLS_PRICE * 60) / 100);
        (bool canLiq,,) = lens.isLiquidatable(alice);
        assertTrue(canLiq, "a ten-dollar position must still be liquidatable");

        uint256 before = bob.balance;
        vm.prank(bob);
        vault.liquidate(alice, 6e18, address(0), address(0));
        assertGt(bob.balance, before, "and must still pay a reward");
        assertEq(vault.debtOf(alice), 0);
    }

    /// A tiny Stability Pool deposit beside a huge one must still earn its
    /// exact share rather than rounding to nothing.
    function test_TinyDepositEarnsItsShareBesideAHugeOne() public {
        _allowBillions();
        _open(alice, 3 * BILLION, BILLION);
        _open(bob, 100e18, 10e18);

        vm.prank(alice);
        vault.provideToStabilityPool(1_000_000e18); // a million
        vm.prank(bob);
        vault.provideToStabilityPool(10e18); // ten dollars

        _warp(365 days);
        vault.realizeInterest();

        uint256 small = vault.getCompoundedStabilityDeposit(bob);
        uint256 large = vault.getCompoundedStabilityDeposit(alice);
        assertGt(small, 10e18, "the ten-dollar depositor must earn something");

        // Both must have grown by the same proportion.
        assertApproxEqRel(
            (small * 1e18) / 10e18, (large * 1e18) / 1_000_000e18, 1e12, "yield must be proportional at any size"
        );
    }

    /// Interest on a small debt over a short interval must not round away.
    function test_InterestOnASmallDebtOverADayIsNotZero() public {
        _open(alice, 20e18, 6e18);
        uint256 before = vault.debtOf(alice);
        _warp(1 days);
        assertGt(vault.debtOf(alice), before, "a day of interest on six dollars must register");
    }

    // ── the top of the range ─────────────────────────────────────────────────

    function test_BillionDollarPositionFullLifecycle() public {
        _allowBillions();

        uint256 col = _collateralWorth(3 * BILLION);
        vm.deal(alice, col + 1e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(BILLION, address(0), address(0));

        assertEq(vault.debtOf(alice), BILLION);
        assertEq(vault.collateralRatio(alice), 300);
        assertEq(vault.nominalCollateralRatio(alice), (col * vault.NICR_PRECISION()) / (BILLION));

        _pastCooldown();
        _fundInterest(alice, 1_000_000e18);
        vm.prank(alice);
        vault.closeVault();
        assertEq(vault.debtOf(alice), 0);
    }

    function test_BillionDollarPositionCanBeLiquidated() public {
        _allowBillions();
        uint256 col = _collateralWorth(15 * BILLION / 10); // 150%
        vm.deal(alice, col + 1e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(BILLION, address(0), address(0));

        // A whale liquidator with THLR of their own.
        uint256 bobCol = _collateralWorth(20 * BILLION);
        vm.deal(bob, bobCol + 1e18);
        vm.prank(bob);
        vault.depositPLS{ value: bobCol }(address(0), address(0));
        vm.prank(bob);
        vault.mint(2 * BILLION, address(0), address(0));

        oracle.setPrice((PLS_PRICE * 70) / 100);
        uint256 debt = vault.debtOf(alice);
        vm.prank(bob);
        vault.liquidate(alice, debt, address(0), address(0));
        assertEq(vault.debtOf(alice), 0);
    }

    function test_BillionDollarPositionCanBeRedeemedAgainst() public {
        _allowBillions();
        uint256 col = _collateralWorth(15 * BILLION / 10);
        vm.deal(alice, col + 1e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(BILLION, address(0), address(0));

        uint256 bobCol = _collateralWorth(20 * BILLION);
        vm.deal(bob, bobCol + 1e18);
        vm.prank(bob);
        vault.depositPLS{ value: bobCol }(address(0), address(0));
        vm.prank(bob);
        vault.mint(BILLION / 2, address(0), address(0));

        assertEq(sorted.getLast(), alice, "the riskiest whale is the redemption target");

        vm.prank(bob);
        vault.redeem(BILLION / 2, 5, 10_000, address(0), address(0));
        assertApproxEqRel(vault.debtOf(alice), BILLION / 2, 1e15);
    }

    /// The ratio maths must not overflow even with collateral far beyond the
    /// real PLS supply and a price far beyond any plausible one.
    function test_RatioMathSurvivesAbsurdInputs() public {
        _allowBillions();
        uint256 col = 1e32; // 100 trillion PLS, more than exists
        vm.deal(alice, col + 1e18);
        oracle.setPrice(1e18); // PLS at one dollar

        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(1e30, address(0), address(0)); // a quintillion THLR

        assertGt(vault.collateralRatio(alice), 0);
        assertGt(vault.nominalCollateralRatio(alice), 0);
        assertGt(vault.systemHealth(), 0);
        assertEq(vault.totalDebt(), 1e30);
    }

    /// Both ends coexisting in one system, ranked correctly against each other.
    function test_TenDollarAndBillionDollarVaultsRankByRiskNotSize() public {
        _allowBillions();

        // A ten-dollar vault at a conservative ratio.
        uint256 tiny = _collateralWorth(100e18);
        vm.prank(carol);
        vault.depositPLS{ value: tiny }(address(0), address(0));
        vm.prank(carol);
        vault.mint(10e18, address(0), address(0)); // 1000%

        // A billion-dollar vault at the minimum.
        uint256 huge = _collateralWorth(15 * BILLION / 10);
        vm.deal(alice, huge + 1e18);
        vm.prank(alice);
        vault.depositPLS{ value: huge }(address(0), address(0));
        vm.prank(alice);
        vault.mint(BILLION, address(0), address(0));

        assertEq(sorted.getFirst(), carol, "the safe ten-dollar vault leads");
        assertEq(sorted.getLast(), alice, "the risky billion-dollar vault is the target");
    }
}
