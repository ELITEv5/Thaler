// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerVaultTestBase } from "./ThalerVault.t.sol";
import { ThalerVault } from "../src/ThalerVault.sol";

/**
 * Minting checks that the oracle can still see the market. Taking collateral
 * out from under live debt is risk-increasing in the same way and must answer
 * to the same rule — otherwise an outage blocks new debt while still allowing
 * collateral to be withdrawn against a frozen price.
 *
 * The rule is freshness ONLY, not `isUXSafe()`: a healthy borrower must not be
 * refused their own surplus collateral because other vaults are stressed.
 */
contract FreshnessPolicyTest is ThalerVaultTestBase {
    function setUp() public override {
        super.setUp();
        _open(alice, 1000e18, 400e18); // 250% — comfortably safe
        _warp(WITHDRAW_COOLDOWN_PLUS);
    }

    uint256 internal constant WITHDRAW_COOLDOWN_PLUS = 301;

    function test_AStaleOracleBlocksWithdrawingCollateralAgainstLiveDebt() public {
        // Hoisted: `_collateralWorth` makes a staticcall, which would eat the
        // prank and send the withdrawal from the test contract instead.
        uint256 amount = _collateralWorth(10e18);
        oracle.setMedianAge(2 hours); // MAX_MEDIAN_AGE is 1 hour

        vm.expectRevert(ThalerVault.PriceTooStale.selector);
        vm.prank(alice);
        vault.withdrawPLS(amount, address(0), address(0));
    }

    function test_AStaleOracleStillLetsABorrowerRepayAndDeposit() public {
        uint256 topUp = _collateralWorth(50e18);
        oracle.setMedianAge(2 hours);

        // Depositing more collateral reduces risk and must never be blocked.
        vm.prank(alice);
        vault.depositPLS{ value: topUp }(address(0), address(0));

        // Nor must repaying, which is the only way out of a position.
        vm.prank(alice);
        vault.repay(100e18, address(0), address(0));
    }

    function test_AStaleOracleDoesNotBlockWithdrawingFromADebtFreeVault() public {
        address clean = makeAddr("clean");
        uint256 col = _collateralWorth(100e18);
        uint256 out = _collateralWorth(10e18);
        vm.deal(clean, 1e30);
        vm.prank(clean);
        vault.depositPLS{ value: col }(address(0), address(0));
        _warp(WITHDRAW_COOLDOWN_PLUS);

        oracle.setMedianAge(2 hours);
        vm.prank(clean);
        vault.withdrawPLS(out, address(0), address(0));
    }

    function test_AFreshOracleLetsTheSameWithdrawalThrough() public {
        uint256 amount = _collateralWorth(10e18);
        oracle.setMedianAge(5 minutes);
        vm.prank(alice);
        vault.withdrawPLS(amount, address(0), address(0));
    }
}
