// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/// The auction clock must measure THIS underwater episode, not some earlier one.
///
/// The internal clears cover every recovery a borrower causes. They do not cover
/// a recovery caused by the PRICE, because nobody has a reason to touch a vault
/// that healed on its own — and `markUndercollateralized` is permissionless, so
/// a stale clock can be planted deliberately and left to mature at no cost.
contract AuctionClockTest is ThalerVaultTestBase {
    function setUp() public override {
        super.setUp();
        _open(bob, 20_000e18, 1000e18);
        _open(alice, 1500e18, 1000e18);
    }

    function _crash() internal {
        oracle.setPrice((PLS_PRICE * 70) / 100); // 150% -> 105%
    }

    function _clockOf(address u) internal view returns (uint64 since) {
        (,,, since) = vault.vaults(u);
    }

    /// @dev The defect, and the fix. A liquidator marks Alice during a wick,
    ///      the price recovers, hours pass with Alice healthy, and then one dip
    ///      arrives. Without the clear, that dip pays a matured 5%.
    function test_APlantedClockDoesNotMatureThroughAHealthyPeriod() public {
        _crash();
        vault.markUndercollateralized(alice); // anyone may do this
        assertGt(_clockOf(alice), 0, "clock running");

        // The market recovers on its own. Nobody touches the vault.
        oracle.setPrice(PLS_PRICE);
        assertGt(vault.collateralRatio(alice), vault.LIQUIDATION_RATIO(), "healthy again");

        // Anyone may stop the clock, and the borrower has the whole healthy
        // period in which to do it.
        vault.clearAuctionClock(alice);
        assertEq(_clockOf(alice), 0, "a healthy vault must not carry a clock");

        // Hours pass healthy, then one dip.
        _warp(vault.AUCTION_TIME() + 1 hours);
        _crash();
        _fundInterest(bob, 50e18);

        uint256 debt = vault.debtOf(alice);
        uint256 expectedBase = (debt * 1e18) / oracle.price();
        uint256 before = bob.balance;
        vm.prank(bob);
        vault.liquidate(alice, debt, address(0), address(0));
        uint256 paid = bob.balance - before;

        assertApproxEqRel(
            paid,
            (expectedBase * 10_200) / 10_000,
            1e15,
            "a fresh dip pays the OPENING bonus, not a matured one"
        );
    }

    /// @dev The 3% the borrower keeps. Measured directly as the gap between a
    ///      cleared clock and an uncleared one, same crash, same instant.
    function test_TheClearIsWorthTheFullBonusSpreadToTheBorrower() public {
        _crash();
        vault.markUndercollateralized(alice);
        oracle.setPrice(PLS_PRICE);
        _warp(vault.AUCTION_TIME() + 1 hours);

        uint256 snap = vm.snapshotState();

        // Branch A: nobody clears.
        _crash();
        _fundInterest(bob, 50e18);
        uint256 debtA = vault.debtOf(alice);
        uint256 baseA = (debtA * 1e18) / oracle.price();
        uint256 beforeA = bob.balance;
        vm.prank(bob);
        vault.liquidate(alice, debtA, address(0), address(0));
        uint256 bpsA = (((bob.balance - beforeA) * 10_000) / baseA) - 10_000;

        vm.revertToState(snap);

        // Branch B: the clock is cleared while the vault is healthy.
        vault.clearAuctionClock(alice);
        _crash();
        _fundInterest(bob, 50e18);
        uint256 debtB = vault.debtOf(alice);
        uint256 baseB = (debtB * 1e18) / oracle.price();
        uint256 beforeB = bob.balance;
        vm.prank(bob);
        vault.liquidate(alice, debtB, address(0), address(0));
        uint256 bpsB = (((bob.balance - beforeB) * 10_000) / baseB) - 10_000;

        emit log_named_uint("bonus bps with a stale clock", bpsA);
        emit log_named_uint("bonus bps with a cleared clock", bpsB);

        assertApproxEqAbs(bpsA, vault.MAX_BONUS_BPS(), 2, "stale clock pays the matured bonus");
        assertApproxEqAbs(bpsB, vault.MIN_BONUS_BPS(), 2, "cleared clock pays the opening bonus");
    }

    /// @dev The clear must not disarm a vault that is genuinely liquidatable.
    function test_ClearingAnUnderwaterVaultDoesNothing() public {
        _crash();
        vault.markUndercollateralized(alice);
        uint64 since = _clockOf(alice);
        assertGt(since, 0);

        _warp(1 hours);
        vault.clearAuctionClock(alice); // still underwater

        assertEq(_clockOf(alice), since, "an underwater vault keeps its clock");
    }

    /// @dev Permissionless maintenance has to be a safe no-op, including on a
    ///      vault that has no clock, no debt, or does not exist at all.
    function test_ClearingIsASafeNoOp() public {
        vault.clearAuctionClock(alice); // healthy, no clock
        assertEq(_clockOf(alice), 0);

        vault.clearAuctionClock(address(0xdead)); // never had a vault
        vault.clearAuctionClock(alice); // idempotent
        assertEq(_clockOf(alice), 0);
    }

    /// @dev A liquidator may of course re-mark once the vault is genuinely
    ///      under again. That dip's clock starts then, which is the point.
    function test_ReMarkingAfterAClearStartsAFreshClock() public {
        _crash();
        vault.markUndercollateralized(alice);
        oracle.setPrice(PLS_PRICE);
        vault.clearAuctionClock(alice);

        _warp(5 hours);
        _crash();
        vault.markUndercollateralized(alice);

        assertEq(_clockOf(alice), uint64(block.timestamp), "the new clock starts now");
    }
}
