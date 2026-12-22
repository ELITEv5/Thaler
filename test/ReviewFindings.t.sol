// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { ThalerOracleTest } from "./ThalerOracle.t.sol";

/**
 * Regressions for an external review (Codex, 2026-12-19) that found five real
 * defects. Each test below is the review's own reproduction, inverted: it
 * asserted the broken behaviour and now asserts the fix. The reproductions are
 * kept close to the originals on purpose, so the fix is checked against the
 * exact scenario that exposed it rather than a tidier restatement of it.
 */
contract ReviewRegressionsVault is ThalerVaultTestBase {
    /// @dev FINDING 2. Interest is added to what borrowers owe the moment it
    ///      accrues. Crediting it to `surplusBuffer` WITHOUT minting whenever
    ///      the Stability Pool is empty — which is exactly when a protocol is
    ///      new — leaves the books short. One year on a 1,000 THLR loan
    ///      produces 1,005 of debt against
    ///      1,000 tokens in existence, and the last borrower could never clear
    ///      theirs at any price, because the token to do it did not exist.
    function test_InterestIsAlwaysBackedByRealSupply() public {
        _open(alice, 1500e18, 1000e18);
        assertEq(vault.totalStabilityDeposits(), 0, "precondition: nobody to pay");

        _warp(365 days);
        vault.realizeInterest();

        assertApproxEqRel(vault.totalDebt(), 1010e18, 1e15);
        assertGe(thlr.totalSupply(), vault.totalDebt(), "every debt must have a token that can settle it");
        assertEq(
            vault.surplusBuffer() + vault.lossReserve(),
            thlr.balanceOf(address(vault)),
            "the surplus and the reserve must both be real, held tokens"
        );
    }

    /// And the consequence: the borrower can actually get out. They still have
    /// to obtain the interest they never borrowed — that part is inherent — but
    /// the tokens now exist to be obtained.
    function test_TheLastBorrowerCanStillClearTheirDebt() public {
        _open(alice, 1500e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();

        uint256 owed = vault.debtOf(alice);
        uint256 short = owed - thlr.balanceOf(alice);
        assertGt(short, 0, "precondition: interest was never minted to the borrower");
        assertGe(thlr.totalSupply() - thlr.balanceOf(alice), short, "the shortfall must exist somewhere");

        _fundInterest(alice, short + 1e18);
        vm.prank(alice);
        vault.closeVault();
        assertEq(vault.debtOf(alice), 0);
    }

    /// Interest accrued while the pool was empty can be handed to depositors
    /// once there are any, rather than sitting there for ever.
    function test_SurplusCanBeSweptToDepositorsLater() public {
        _open(alice, 3000e18, 1000e18);
        _warp(365 days);
        vault.realizeInterest();
        uint256 surplus = vault.surplusBuffer();
        assertGt(surplus, 0);

        vm.prank(alice);
        vault.provideToStabilityPool(500e18);
        vault.sweepSurplusToPool();

        assertEq(vault.surplusBuffer(), 0);
        assertApproxEqRel(vault.getCompoundedStabilityDeposit(alice), 500e18 + surplus, 1e15);

        // And the reserve is NOT swept with it. This is the whole reason it is
        // a separate balance: `sweepSurplusToPool()` is a permissionless drain,
        // so a reserve sharing the buffer would be emptied by this very call.
        assertGt(vault.lossReserve(), 0, "the reserve must survive a sweep");
    }

    /// @dev FINDING 5. `clearBadDebt` had no floor on the remainder, so a caller
    ///      could grind a 10 THLR position down to 1 THLR. Nothing could then be
    ///      bothered to liquidate it, it sat in the ordering for ever, and the
    ///      redemption walk's own minimum-debt arithmetic underflowed when it
    ///      reached it.
    function test_ClearBadDebtCannotLeaveADustPosition() public {
        _open(alice, 15e18, 10e18);
        _open(bob, 100e18, 20e18);
        oracle.setPrice(PLS_PRICE / 2);

        vm.prank(bob);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.clearBadDebt(alice, 9e18);

        // Clearing it entirely is still allowed.
        vm.prank(bob);
        vault.clearBadDebt(alice, 10e18);
        assertEq(vault.debtOf(alice), 0);
    }

    /// @dev FINDING 3. A redemption can move a vault a long way toward the safe
    ///      end of the ordering, and the list's fallback search is bounded. With
    ///      a few hundred borrowers the re-insert demanded a hint — and `redeem`
    ///      had no parameter to accept one, so the peg's floor failed outright
    ///      precisely as the protocol grew. It takes a hint again now, and the
    ///      walk guarantees at most ONE partial redemption for it to describe.
    function test_LargeRedemptionSucceedsWithAHint() public {
        uint256 col = _collateralWorth(10e18);
        for (uint256 i; i < 260; i++) {
            address user = address(uint160(0x10000 + i));
            vm.deal(user, col);
            address tail = sorted.getLast();
            vm.startPrank(user);
            vault.depositPLS{ value: col }(address(0), address(0));
            vault.mint(5e18, tail, address(0));
            vm.stopPrank();
        }

        uint256 aliceCol = _collateralWorth(150e18);
        address tailBefore = sorted.getLast();
        vm.startPrank(alice);
        vault.depositPLS{ value: aliceCol }(address(0), address(0));
        vault.mint(100e18, tailBefore, address(0));
        vm.stopPrank();
        assertEq(sorted.getLast(), alice, "precondition: Alice is the redemption target");

        // What the front-end computes: where Alice will sit after the redemption.
        // 100 of debt against 150 of collateral, redeeming 95, leaves 5 against
        // 55 — a nominal ratio eleven times her current one.
        uint256 newNICR = (vault.nominalCollateralRatio(alice) * 11);
        (address prevHint, address nextHint) = sorted.findInsertPosition(newNICR, sorted.getFirst(), address(0));

        vm.prank(alice);
        vault.redeem(95e18, 1, 1000, prevHint, nextHint);

        assertApproxEqRel(vault.debtOf(alice), 5e18, 1e15, "the redemption must go through");
        assertTrue(sorted.contains(alice));
    }

    /// The hint a caller is expected to use comes from the lens, which walks
    /// the same path `redeem` will and reports where the one partial lands.
    function test_LensComputesTheHintThatMakesItWork() public {
        uint256 col = _collateralWorth(10e18);
        for (uint256 i; i < 260; i++) {
            address user = address(uint160(0x10000 + i));
            vm.deal(user, col);
            address tail = sorted.getLast();
            vm.startPrank(user);
            vault.depositPLS{ value: col }(address(0), address(0));
            vault.mint(5e18, tail, address(0));
            vm.stopPrank();
        }
        uint256 aliceCol = _collateralWorth(150e18);
        address tailBefore = sorted.getLast();
        vm.startPrank(alice);
        vault.depositPLS{ value: aliceCol }(address(0), address(0));
        vault.mint(100e18, tailBefore, address(0));
        vm.stopPrank();

        (uint256 redeemable, address partialTarget, address prevHint, address nextHint,) =
            lens.redemptionPlan(95e18, 1);
        assertEq(redeemable, 95e18, "the plan must agree on what is redeemable");
        assertEq(partialTarget, alice, "and on which vault is left partially redeemed");

        vm.prank(alice);
        vault.redeem(redeemable, 1, 1000, prevHint, nextHint);
        assertApproxEqRel(vault.debtOf(alice), 5e18, 1e15);
    }

    /// The plan also reports a SHORTER fill than asked for, when the walk would
    /// otherwise leave a vault under the minimum.
    function test_LensReportsATrimmedFill() public {
        _open(carol, 4000e18, 1000e18);
        _open(bob, 2000e18, 1000e18);

        (uint256 redeemable,,,,) = lens.redemptionPlan(999e18, 5);
        assertLt(redeemable, 999e18, "the fill must be trimmed to leave a usable vault");
        assertApproxEqAbs(redeemable, 1000e18 - vault.MIN_DEBT(), 1e12);
    }

    /// Without a usable hint it fails loudly rather than silently mis-ordering —
    /// which is the correct behaviour, and is why the parameter had to come back.
    function test_LargeRedemptionWithoutAHintFailsLoudly() public {
        uint256 col = _collateralWorth(10e18);
        for (uint256 i; i < 260; i++) {
            address user = address(uint160(0x10000 + i));
            vm.deal(user, col);
            address tail = sorted.getLast();
            vm.startPrank(user);
            vault.depositPLS{ value: col }(address(0), address(0));
            vault.mint(5e18, tail, address(0));
            vm.stopPrank();
        }
        uint256 aliceCol = _collateralWorth(150e18);
        address tailBefore = sorted.getLast();
        vm.startPrank(alice);
        vault.depositPLS{ value: aliceCol }(address(0), address(0));
        vault.mint(100e18, tailBefore, address(0));

        vm.expectRevert(ThalerSortedVaults.HintRequired.selector);
        vault.redeem(95e18, 1, 1000, address(0), address(0));
        vm.stopPrank();
    }
}

contract ReviewRegressionsOracle is ThalerOracleTest {
    /// @dev FINDING 1, and the most serious of the five. An unconditional rule
    ///      restarts the confirmation clock whenever the target moves more than
    ///      TARGET_SHIFT_BPS. A market falling faster than that per poke
    ///      therefore reset the confirmation on every poke, and the committed
    ///      price never moved at all — frozen above a collapsing market with no
    ///      vault liquidatable, for as long as the fall continued. The harder
    ///      the crash, the more completely the oracle refused to admit it.
    ///
    ///      This is the same failure that stranded a TWAP 34.7% high in
    ///      production, reached from the opposite direction: there nobody was
    ///      calling the oracle, here every caller undid the one before.
    function test_ContinuingFallMakesProgress() public {
        uint256 clock = START;
        uint256 price = P0;
        uint256 epochAtStart;

        // Twelve hours of 5%-per-half-hour decline. Inside
        // MAX_CONFIRMATION_FREEZE the strict rule applies: each poke restarts
        // the confirmation clock, so nothing moves.
        for (uint256 step; step < 24; step++) {
            price = (price * 95) / 100;
            for (uint256 i; i < 5; i++) {
                pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * price) / 1e18));
            }
            clock += 30 minutes;
            vm.warp(clock);
            for (uint256 i; i < 5; i++) {
                pairs[i].sync();
            }
            oracle.poke();

            uint256 epoch = oracle.confirmationEpochStart();
            if (step == 0) epochAtStart = epoch;
            assertEq(epoch, epochAtStart, "the epoch must survive the restarts it exists to bound");
        }
        assertEq(oracle.lastPrice(), P0, "inside the bound: the strict rule, no movement");

        // Past the bound the oracle stops waiting for a settlement that is not
        // coming, and the staircase runs.
        for (uint256 step; step < 4; step++) {
            price = (price * 95) / 100;
            for (uint256 i; i < 5; i++) {
                pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * price) / 1e18));
            }
            clock += 30 minutes;
            vm.warp(clock);
            for (uint256 i; i < 5; i++) {
                pairs[i].sync();
            }
            oracle.poke();
        }
        assertLt(oracle.lastPrice(), P0, "the committed price never moved at all");
    }

    /// A genuine reversal still restarts, because that is different evidence.
    function test_ReversalRestartsTheConfirmation() public {
        uint256 clock = START + 30 minutes;
        _setAllPools((P0 * 80) / 100); // a hard fall
        vm.warp(clock);
        _syncAll();
        oracle.poke();
        (, uint256 firstSeenDown,, bool active) = oracle.pendingUpdate();
        assertTrue(active);

        clock += 30 minutes;
        _setAllPools((P0 * 140) / 100); // and now sharply the other way
        vm.warp(clock);
        _syncAll();
        oracle.poke();

        (, uint256 firstSeenUp,, bool stillActive) = oracle.pendingUpdate();
        if (stillActive) {
            assertGt(firstSeenUp, firstSeenDown, "a change of direction must start a new clock");
        }
    }

    function _setAllPools(uint256 price) internal {
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, uint112((uint256(R_WPLS) * price) / 1e18));
        }
    }

    function _syncAll() internal {
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
    }
}
