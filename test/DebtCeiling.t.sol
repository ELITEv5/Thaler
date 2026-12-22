// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerVaultTestBase } from "./ThalerVault.t.sol";
import { ThalerVault } from "../src/ThalerVault.sol";

/**
 * The adjustable debt ceiling.
 *
 * ── WHY IT IS ADJUSTABLE AT ALL ───────────────────────────────────────────
 *
 * It was `immutable`, and a fork test against the real PulseX pools showed what
 * that cost: ~$888k of qualifying stable depth, so SAFE_CAPACITY_MULTIPLIER = 5
 * gives a $4.44M depth-derived cap. Whether 5 is right cannot be known before
 * launch, and with an immutable ceiling the only way to correct it is to
 * redeploy the token, the oracle and the vault and re-point every integration.
 * That is a dead end, and not one worth walking into over a single number.
 *
 * ── WHY IT IS STILL NEARLY POWERLESS ──────────────────────────────────────
 *
 * Four separate things bound it, and these tests are mostly about those bounds
 * rather than about the feature:
 *   1. MAX_DEBT_CEILING is immutable. Nothing reaches past it, ever.
 *   2. Only the deployer may touch it, and the deployer can mint nothing,
 *      burn nothing, pause nothing and move no position.
 *   3. The power expires on its own at `ceilingWindowEnds`.
 *   4. Raising waits CEILING_RAISE_DELAY in public; only LOWERING is immediate,
 *      because lowering cannot hurt anybody who already borrowed.
 */
contract DebtCeilingTest is ThalerVaultTestBase {
    function _debtCeiling() internal view override returns (uint256) {
        return 100_000e18;
    }

    function _maxDebtCeiling() internal view override returns (uint256) {
        return 1_000_000e18;
    }

    // ── The bounds ───────────────────────────────────────────────────────────

    /// @dev PINS THE WINDOW, because every other test here reads
    ///      `CEILING_WINDOW()` and so would pass at any value — a day, a
    ///      century. The length is a deliberate and permanent choice and
    ///      deserves an assertion of its own.
    ///
    ///      A year rather than a quarter: whatever `debtCeiling` holds when
    ///      this expires is frozen for ever, and the token's vault pointer is
    ///      permanent from the first mint, so outgrowing that number means a
    ///      new token. A short window does not make that safer, it only forces
    ///      the permanent decision onto three months of evidence.
    function test_TheCeilingWindowIsOneYear() public view {
        assertEq(vault.CEILING_WINDOW(), 365 days, "the window is one year");
    }

    /// And the long window costs nothing, because it can be ended at any
    /// moment. A long window can become a short one; a short one can never
    /// become long. That asymmetry is the whole argument for the year.
    function test_ALongWindowCanBeEndedImmediately() public {
        assertFalse(vault.ceilingFrozen(), "precondition: open");

        // This contract IS the deployer here, so no prank is needed. Note
        // for anyone adding one: `vm.expectRevert` does NOT consume a prank —
        // Foundry excludes calls to the cheatcode address. What consumes it is
        // an intervening CONTRACT call, including a getter evaluated as an
        // argument, so `f(vault.someGetter())` after a prank sends the getter
        // as the pranked caller and `f` as the test contract.
        vault.sealDebtCeiling();

        assertTrue(vault.ceilingFrozen(), "sealing ends it at once");

        uint256 higher = vault.debtCeiling() + 1e18;
        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.proposeDebtCeilingRaise(higher);
    }

    function test_TheHardMaximumCannotBeExceeded() public {
        // The getter MUST be hoisted into a local. Left inline in the argument
        // list it executes BEFORE `proposeDebtCeilingRaise` and consumes the
        // `expectRevert`, which then fails on the wrong call. Sixth time this
        // pattern has bitten in this codebase; it never looks wrong.
        uint256 overMax = vault.MAX_DEBT_CEILING() + 1;
        vm.expectRevert(ThalerVault.InvalidCeiling.selector);
        vault.proposeDebtCeilingRaise(overMax);
    }

    function test_ConstructorRefusesAMaximumBelowTheStart() public {
        vm.expectRevert(ThalerVault.InvalidCeiling.selector);
        new ThalerVault(address(wpls), address(thlr), address(oracle), 100e18, 99e18);
    }

    function test_OnlyTheDeployerMayTouchIt() public {
        vm.startPrank(alice);
        vm.expectRevert(ThalerVault.NotDeployer.selector);
        vault.lowerDebtCeiling(1e18);
        vm.expectRevert(ThalerVault.NotDeployer.selector);
        vault.proposeDebtCeilingRaise(200_000e18);
        vm.expectRevert(ThalerVault.NotDeployer.selector);
        vault.sealDebtCeiling();
        vm.stopPrank();
    }

    /// @dev The power must die on its own, with nobody having to remember.
    function test_ThePowerExpiresWithTheWindow() public {
        _warp(vault.CEILING_WINDOW() + 1);
        assertTrue(vault.ceilingFrozen(), "the window did not expire by itself");

        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.lowerDebtCeiling(1e18);
        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.proposeDebtCeilingRaise(200_000e18);
    }

    /// @dev And a proposal must not be able to outlive the window that
    ///      authorised it: queued on day 89, landing on day 96.
    function test_AProposalThatCouldNotRipenInTimeIsRefused() public {
        _warp(vault.CEILING_WINDOW() - vault.CEILING_RAISE_DELAY());
        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.proposeDebtCeilingRaise(200_000e18);
    }

    // ── Lowering: immediate, by design ───────────────────────────────────────

    function test_LoweringIsImmediate() public {
        vault.lowerDebtCeiling(40_000e18);
        assertEq(vault.debtCeiling(), 40_000e18);
    }

    function test_LoweringRefusesToRaise() public {
        vm.expectRevert(ThalerVault.InvalidCeiling.selector);
        vault.lowerDebtCeiling(200_000e18);
    }

    /// @dev THE reason lowering needs no timelock: it can only ever refuse NEW
    ///      debt. An existing borrower must be untouched — still safe, still
    ///      able to repay, withdraw and close.
    function test_LoweringCannotHarmAnExistingBorrower() public {
        _open(alice, 1500e18, 1000e18);
        uint256 crBefore = vault.collateralRatio(alice);

        vault.lowerDebtCeiling(5e18); // far below the debt already outstanding

        assertEq(vault.debtOf(alice), 1000e18, "existing debt was altered");
        assertEq(vault.collateralRatio(alice), crBefore, "the position became less safe");
        uint256 liqRatio = vault.LIQUIDATION_RATIO();
        assertGe(vault.collateralRatio(alice), liqRatio, "lowering made a vault liquidatable");

        // And every exit still works.
        _warp(vault.WITHDRAW_COOLDOWN() + 1);
        vm.startPrank(alice);
        thlr.approve(address(vault), type(uint256).max);
        vault.repay(400e18, address(0), address(0));
        vault.withdrawPLS(1e18, address(0), address(0));
        vm.stopPrank();
        // Approximate: interest accrued across the cooldown warp, which is the
        // point — the position kept behaving exactly as it would have anyway.
        assertApproxEqRel(vault.debtOf(alice), 600e18, 1e15);
    }

    /// But it does what it is for: no more new debt past the new line.
    function test_LoweringStopsNewDebt() public {
        _open(alice, 1500e18, 900e18);
        vault.lowerDebtCeiling(901e18);

        uint256 col = _collateralWorth(5000e18);
        vm.deal(bob, col);
        vm.prank(bob);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(bob);
        vm.expectRevert(ThalerVault.DebtCeilingReached.selector);
        vault.mint(100e18, address(0), address(0));
    }

    // ── Raising: waits, in public ────────────────────────────────────────────

    function test_RaisingWaitsThenApplies() public {
        vault.proposeDebtCeilingRaise(200_000e18);
        assertEq(vault.pendingCeiling(), 200_000e18);
        assertEq(vault.debtCeiling(), 100_000e18, "a proposal must not apply itself");

        vm.expectRevert(ThalerVault.InvalidCeiling.selector);
        vault.executeDebtCeilingRaise();

        _warp(vault.CEILING_RAISE_DELAY());
        vault.executeDebtCeilingRaise();
        assertEq(vault.debtCeiling(), 200_000e18);
        assertEq(vault.pendingCeilingReadyAt(), 0, "the proposal was not cleared");
    }

    /// @dev Permissionless on purpose: the delay is the protection, and the
    ///      deployer already committed to the number in public.
    function test_AnyoneMayExecuteARipeRaise() public {
        vault.proposeDebtCeilingRaise(200_000e18);
        _warp(vault.CEILING_RAISE_DELAY());
        vm.prank(alice);
        vault.executeDebtCeilingRaise();
        assertEq(vault.debtCeiling(), 200_000e18);
    }

    function test_ARaiseLeftTooLongExpires() public {
        vault.proposeDebtCeilingRaise(200_000e18);
        _warp(vault.CEILING_RAISE_DELAY() + vault.CEILING_EXECUTION_WINDOW() + 1);
        vm.expectRevert(ThalerVault.InvalidCeiling.selector);
        vault.executeDebtCeilingRaise();
        assertEq(vault.debtCeiling(), 100_000e18);
    }

    /// @dev A lowering in between must not let a stale ripe proposal jump back
    ///      over it without a fresh delay.
    function test_ALoweringCancelsAQueuedRaise() public {
        vault.proposeDebtCeilingRaise(200_000e18);
        vault.lowerDebtCeiling(40_000e18);
        assertEq(vault.pendingCeiling(), 0, "the queued raise survived a lowering");

        _warp(vault.CEILING_RAISE_DELAY());
        vm.expectRevert(ThalerVault.InvalidCeiling.selector);
        vault.executeDebtCeilingRaise();
        assertEq(vault.debtCeiling(), 40_000e18);
    }

    // ── Giving the power up ──────────────────────────────────────────────────

    function test_SealingIsImmediateFinalAndCancelsAnythingQueued() public {
        vault.proposeDebtCeilingRaise(200_000e18);
        vault.sealDebtCeiling();

        assertTrue(vault.ceilingSealed());
        assertTrue(vault.ceilingFrozen());
        assertEq(vault.pendingCeiling(), 0, "sealing left a queued raise behind");

        _warp(vault.CEILING_RAISE_DELAY());
        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.executeDebtCeilingRaise();
        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.lowerDebtCeiling(1e18);
        vm.expectRevert(ThalerVault.CeilingFrozen.selector);
        vault.sealDebtCeiling();
    }

    // ── The enforced limit is still the LESSER of the two ────────────────────

    function test_TheDepthDerivedCapStillBindsBelowTheHardCeiling() public {
        oracle.setSafeDebt(1_000e18);
        assertEq(vault.effectiveDebtCeiling(), 1_000e18, "the depth cap must win when it is lower");

        vault.proposeDebtCeilingRaise(1_000_000e18);
        _warp(vault.CEILING_RAISE_DELAY());
        vault.executeDebtCeilingRaise();

        assertEq(
            vault.effectiveDebtCeiling(), 1_000e18, "raising the hard ceiling overrode real depth"
        );
    }
}
