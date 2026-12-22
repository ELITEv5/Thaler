// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/**
 * What a loss beyond the reserve actually does.
 *
 * The README has to answer three questions about it — whose claims stay
 * enforceable, how repayment and redemption behave, and what backing a holder
 * can expect — and those answers should be measured, not reasoned about.
 */
contract LossPolicyTest is ThalerVaultTestBase {
    /// @dev Bad debt is supply whose matching debt was deleted, so it is
    ///      EXACTLY the gap between what exists and what is owed — and nothing
    ///      else belongs in that identity.
    ///
    ///      `surplusBuffer`, `lossReserve` and `totalStabilityDeposits` are
    ///      balances the vault holds, already counted inside `totalSupply`.
    ///      Moving THLR into the pool changes neither supply nor debt, so it
    ///      cannot widen the gap. An earlier version of this test added them
    ///      to the right-hand side and passed only because the fixture left
    ///      all three at zero: interest was never realised and nobody
    ///      deposited. They are deliberately non-zero here.
    function test_BadDebtIsTheGapBetweenSupplyAndDebt() public {
        _open(bob, 400_000e18, 20_000e18);
        _open(alice, 1500e18, 1000e18);

        // Make the vault-held balances non-zero before the loss: a year of
        // interest fills the reserve and the buffer, and a deposit fills the
        // pool.
        _warp(365 days);
        vault.realizeInterest();
        vm.prank(bob);
        vault.provideToStabilityPool(1000e18);
        vault.realizeInterest();

        assertGt(vault.lossReserve(), 0, "precondition: a non-zero reserve");
        assertGt(vault.totalStabilityDeposits(), 0, "precondition: a non-zero pool");

        uint256 gapBefore = thlr.totalSupply() - vault.totalDebt();

        oracle.setPrice(PLS_PRICE / 100);
        uint256 debt = vault.debtOf(alice);
        vm.prank(bob);
        vault.liquidate(alice, debt / 2, address(0), address(0));
        oracle.setPrice(PLS_PRICE);

        uint256 bad = vault.badDebtAccumulated();
        assertGt(bad, 0, "precondition: a loss exists");

        // The gap moved by exactly the loss, and the balances held by the
        // vault did not enter into it.
        assertApproxEqAbs(
            thlr.totalSupply() - vault.totalDebt() - gapBefore,
            bad,
            1e6,
            "the gap widens by the loss and by nothing else"
        );
    }

    /// Repayment is untouched: a healthy borrower's exit does not depend on
    /// anybody else's loss.
    function test_AHealthyBorrowerCanStillRepayAndClose() public {
        _createBadDebt();
        assertGt(vault.badDebtAccumulated(), 0, "precondition: unbacked supply exists");

        uint256 owed = vault.debtOf(bob);
        _fundInterest(bob, owed);
        _pastCooldown();
        vm.prank(bob);
        vault.closeVault();

        assertEq(vault.debtOf(bob), 0, "a loss elsewhere must not trap a solvent borrower");
    }

    /// @dev THE PROPERTY HOLDERS MUST BE TOLD ABOUT, and it has to be shown
    ///      by actually redeeming. An earlier version of this test compared
    ///      balances and never called `redeem()` at all, which demonstrated
    ///      nothing about ordering, payouts, fees or exhaustion.
    ///
    ///      Redemption keeps its ordinary pricing, fee and eligibility rules
    ///      throughout. What a loss changes is not how a redemption behaves
    ///      but how much there is left to redeem against: recording bad debt
    ///      deletes the debt and leaves the tokens, so there is no pro-rata
    ///      loss sharing and whoever is left once redemption capacity is
    ///      exhausted carries the shortfall.
    function test_RedeemingPaysOutAtTheProtocolPriceLessAFee() public {
        _open(bob, 400_000e18, 20_000e18);
        _open(alice, 3000e18, 1000e18);

        uint256 thlrBefore = thlr.balanceOf(bob);
        uint256 plsBefore = bob.balance;
        uint256 debtBefore = vault.totalDebt();
        uint256 supplyBefore = thlr.totalSupply();

        uint256 amount = 500e18;
        vm.prank(bob);
        vault.redeem(amount, 10, 10_000, address(0), address(0));

        assertEq(thlrBefore - thlr.balanceOf(bob), amount, "the redeemer hands over THLR");
        assertEq(supplyBefore - thlr.totalSupply(), amount, "which is burned, not moved");
        assertApproxEqAbs(
            debtBefore - vault.totalDebt(), amount, 1e12, "and cancels an equal amount of debt"
        );

        // Paid in collateral, at the protocol's price, minus the fee — so
        // strictly less than the face value in PLS.
        uint256 paid = bob.balance - plsBefore;
        uint256 face = (amount * 1e18) / oracle.price();
        assertGt(paid, 0, "the redeemer is paid in collateral");
        assertLt(paid, face, "less than face value, because a fee is charged");
        assertGt(paid, (face * 85) / 100, "but the fee is a fee, not a haircut");
    }

    /// Redeeming cannot reach debt that is not eligible for it. Total borrower
    /// debt is NOT the same quantity as currently redeemable debt, which is
    /// why the policy is stated in terms of available capacity rather than
    /// "everyone can redeem at par until the debt runs out".
    function test_RedemptionCapacityIsNotTheWholeDebt() public {
        _open(bob, 400_000e18, 20_000e18);
        _open(alice, 1500e18, 1000e18);

        // Push Alice under the liquidation ratio: her vault is skipped by the
        // redemption walk, so her debt is outstanding but not redeemable.
        oracle.setPrice((PLS_PRICE * 60) / 100);

        uint256 debtBefore = vault.totalDebt();
        vm.prank(bob);
        vault.redeem(100e18, 10, 10_000, address(0), address(0));

        assertLt(vault.totalDebt(), debtBefore, "redemption still works");
        assertGt(vault.debtOf(alice), 0, "but an ineligible vault is not touched by it");
    }

    /// @dev A partial liquidation at a price that leaves the collateral worth
    ///      far less than the debt: all of it is taken and debt remains.
    function _createBadDebt() internal returns (uint256) {
        _open(bob, 400_000e18, 20_000e18);
        _open(alice, 1500e18, 1000e18);

        oracle.setPrice(PLS_PRICE / 100);
        uint256 debt = vault.debtOf(alice);
        vm.prank(bob);
        vault.liquidate(alice, debt / 2, address(0), address(0));
        oracle.setPrice(PLS_PRICE);

        return vault.badDebtAccumulated();
    }
}
