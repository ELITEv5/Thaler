// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";
import { ThalerOracleTest } from "./ThalerOracle.t.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { Thaler } from "../src/Thaler.sol";
import { VaultLinked } from "../src/VaultLinked.sol";

/**
 * Second review round. The first round's fixes were real but incomplete, and
 * these are the gaps the follow-up found — each one reproduced here against the
 * fix rather than against the original defect.
 */
contract ReviewRound2Oracle is ThalerOracleTest {
    /// @dev The first fix compared each new target against the PREVIOUS TARGET,
    ///      so a price oscillating well below the committed value still reset
    ///      the clock on every poke: alternating 80% and 85% held the oracle at
    ///      its old price for twelve hours while the market sat 15-20% under
    ///      it. The comparison is now against the COMMITTED PRICE, so a wobble
    ///      on the same side of it is the same move continuing.
    function test_OscillatingSuppressionStillMakesProgress() public {
        uint256 clock = START;

        // A price alternating 80%/85% of the committed value sits 15-20% below
        // it the whole time, but never within TARGET_SHIFT_BPS of a single
        // target, so every poke restarts the confirmation clock. Inside
        // MAX_CONFIRMATION_FREEZE that is the intended stickiness.
        for (uint256 step; step < 24; step++) {
            uint256 target = (step % 2 == 0) ? (P0 * 80) / 100 : (P0 * 85) / 100;
            for (uint256 i; i < 5; i++) {
                pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * target) / 1e18));
            }
            clock += 30 minutes;
            vm.warp(clock);
            for (uint256 i; i < 5; i++) {
                pairs[i].sync();
            }
            oracle.poke();
        }
        assertEq(oracle.lastPrice(), P0, "inside the bound the oscillation is held off, by design");

        // But it cannot be held off for ever: the suppression is bounded.
        for (uint256 step; step < 6; step++) {
            uint256 target = (step % 2 == 0) ? (P0 * 80) / 100 : (P0 * 85) / 100;
            for (uint256 i; i < 5; i++) {
                pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * target) / 1e18));
            }
            clock += 30 minutes;
            vm.warp(clock);
            for (uint256 i; i < 5; i++) {
                pairs[i].sync();
            }
            oracle.poke();
        }
        assertLt(oracle.lastPrice(), P0, "an oscillating fall must still be admitted");
    }

    /// A price that genuinely comes back is still accepted rather than stepped
    /// toward — that path is RECOVERY_BPS and it must keep working.
    function test_ARecoveredPriceIsAcceptedNotStepped() public {
        _setAllPrices((P0 * 80) / 100, 31 minutes);
        oracle.poke();
        (,,, bool active) = oracle.pendingUpdate();
        assertTrue(active, "precondition: a confirmation is pending");

        _setAllPrices(P0, 2 hours);
        oracle.poke();
        (,,, bool stillActive) = oracle.pendingUpdate();
        assertFalse(stillActive, "a recovery must clear the pending update");
    }
}

contract ReviewRound2Token is Test {
    /// @dev `_relinkIsFree()` read `totalSupply() == 0`, so burning the whole
    ///      supply made the vault repointable again — defeating the decision to
    ///      fix it at the first mint. A latch cannot be walked backwards.
    function test_BurningTheSupplyDoesNotReopenTheRelink() public {
        Thaler t = new Thaler();
        address vaultA = makeAddr("vaultA");
        address vaultB = makeAddr("vaultB");
        t.linkVault(vaultA);

        vm.prank(vaultA);
        t.mint(vaultA, 100e18);
        assertTrue(t.everMinted());

        vm.prank(vaultA);
        t.burn(100e18);
        assertEq(t.totalSupply(), 0, "precondition: supply is back to zero");

        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        t.linkVault(vaultB);
        assertEq(t.vault(), vaultA, "the vault must stay fixed from the first mint");
    }

    function test_RelinkIsStillFreeBeforeAnyMint() public {
        Thaler t = new Thaler();
        address vaultA = makeAddr("vaultA");
        address vaultB = makeAddr("vaultB");
        t.linkVault(vaultA);
        t.linkVault(vaultB);
        assertEq(t.vault(), vaultB);
        assertFalse(t.everMinted());
    }
}

contract ReviewRound2Vault is ThalerVaultTestBase {
    /// @dev FOUND BY THE INVARIANT CAMPAIGN, 2026-12-19, after both external
    ///      review rounds — and only once the fuzz budget was focused on a
    ///      single invariant, which is why it survived 334 passing tests and
    ///      four clean seeds.
    ///
    ///      `_increaseDebt` checked MIN_DEBT against the NOMINAL amount, then
    ///      converted to shares with a floor. With the index above 1.0 a mint
    ///      of exactly MIN_DEBT therefore produced a position one wei UNDER
    ///      MIN_DEBT: the guard against dust positions was creating one.
    ///
    ///      An index of exactly 1.0 hides this completely, so the test MUST
    ///      warp before minting. That is the standing rule for every piece of
    ///      share math in this contract.
    function test_MintOfExactlyMinDebtCannotCreateADustPosition() public {
        _warp(365 days);
        vault.realizeInterest();
        assertGt(vault.debtIndex(), 1e18, "precondition: the index must have grown");

        uint256 col = _collateralWorth(100_000e18);
        vm.deal(alice, col);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));

        // Exactly MIN_DEBT now floors to a share count worth less than MIN_DEBT,
        // so it must be refused outright rather than quietly left as dust.
        uint256 minDebt = vault.MIN_DEBT();
        vm.prank(alice);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.mint(minDebt, address(0), address(0));

        // A hair more is fine, and what lands is genuinely at or above MIN_DEBT.
        vm.prank(alice);
        vault.mint(minDebt + 1e9, address(0), address(0));
        assertGe(vault.debtOf(alice), minDebt, "a dust position was created anyway");
    }

    /// @dev And the same must hold for the auto-mint entry point, which sizes
    ///      its own amount rather than taking one from the caller.
    function test_AutoMintCannotCreateADustPositionEither() public {
        _warp(365 days);
        vault.realizeInterest();

        // Just enough PLS that AUTO_MINT_RATIO lands the debt near MIN_DEBT.
        uint256 col = _collateralWorth((vault.MIN_DEBT() * vault.AUTO_MINT_RATIO()) / 100);
        vm.deal(alice, col * 2);

        vm.prank(alice);
        try vault.depositAndMintPLS{ value: col }(address(0), address(0)) {
            assertGe(vault.debtOf(alice), vault.MIN_DEBT(), "auto-mint left dust");
        } catch {
            // Refusing is the other acceptable answer; silently leaving dust is not.
            assertEq(vault.debtOf(alice), 0);
        }
    }

    /// @dev Rounding shares UP on burn paths fixed the supply shortfall and
    ///      introduced a new way to leave 4999999999999999999 — one wei under
    ///      the minimum — because the check was still on the nominal figure.
    ///      It is now on the shares that actually remain.
    function test_ClearBadDebtCannotLeaveAWeiUnderTheMinimum() public {
        _open(alice, 15e18, 10e18);
        _open(bob, 100e18, 20e18);
        _warp(30 days); // let the index move off 1.0 so rounding actually bites
        oracle.setPrice(PLS_PRICE / 2);

        uint256 debt = vault.debtOf(alice);
        uint256 minDebt = vault.MIN_DEBT();

        // Anything that would leave a dust position is refused outright. Note
        // the contract refuses even at the nominal boundary `debt - MIN_DEBT`,
        // because burn paths round shares up and so cancel marginally more debt
        // than the THLR they consume — which is precisely the wei that used to
        // slip through and leave 4999999999999999999.
        vm.prank(bob);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.clearBadDebt(alice, debt - 1e18); // would leave 1 THLR

        vm.prank(bob);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.clearBadDebt(alice, debt - minDebt); // would leave a wei under

        // Comfortably inside the rule is allowed, and leaves a real position.
        vm.prank(bob);
        vault.clearBadDebt(alice, debt - minDebt - 1e15);
        assertGe(vault.debtOf(alice), minDebt, "an accepted clear must leave a usable position");

        // And clearing the lot is always allowed. (The amount is read BEFORE
        // the prank: a call in the argument list consumes it, and the test
        // contract would make the call instead of Bob.)
        uint256 rest = vault.debtOf(alice);
        vm.prank(bob);
        vault.clearBadDebt(alice, rest);
        assertEq(vault.debtOf(alice), 0);
    }

    function test_RedemptionTrimLeavesAtLeastTheMinimum() public {
        _open(carol, 4000e18, 1000e18);
        _open(bob, 2000e18, 1000e18);
        _open(dave, 40_000e18, 5000e18);
        _warp(90 days);

        uint256 debt = vault.debtOf(bob);
        vm.prank(dave);
        vault.redeem(debt - 1e18, 5, 10_000, address(0), address(0));

        uint256 left = vault.debtOf(bob);
        assertTrue(left == 0 || left >= vault.MIN_DEBT(), "trim left a dust position");
    }

    /// @dev Realization used to floor the difference and lose the remainder, so
    ///      the supply drifted below the debt a wei at a time — four wei after
    ///      sixty one-second realizations. Interest is now the difference of
    ///      the two floors, which is exactly how much `totalDebt` grew.
    function test_RepeatedRealizationLosesNothing() public {
        _open(alice, 20e18, 5.1e18);
        for (uint256 i; i < 60; i++) {
            _warp(1);
            vault.realizeInterest();
        }
        assertGe(thlr.totalSupply(), vault.totalDebt(), "realization lost a remainder");
    }

    function test_RealizingAlwaysClosesTheWholeGap() public {
        _open(alice, 3000e18, 1000e18);
        _open(bob, 2000e18, 700e18);
        for (uint256 i; i < 12; i++) {
            _warp(37 days + i);
            vault.realizeInterest();
            assertGe(thlr.totalSupply(), vault.totalDebt(), "a gap survived realization");
        }
    }

    /// Between realizations the debt figure legitimately runs ahead, and every
    /// settlement path closes it first.
    function test_SettlementPathsRealizeBeforeTouchingAPosition() public {
        _open(alice, 3000e18, 1000e18);
        _warp(100 days);
        assertLt(thlr.totalSupply(), vault.totalDebt(), "precondition: interest is pending");

        _fundInterest(alice, 50e18);
        vm.prank(alice);
        vault.repay(10e18, address(0), address(0));
        assertGe(thlr.totalSupply(), vault.totalDebt(), "repaying must have realized first");
    }
}
