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
    /// Bad debt is supply with the matching debt deleted, so it shows up as an
    /// exact gap between what exists and what is owed.
    function test_BadDebtIsTheGapBetweenSupplyAndDebt() public {
        uint256 bad = _createBadDebt();
        assertGt(bad, 0, "precondition: a loss exists");

        assertEq(
            thlr.totalSupply() - vault.totalDebt(),
            bad + vault.surplusBuffer() + vault.lossReserve() + vault.totalStabilityDeposits(),
            "supply above debt is the loss plus the balances the vault holds"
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

    /// THE PROPERTY HOLDERS MUST BE TOLD ABOUT. Redemption pays face value
    /// while there is debt to redeem against, and bad debt deleted the debt
    /// while leaving the tokens. So redemption is first-come-first-served, and
    /// whoever is still holding when the debt runs out has nothing to redeem
    /// against at any price.
    function test_RedemptionIsFirstComeFirstServed() public {
        uint256 bad = _createBadDebt();

        // More tokens exist than there is debt to redeem them against, and the
        // difference is exactly the loss.
        uint256 redeemable = vault.totalDebt();
        uint256 outstanding = thlr.totalSupply() - vault.surplusBuffer() - vault.lossReserve()
            - vault.totalStabilityDeposits();
        assertGt(outstanding, redeemable, "more tokens in hands than debt to redeem against");
        assertApproxEqAbs(
            outstanding - redeemable, bad, 1e12, "and the shortfall is the recorded loss"
        );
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
