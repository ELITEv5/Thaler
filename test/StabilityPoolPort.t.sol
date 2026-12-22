// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console2 } from "forge-std/Test.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/**
 * THE STABILITY POOL IS A PORT, AND THESE TEST THE SEAM.
 *
 * The product-sum algorithm here is Liquity's, not ours: P, S, the scale
 * counter, the epoch counter and the three error accumulators all come from
 * `StabilityPool.sol` in liquity/dev. Being battle-tested is a property of the
 * REFERENCE, not of a copy of it, so the only question worth asking is where
 * this port and the reference part company.
 *
 * Two places, both in the loss path:
 *
 *   1. P BELOW THE SCALE FLOOR. The reference increments the scale once when
 *      multiplying P by the product factor would take it under SCALE_FACTOR,
 *      and then checks AGAIN, incrementing a second time if it is still under
 *      (liquity/dev 288f500d69 and 82e2a886cb, March 2025 — "Better precision
 *      for 2 P scale changes" and "Make sure P cannot go below 1e9"). It also
 *      closes with `assert(newP > 0)`. This port has the single increment and
 *      no assert, which is a faithful copy of the 2021 code and so carries the
 *      bug the reference has since fixed. Three near-total offsets drive P to
 *      zero and the pool never serves anybody again.
 *
 *   2. WHICH WAY THE ROUNDING LEANS. The reference SUBTRACTS the carried error
 *      and adds one to the quotient, with the comment: "We want 'slightly too
 *      much' LUSD loss, which ensures the error in any given
 *      compoundedLUSDDeposit favors the Stability Pool." This port ADDS the
 *      carried error and takes the floor, so each step charges slightly too
 *      LITTLE and the residue falls on the pool's side of the ledger instead.
 */
contract StabilityPoolPortTest is ThalerVaultTestBase {
    function _debtCeiling() internal pure override returns (uint256) {
        return 1e40;
    }

    function setUp() public override {
        super.setUp();
        oracle.setSafeDebt(1e40);
    }

    /// Mint `amount` THLR to `who` from a position big enough to survive a
    /// crash, and put all of it in the Stability Pool.
    function _fundAndDeposit(address who, uint256 amount) internal {
        uint256 col = _collateralWorth(amount * 100);
        vm.deal(who, col);
        vm.startPrank(who);
        thlr.approve(address(vault), type(uint256).max);
        vault.depositPLS{ value: col }(address(0), address(0));
        vault.mint(amount, address(0), address(0));
        vault.provideToStabilityPool(amount);
        vm.stopPrank();
    }

    /// Open a vault carrying exactly `debt`, at close to the minimum ratio.
    function _openTarget(address who, uint256 debt) internal {
        uint256 col = _collateralWorth((debt * 151) / 100);
        vm.deal(who, col);
        vm.startPrank(who);
        vault.depositPLS{ value: col }(address(0), address(0));
        vault.mint(debt, address(0), address(0));
        vm.stopPrank();
    }

    /// One liquidation that consumes all but a 1e-18 fraction of the pool.
    /// @dev Nothing exotic: the pool simply happens to be a shade larger than
    ///      the debt it absorbs, which is the ordinary case for a pool sized
    ///      against the vault it was funded to cover.
    function _nearTotalOffset(address depositor, address target, uint256 debt) internal {
        oracle.setPrice(PLS_PRICE);
        _fundAndDeposit(depositor, debt + debt / 1e18);
        _openTarget(target, debt);
        oracle.setPrice((PLS_PRICE * 60) / 100);
        vm.prank(makeAddr("keeper"));
        vault.liquidateFromStabilityPool(target, address(0), address(0));
    }

    // ── 1. P below the scale floor ───────────────────────────────────────────

    /// @dev Before the second increment existed, this sequence read
    ///      P: 1e18 -> 1e9 -> 2 -> 0, and zero is terminal. Each assertion
    ///      below is a state the reference cannot reach and this port now
    ///      cannot either.
    function test_PStaysAboveTheScaleFloorThroughRepeatedNearTotalOffsets() public {
        uint256 debt = 1_000_000e18;

        bool sawADoubleIncrement;
        for (uint256 i; i < 8; i++) {
            uint128 scaleBefore = vault.currentScale();
            _nearTotalOffset(
                makeAddr(string(abi.encodePacked("depositor", i))),
                makeAddr(string(abi.encodePacked("borrower", i))),
                debt
            );
            assertGe(vault.P(), vault.SCALE_FACTOR(), "P must never fall under the scale floor");
            uint128 taken = vault.currentScale() - scaleBefore;
            assertGe(taken, 1, "a near-total offset always crosses a scale boundary");
            assertLe(taken, 2, "and never needs more than two, since PRECISION == SCALE_FACTOR^2");
            if (taken == 2) sawADoubleIncrement = true;
        }

        // Not incidental: without the second increment these are exactly the
        // offsets on which P went under the floor and then to zero.
        assertTrue(sawADoubleIncrement, "the second increment has to actually fire here");

        // The epoch counter never moved and was never going to: it fires only
        // on an EXACT pool-emptying, and `debtToOffset` is floored, so that
        // equality is a knife-edge the loss path rounds straight past. P
        // surviving cannot depend on it.
        assertEq(vault.currentEpoch(), 0, "nothing reset P on the way down");
    }

    /// A depositor who arrives after the pool has been through all of that is
    /// owed their money back, which is only true while P is non-zero.
    function test_ADepositorAfterManyNearTotalOffsetsIsStillPaid() public {
        for (uint256 i; i < 8; i++) {
            _nearTotalOffset(
                makeAddr(string(abi.encodePacked("depositor", i))),
                makeAddr(string(abi.encodePacked("borrower", i))),
                1_000_000e18
            );
        }

        oracle.setPrice(PLS_PRICE);
        address latecomer = makeAddr("latecomer");
        _fundAndDeposit(latecomer, 1000e18);
        assertEq(vault.getCompoundedStabilityDeposit(latecomer), 1000e18, "worth what was put in");

        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        uint256 before = thlr.balanceOf(latecomer);
        vm.prank(latecomer);
        vault.withdrawFromStabilityPool(1000e18);
        assertEq(thlr.balanceOf(latecomer) - before, 1000e18, "and all of it comes back out");
    }

    // ── the epoch path, which nothing else in the suite touches ──────────────

    /// @dev Liquity DELETED the epoch mechanism in 2025 (liquity/dev
    ///      800e820fe8), by guaranteeing the pool always keeps at least one
    ///      token so a full emptying cannot happen. This port kept epochs, so
    ///      the branch is live here and has to actually work. Before this test
    ///      it was reached by none of the 426 tests in the suite: the one
    ///      branch that resets `P`, never once executed.
    function test_AnExactPoolEmptyingResetsPAndTheEpoch() public {
        // Debt deliberately LARGER than the pool, so `want` is capped at the
        // deposits and the ceil-then-floor round trip lands exactly on them.
        _fundAndDeposit(carol, 1000e18);
        _openTarget(alice, 2000e18);

        oracle.setPrice((PLS_PRICE * 60) / 100);
        vm.prank(makeAddr("keeper"));
        vault.liquidateFromStabilityPool(alice, address(0), address(0));

        assertEq(vault.totalStabilityDeposits(), 0, "precondition: the pool was emptied exactly");
        assertEq(vault.currentEpoch(), 1, "the epoch advances");
        assertEq(vault.currentScale(), 0, "and the scale resets with it");
        assertEq(vault.P(), 1e18, "P is restored, not left at zero");

        // The wiped depositor keeps the collateral their capital bought.
        assertEq(vault.getCompoundedStabilityDeposit(carol), 0, "the deposit is gone");
        assertGt(vault.getDepositorCollateralGain(carol), 0, "the collateral it bought is not");
        uint256 owed = vault.getDepositorCollateralGain(carol);
        uint256 before = carol.balance;
        vm.prank(carol);
        vault.claimCollateralGain();
        assertEq(carol.balance - before, owed, "and it pays out in full");
    }

    /// The reset is only worth anything if the pool still works afterwards.
    function test_ADepositorAfterAPoolEmptyingIsAccountedFromScratch() public {
        _fundAndDeposit(carol, 1000e18);
        _openTarget(alice, 2000e18);
        oracle.setPrice((PLS_PRICE * 60) / 100);
        vm.prank(makeAddr("keeper"));
        vault.liquidateFromStabilityPool(alice, address(0), address(0));
        assertEq(vault.currentEpoch(), 1, "precondition: the epoch turned over");

        oracle.setPrice(PLS_PRICE);
        _fundAndDeposit(dave, 1000e18);
        assertEq(vault.getCompoundedStabilityDeposit(dave), 1000e18, "a fresh deposit is worth itself");
        assertEq(vault.getDepositorCollateralGain(dave), 0, "and inherits none of the old epoch's gain");

        // Half of it absorbed by a liquidation in the NEW epoch.
        _openTarget(bob, 500e18);
        oracle.setPrice((PLS_PRICE * 60) / 100);
        vm.prank(makeAddr("keeper"));
        vault.liquidateFromStabilityPool(bob, address(0), address(0));

        assertEq(vault.getCompoundedStabilityDeposit(dave), 500e18, "and compounds normally after the reset");
        assertGt(vault.getDepositorCollateralGain(dave), 0, "earning collateral in the new epoch");

        // Carol, wiped in the old epoch, must not earn from the new one.
        assertEq(vault.getCompoundedStabilityDeposit(carol), 0, "the old depositor stays at zero");
    }

    // ── 2. which way the rounding leans ──────────────────────────────────────

    /// @dev The reference rounds the per-unit loss UP so that the residue of
    ///      every division lands on the depositors' side; this port rounds it
    ///      DOWN, so the residue lands on the pool's. Reported rather than
    ///      asserted: the direction is the finding, the magnitude is dust.
    function test_ProbeWhetherTheSumOfDepositsExceedsTheLedger() public {
        oracle.setPrice(PLS_PRICE);
        address[4] memory who = [alice, bob, carol, dave];
        uint256[4] memory size = [uint256(333_333e18), 777_777e18, 111_111e18, 999_999e18];
        for (uint256 i; i < 4; i++) _fundAndDeposit(who[i], size[i]);

        for (uint256 r; r < 5; r++) {
            oracle.setPrice(PLS_PRICE);
            address t = makeAddr(string(abi.encodePacked("target", r)));
            _openTarget(t, 333_333e18);
            oracle.setPrice((PLS_PRICE * 60) / 100);
            vm.prank(makeAddr("keeper"));
            vault.liquidateFromStabilityPool(t, address(0), address(0));
        }

        uint256 sum;
        for (uint256 i; i < 4; i++) sum += vault.getCompoundedStabilityDeposit(who[i]);
        uint256 ledger = vault.totalStabilityDeposits();
        console2.log("sum of compounded deposits", sum);
        console2.log("totalStabilityDeposits    ", ledger);
        if (sum > ledger) console2.log("EXCESS (pool owes more than it tracks)", sum - ledger);
        else console2.log("shortfall (favours the pool)", ledger - sum);
    }
}
