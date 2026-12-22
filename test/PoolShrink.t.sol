// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";

/**
 * Does a sharp shrink in the Stability Pool's deposit base corrupt the claim
 * arithmetic WHILE DEPOSITORS REMAIN?
 *
 * No `absorbPoolResidue()` anywhere here, and no reserve interaction that
 * matters: a whale and a minnow deposit, a fee is distributed, the whale
 * leaves, another fee is distributed over the tiny remaining base. If the
 * minnow's compounded claim then exceeds what the pool is recorded as
 * holding, their withdrawal underflows and their funds are frozen -- a live
 * bug for real depositors, not a wind-down artifact.
 */
contract PoolShrinkTest is ThalerVaultTestBase {
    /// @dev ISOLATES THE ABSORB TRANSITION, so the discrepancy can be measured
    ///      rather than reasoned about. Build a pool, drain it to a provably
    ///      claimless residue, absorb, then seed and distribute again. If a
    ///      depositor's compounded claim exceeds the recorded balance, print
    ///      by how much.
    function test_TraceTheAbsorbTransition() public {
        _open(alice, 400_000e18, 100_000e18);

        // Two distributions over a large base: enough to build carried error
        // terms and move P substantially.
        vm.prank(alice);
        vault.provideToStabilityPool(100_000e18);
        _warp(365 days);
        vault.realizeInterest();
        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vault.realizeInterest();

        uint256 all = vault.getCompoundedStabilityDeposit(alice);
        vm.prank(alice);
        vault.withdrawFromStabilityPool(all);
        assertEq(vault.stabilityDepositorCount(), 0, "claimless");

        uint256 residue = vault.totalStabilityDeposits();
        emit log_named_uint("residue absorbed", residue);
        vault.absorbPoolResidue();

        // Seed and distribute the buffer over the tiny new base.
        uint256 seed = 1e15;
        vm.prank(alice);
        vault.provideToStabilityPool(seed);
        uint256 buffer = vault.surplusBuffer();
        emit log_named_uint("buffer swept", buffer);
        vault.sweepSurplusToPool();

        uint256 claim = vault.getCompoundedStabilityDeposit(alice);
        uint256 pool = vault.totalStabilityDeposits();
        emit log_named_uint("claim", claim);
        emit log_named_uint("pool", pool);
        if (claim > pool) emit log_named_uint("OVER-CREDIT", claim - pool);
        else emit log_named_uint("under by", pool - claim);

        assertLe(claim, pool, "a claim may never exceed the balance it is paid from");
    }

    /// @dev A full-pool wipe zeroes every claim at once, and no depositor has
    ///      to come back and say so. If the count were left standing, residue
    ///      could never be settled again — safe, but permanently stuck.
    ///      Collateral gains must survive it: a wiped THLR deposit does not
    ///      mean no PLS is owed.
    function test_AFullWipeClearsTheCountButNotCollateralGains() public {
        _open(bob, 400_000e18, 100_000e18);
        _open(alice, 1500e18, 1000e18);

        vm.prank(bob);
        vault.provideToStabilityPool(500e18);
        assertEq(vault.stabilityDepositorCount(), 1, "precondition: one depositor");

        // Crash hard and liquidate Alice against the pool. Her debt dwarfs the
        // deposit, so the offset consumes it entirely and the epoch advances.
        oracle.setPrice((PLS_PRICE * 60) / 100);
        // As a user, not the test contract: the caller tip is paid in PLS and
        // this contract has no way to receive it.
        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));

        assertEq(vault.stabilityDepositorCount(), 0, "a wipe must clear the count");
        assertEq(vault.getCompoundedStabilityDeposit(bob), 0, "and the deposit is gone");

        // The PLS he bought with it is still his.
        uint256 gain = vault.getDepositorCollateralGain(bob);
        assertGt(gain, 0, "the collateral gain must survive the wipe");
        uint256 before = bob.balance;
        vm.prank(bob);
        vault.claimCollateralGain();
        assertGt(bob.balance, before, "and must still be claimable");

        // Settlement is not blocked: the count does not underflow on the way.
        assertEq(vault.stabilityDepositorCount(), 0, "and the count stays sane");
    }

    /// @dev THE EPOCH-MEMBERSHIP INVARIANT, and the one that matters most:
    ///      a non-zero THLR claim must always imply a non-zero count, because
    ///      `absorbPoolResidue()` treats zero as proof that nothing is owed.
    ///
    ///      A wipe zeroes the count while leaving every individual record
    ///      standing. If counting reads those stale records, a genuine new
    ///      depositor is never counted, the count reads zero with real money
    ///      in the pool, and absorption takes it. That is the confiscation the
    ///      design claims to be impossible, so it is tested directly.
    function test_ANewDepositorAfterAWipeIsStillCounted() public {
        _open(bob, 400_000e18, 100_000e18);
        _open(alice, 1500e18, 1000e18);

        vm.prank(bob);
        vault.provideToStabilityPool(500e18);

        // Wipe the pool entirely: Bob's record survives, his claim does not.
        oracle.setPrice((PLS_PRICE * 60) / 100);
        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));
        assertEq(vault.stabilityDepositorCount(), 0, "the wipe clears the count");
        assertEq(vault.getCompoundedStabilityDeposit(bob), 0, "and his claim");

        // Bob deposits again. He is a real, current depositor with a real
        // claim, and the count must say so even though his stale record never
        // went to zero.
        oracle.setPrice(PLS_PRICE);
        vm.prank(bob);
        vault.provideToStabilityPool(100e18);

        assertEq(vault.stabilityDepositorCount(), 1, "a post-wipe depositor must be counted");
        assertGt(vault.getCompoundedStabilityDeposit(bob), 0, "and holds a real claim");

        // Therefore absorption must refuse. Before epoch-scoped membership
        // this call succeeded and took his deposit.
        vm.expectRevert(ThalerVault.DepositorsRemain.selector);
        vault.absorbPoolResidue();

        assertGe(vault.getCompoundedStabilityDeposit(bob), 100e18, "his deposit is untouched");
    }

    /// And the other direction: an address carrying a record from a wiped
    /// epoch must not be able to decrement a count it was never part of.
    function test_AWipedDepositorCannotDecrementTheNewEpochsCount() public {
        _open(bob, 400_000e18, 100_000e18);
        _open(alice, 1500e18, 1000e18);
        _open(dave, 40_000e18, 10_000e18);

        vm.prank(bob);
        vault.provideToStabilityPool(500e18);

        oracle.setPrice((PLS_PRICE * 60) / 100);
        vm.prank(carol);
        vault.liquidateFromStabilityPool(alice, address(0), address(0));
        oracle.setPrice(PLS_PRICE);

        // Dave joins the new epoch and is the only real depositor.
        vm.prank(dave);
        vault.provideToStabilityPool(1000e18);
        assertEq(vault.stabilityDepositorCount(), 1, "one real depositor");

        // Bob, carrying a stale record, exits the old epoch.
        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vm.prank(bob);
        vault.withdrawFromStabilityPool(type(uint256).max);

        assertEq(vault.stabilityDepositorCount(), 1, "Dave must still be counted");

        vm.expectRevert(ThalerVault.DepositorsRemain.selector);
        vault.absorbPoolResidue();
    }

    function test_AMinnowSurvivesTheWhaleLeaving() public {
        _open(alice, 400_000e18, 100_000e18);
        _open(bob, 40_000e18, 10_000e18);

        // A whale and a minnow: a billion to one.
        vm.prank(alice);
        vault.provideToStabilityPool(100_000e18);
        vm.prank(bob);
        vault.provideToStabilityPool(1e14);

        // First distribution, over the large base.
        _warp(365 days);
        vault.realizeInterest();

        // The whale leaves. The base collapses to the minnow's dust.
        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vault.realizeInterest();
        uint256 whale = vault.getCompoundedStabilityDeposit(alice);
        vm.prank(alice);
        vault.withdrawFromStabilityPool(whale);

        emit log_named_uint("pool after the whale leaves", vault.totalStabilityDeposits());

        // Second distribution, over what is left.
        _warp(365 days);
        vault.realizeInterest();

        uint256 claim = vault.getCompoundedStabilityDeposit(bob);
        uint256 pool = vault.totalStabilityDeposits();
        emit log_named_uint("minnow claim", claim);
        emit log_named_uint("pool holds", pool);

        assertLe(claim, pool, "a claim may never exceed the balance it is paid from");

        // And the claim must actually be payable.
        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        vault.realizeInterest();
        uint256 take = vault.getCompoundedStabilityDeposit(bob);
        vm.prank(bob);
        vault.withdrawFromStabilityPool(take);
        assertEq(vault.getCompoundedStabilityDeposit(bob), 0, "the minnow must be able to get out");
    }
}
