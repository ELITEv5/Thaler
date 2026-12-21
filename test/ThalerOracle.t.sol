// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { VaultLinked } from "../src/VaultLinked.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

contract ThalerOracleTest is Test {
    ThalerOracle internal oracle;
    MockPair[5] internal pairs;
    address internal wpls;
    address internal stable18;
    address internal vault = makeAddr("vault");

    /// @dev Literal start time. See the note on the poke test for why tests must
    ///      not cache `block.timestamp` across a vm.warp.
    uint256 internal constant START = 1_700_000_000;

    // Reserves chosen so price = 5e12 ($0.000005/PLS) and the stable side holds
    // $50,000 — comfortably over MIN_RESERVE_USD of $10,000.
    uint112 constant R_WPLS = 1e28;
    uint112 constant R_STABLE = 5e22;
    uint256 constant P0 = 5e12;

    /// @dev The depth multiplier every oracle test deploys with. Matches the
    ///      deploy script, so capacity figures asserted here are the real ones.
    uint256 internal constant TEST_CAPACITY_MULTIPLIER = 5;

    function setUp() public {
        vm.warp(START);
        wpls = address(new MockERC20(18));
        stable18 = address(new MockERC20(18));
        for (uint256 i; i < 5; i++) {
            pairs[i] = new MockPair(wpls, stable18, R_WPLS, R_STABLE);
        }
        oracle = _deploy();
    }

    function _deploy() internal returns (ThalerOracle) {
        return new ThalerOracle(
            address(pairs[0]),
            address(pairs[1]),
            address(pairs[2]),
            address(pairs[3]),
            address(pairs[4]),
            wpls,
            TEST_CAPACITY_MULTIPLIER
        );
    }

    /// @dev Move every pool to `newPrice` and let `secs` elapse so the TWAP
    ///      accumulators have a real window to average over.
    function _setAllPrices(uint256 newPrice, uint256 secs) internal {
        uint112 r1 = uint112((uint256(R_WPLS) * newPrice) / 1e18);
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, r1);
        }
        vm.warp(block.timestamp + secs);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
    }

    function _link() internal {
        oracle.linkVault(vault);
    }

    // ── Bootstrap ────────────────────────────────────────────────────────────

    function test_ConstructorSeedsFromSpotMedian() public view {
        assertEq(oracle.lastPrice(), P0);
        assertTrue(oracle.bootstrapped());
        assertEq(oracle.VERSION(), "ThalerOracle_v1");
    }

    /// @dev REGRESSION. Using `lastPrice == 1e18` as a "not initialised"
    ///      sentinel lets a genuine price of exactly 1e18 bypass the entire
    ///      staircase and commit any new price instantly. An explicit
    ///      `bootstrapped` flag carries that state instead.
    function test_APriceOfExactly1e18DoesNotBypassTheStaircase() public {
        // Rebuild the oracle seeded at exactly 1e18.
        for (uint256 i; i < 5; i++) {
            pairs[i] = new MockPair(wpls, stable18, R_WPLS, uint112(uint256(R_WPLS) / 1e0));
            pairs[i].setReserves(R_WPLS, uint112(uint256(R_WPLS))); // price = 1e18
        }
        ThalerOracle o = _deploy();
        assertEq(o.lastPrice(), 1e18, "seeded at exactly 1e18");
        assertTrue(o.bootstrapped());

        // A 20% drop must start a confirmation, NOT commit instantly.
        uint112 r1 = uint112((uint256(R_WPLS) * 8) / 10);
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, r1);
        }
        vm.warp(block.timestamp + 31 minutes);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        o.poke();

        assertEq(o.lastPrice(), 1e18, "price must not move on an unconfirmed drop");
        (,, bool active) = _pending(o);
        assertTrue(active, "a confirmation must be pending");
    }

    function _pending(ThalerOracle o) internal view returns (uint256, uint256, bool) {
        (uint256 target, uint256 firstSeen,, bool active) = o.pendingUpdate();
        return (target, firstSeen, active);
    }

    // ── Staircase ────────────────────────────────────────────────────────────

    function test_SmallMoveCommitsInstantly() public {
        _setAllPrices((P0 * 10_050) / 10_000, 31 minutes); // +0.5%, under the 5% up threshold
        oracle.poke();
        assertApproxEqRel(oracle.lastPrice(), (P0 * 10_050) / 10_000, 0.02e18);
    }

    function test_LargeDropStartsAConfirmationAndDoesNotMovePrice() public {
        _setAllPrices((P0 * 7000) / 10_000, 31 minutes); // -30%
        oracle.poke();

        assertEq(oracle.lastPrice(), P0, "a big drop must not move the price immediately");
        (, , bool active) = _pending(oracle);
        assertTrue(active);
    }

    function test_OneStepAfterConfirmTime() public {
        _setAllPrices((P0 * 7000) / 10_000, 31 minutes);
        oracle.poke();

        vm.warp(block.timestamp + 4 hours);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        oracle.poke();

        // exactly one 3% step down
        assertApproxEqRel(oracle.lastPrice(), (P0 * 9700) / 10_000, 0.001e18);
    }

    // ── Time-proportional catch-up (the headline change) ─────────────────────

    /// @dev One fixed step per call, however long a confirmation has been ripe,
    ///      cannot converge faster than somebody calls it. Measured in
    ///      production, that stranded a live TWAP 34.7% above market for
    ///      ~100 days.
    function test_CatchUpConsumesMissedPeriods() public {
        _setAllPrices((P0 * 5000) / 10_000, 31 minutes); // -50%
        oracle.poke();

        // Ripen, then stay away for a further 5 step periods.
        vm.warp(block.timestamp + 4 hours + (5 * 30 minutes));
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        (uint256 available, uint256 capped) = oracle.pendingCatchup();
        assertEq(available, 6, "5 missed periods plus the current one");
        assertEq(capped, 6);

        oracle.poke();

        // six compounding 3% steps: 0.97^6
        uint256 expected = P0;
        for (uint256 i; i < 6; i++) {
            expected -= (expected * 300) / 10_000;
        }
        assertApproxEqRel(oracle.lastPrice(), expected, 0.001e18);
    }

    function test_CatchUpIsCappedPerCall() public {
        _setAllPrices((P0 * 2000) / 10_000, 31 minutes); // -80%
        oracle.poke();

        vm.warp(block.timestamp + 4 hours + (100 * 30 minutes)); // wildly late
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        (uint256 available, uint256 capped) = oracle.pendingCatchup();
        assertEq(available, 101);
        assertEq(capped, oracle.MAX_CATCHUP_STEPS(), "must be capped");

        oracle.poke();
        uint256 expected = P0;
        for (uint256 i; i < 12; i++) {
            expected -= (expected * 300) / 10_000;
        }
        assertApproxEqRel(oracle.lastPrice(), expected, 0.001e18);
    }

    /// @dev The critical safety property of catch-up: a period consumed once can
    ///      never be consumed again, or two quick calls would move the price
    ///      twice as far as elapsed time allows.
    function test_PeriodsAreNeverCountedTwice() public {
        _setAllPrices((P0 * 5000) / 10_000, 31 minutes);
        oracle.poke();

        vm.warp(block.timestamp + 4 hours + (3 * 30 minutes));
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        oracle.poke();
        uint256 afterFirst = oracle.lastPrice();

        // Immediately poke again (cooldown has elapsed in wall time, but no new
        // step period has): the price must not move.
        vm.warp(block.timestamp + 31 minutes);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        // The first call consumed 4 periods for 3 elapsed ones (the +1 is the
        // step due on arrival), so lastStepTime already sits one period in the
        // future. 31 more minutes therefore buys exactly ONE step, not two.
        (uint256 available,) = oracle.pendingCatchup();
        assertEq(available, 1, "a consumed period must never be re-spent");

        oracle.poke();
        uint256 afterSecond = oracle.lastPrice();

        uint256 oneStep = afterFirst - ((afterFirst * 300) / 10_000);
        assertApproxEqRel(afterSecond, oneStep, 0.001e18);
        assertGt(afterSecond, (afterFirst * 90) / 100, "must not have leapt");
    }

    function test_UpMovesUseTheLargerStep() public {
        _setAllPrices((P0 * 15_000) / 10_000, 31 minutes); // +50%
        oracle.poke();
        (, , bool active) = _pending(oracle);
        assertTrue(active);

        vm.warp(block.timestamp + 30 minutes); // CONFIRM_TIME_UP
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
        oracle.poke();
        assertApproxEqRel(oracle.lastPrice(), (P0 * 11_000) / 10_000, 0.001e18); // +10%
    }

    /// @dev REGRESSION, from an external review. This test used to assert the
    ///      OPPOSITE: that a target moving more than TARGET_SHIFT_BPS restarts
    ///      the confirmation clock. It does so no longer when the move
    ///      continues in the direction already being confirmed, because that is
    ///      more evidence for the same move, not evidence of a different one.
    ///      Restarting on it meant a market falling faster than the shift
    ///      threshold per poke reset the clock on every poke and the committed
    ///      price never moved at all — frozen above a collapsing market, with
    ///      nothing liquidatable, for as long as the fall lasted.
    /// @dev A continuing fall restarts the confirmation CLOCK — that is the
    ///      "never chase a moving target" rule, and it is kept — but it must not
    ///      restart the EPOCH, which is what bounds how long the refusal to
    ///      converge may last. See OracleBoundedFreeze.t.sol for the argument.
    function test_ContinuingFallRestartsTheClockButNotTheEpoch() public {
        _setAllPrices((P0 * 7000) / 10_000, 31 minutes);
        oracle.poke();
        (, uint256 firstSeenA,) = _pending(oracle);
        uint256 epochA = oracle.confirmationEpochStart();
        assertGt(epochA, 0, "the epoch opened with the first confirmation");

        vm.warp(block.timestamp + 1 hours);
        _setAllPrices((P0 * 4000) / 10_000, 31 minutes); // target moves >3%, same way
        oracle.poke();

        (uint256 targetB, uint256 firstSeenB, bool active) = _pending(oracle);
        assertTrue(active);
        assertGt(firstSeenB, firstSeenA, "the clock restarts: the market has not settled");
        assertEq(oracle.confirmationEpochStart(), epochA, "but the epoch carries over, and bounds it");
        // targetB is a TWAP across the oracle's whole window, which still holds
        // an hour at the previous level, so it lands between the two prices
        // rather than on the new spot.
        assertLt(targetB, (P0 * 7000) / 10_000, "target tracked the new, lower price");
        assertGt(targetB, (P0 * 4000) / 10_000, "and is a TWAP, not the spot");
        assertEq(oracle.lastPrice(), P0, "still no movement");
    }

    function test_RecoveryCancelsPending() public {
        _setAllPrices((P0 * 7000) / 10_000, 31 minutes);
        oracle.poke();
        (, , bool active) = _pending(oracle);
        assertTrue(active);

        _setAllPrices(P0, 31 minutes); // back to the committed price
        oracle.poke();

        (, , bool stillActive) = _pending(oracle);
        assertFalse(stillActive, "recovery must clear the pending update");
        assertApproxEqRel(oracle.lastPrice(), P0, 0.01e18);
    }

    // ── Stale fallback ───────────────────────────────────────────────────────

    /// @dev REGRESSION. Serving a RAW spot median once the TWAP is 24h old,
    ///      while the vault stays live to the 7-day death threshold, lets a
    ///      suppressed spot reach logic that assumed a manipulation-bounded
    ///      price. The fallback is clamped.
    function test_StaleFallbackIsClamped() public {
        uint256 committed = oracle.lastPrice();

        // Crash spot 80% and let the TWAP go stale without any poke.
        _setAllPrices((P0 * 2000) / 10_000, 25 hours);

        (uint256 price,, bool stale, bool fellBack,,) = oracle.priceWithStatus();
        assertTrue(stale);
        assertTrue(fellBack);

        uint256 floorPrice = (committed * (10_000 - oracle.MAX_SPOT_DEVIATION_BPS())) / 10_000;
        assertEq(price, floorPrice, "must clamp to -15% of the committed TWAP");
        assertGt(price, (P0 * 2000) / 10_000, "raw spot must not reach the caller");
    }

    function test_FreshPriceReportsNoFallback() public view {
        (uint256 price, uint256 ts, bool stale, bool fellBack,,) = oracle.priceWithStatus();
        assertEq(price, P0);
        assertEq(ts, oracle.lastUpdateTimestamp());
        assertFalse(stale);
        assertFalse(fellBack);
    }

    // ── Spot warning + liquidation price ─────────────────────────────────────

    function test_SpotWarningArmsAndClampsLiquidationPrice() public {
        uint256 committed = oracle.lastPrice();
        _setAllPrices((P0 * 5000) / 10_000, 31 minutes); // spot -50%
        oracle.poke();
        assertGt(oracle.spotWarningStart(), 0, "warning should be armed");
        assertFalse(oracle.isSpotLiquidationEnabled(), "not yet confirmed");

        vm.warp(block.timestamp + 90 minutes);
        assertTrue(oracle.isSpotLiquidationEnabled());

        (uint256 p, bool isSpot) = oracle.getLiquidationPrice();
        assertTrue(isSpot);
        uint256 floorPrice = (oracle.lastPrice() * 8500) / 10_000;
        assertEq(p, floorPrice, "clamped to -15% of the TWAP, not raw spot");
        assertLt(p, committed);
    }

    function test_SpotWarningClears() public {
        _setAllPrices((P0 * 5000) / 10_000, 31 minutes);
        oracle.poke();
        assertGt(oracle.spotWarningStart(), 0);

        _setAllPrices(P0, 31 minutes);
        oracle.poke();
        assertEq(oracle.spotWarningStart(), 0, "warning must clear on recovery");
    }

    // ── Pool validity ────────────────────────────────────────────────────────

    function test_BelowMinValidPoolsThePriceDoesNotMove() public {
        // Drain three pools under MIN_RESERVE_USD, leaving only two valid.
        // Note: do NOT use _setAllPrices here, it would refill them.
        for (uint256 i; i < 3; i++) {
            pairs[i].setReserves(R_WPLS, 1e21); // $1,000 < $10,000 minimum
        }
        vm.warp(block.timestamp + 31 minutes);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        uint256 before = oracle.lastPrice();
        oracle.poke();
        assertEq(oracle.lastPrice(), before, "fewer than 3 valid pools: no update");
        assertEq(oracle.getSpotPrice(), 0, "spot median must refuse too");
    }

    // ── maxSafeDebt ──────────────────────────────────────────────────────────

    function test_MaxSafeDebtUsesRollingMinimumNotCurrentDepth() public {
        uint256 atStart = oracle.maxSafeDebt();
        assertEq(atStart, uint256(R_STABLE) * 5 * 5, "5 pools x depth x multiplier");

        // Flash-inflate depth 10x. The rolling minimum must still dominate.
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS * 10, R_STABLE * 10);
        }
        assertEq(oracle.maxSafeDebt(), atStart, "inflated depth must not raise the cap");
    }

    // ── Vault linkage (inherited) ────────────────────────────────────────────

    function test_RelinkFreeUntilTheOracleHasServedTheVault() public {
        _link();
        assertEq(oracle.vault(), vault);

        address vault2 = makeAddr("vault2");
        oracle.linkVault(vault2); // still free: never served a price
        assertEq(oracle.vault(), vault2);

        vm.warp(block.timestamp + 2 minutes);
        vm.prank(vault2);
        oracle.getPriceWithTimestamp();
        assertTrue(oracle.hasServedVault());

        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        oracle.linkVault(vault);
    }

    function test_OnlyVaultMayAdvanceState() public {
        _link();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(VaultLinked.NotVault.selector);
        oracle.getPriceWithTimestamp();
    }

    /// @dev Uses the literal START constant, never a cached `block.timestamp`.
    ///      Under viaIR the optimiser treats TIMESTAMP as pure and
    ///      re-materialises it at each use, so a local "snapshot" silently
    ///      tracks every later vm.warp. That produced a 30-minute error here.
    function test_PokeIsPermissionlessAndStampsTheClock() public {
        uint256 t0 = START;
        assertFalse(oracle.canPoke(), "not pokeable for one interval after deploy");
        assertEq(oracle.timeUntilNextPoke(), 30 minutes);

        vm.warp(t0 + 30 minutes);
        assertTrue(oracle.canPoke());
        assertEq(oracle.timeUntilNextPoke(), 0);

        vm.prank(makeAddr("anyone")); // no permissions needed
        oracle.poke();
        assertEq(oracle.lastPokeTime(), t0 + 30 minutes);

        vm.warp(t0 + 59 minutes);
        assertFalse(oracle.canPoke(), "one minute short of the next interval");
        assertEq(oracle.timeUntilNextPoke(), 60);

        vm.warp(t0 + 60 minutes);
        assertTrue(oracle.canPoke());
    }

    function test_PokeInsideTheCooldownReverts() public {
        vm.warp(block.timestamp + 30 minutes);
        oracle.poke();

        vm.expectRevert(ThalerOracle.PokeCooldown.selector);
        oracle.poke();
    }

    function test_OracleHoldsNoFundsAndHasNoPayablePath() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(oracle).call{ value: 1 ether }("");
        assertFalse(ok, "oracle must reject value: it is a price contract, not a vault");
        assertEq(address(oracle).balance, 0);
    }

    // ── the timelocked relink, which only the ORACLE keeps ───────────────────
    //
    // The token's copy was removed: repointing it revokes the old vault's
    // permission to burn and so freezes every open position. Repointing the
    // ORACLE takes nothing from anybody — positions live in the vault, not in
    // the price feed — so it keeps the timelock, and the shared machinery in
    // VaultLinked is exercised here.

    function test_TimelockedVaultChange() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();

        oracle.proposeVault(vaultB);
        assertEq(oracle.pendingVault(), vaultB);
        assertEq(oracle.vault(), vault, "the vault must not change at proposal time");

        vm.expectRevert(VaultLinked.TimelockNotElapsed.selector);
        oracle.executeVaultChange();

        vm.warp(START + 7 days + 1);
        oracle.executeVaultChange();
        assertEq(oracle.vault(), vaultB);
        assertEq(oracle.pendingVault(), address(0));
    }

    function test_ExecuteIsPermissionless() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();
        oracle.proposeVault(vaultB);
        vm.warp(START + 7 days + 1);

        vm.prank(makeAddr("stranger")); // anyone may finish a week-old proposal
        oracle.executeVaultChange();
        assertEq(oracle.vault(), vaultB);
    }

    function test_CancelVaultChange() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();
        oracle.proposeVault(vaultB);
        oracle.cancelVaultChange();

        assertEq(oracle.pendingVault(), address(0));
        vm.warp(START + 30 days);
        vm.expectRevert(VaultLinked.NoPendingChange.selector);
        oracle.executeVaultChange();
        assertEq(oracle.vault(), vault);
    }

    /// Make the relink no longer free, so the timelocked path is the only one.
    function _serveOnce() internal {
        _link();
        vm.prank(vault);
        oracle.getPriceWithTimestamp();
        assertTrue(oracle.hasServedVault());
    }

    /// @dev Ported from the token's suite when the token lost its timelocked
    ///      relink. These exercise the shared VaultLinked machinery, which only
    ///      the oracle still uses.
    function test_ProposalExpiresAndMustBeReproposed() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();
        oracle.proposeVault(vaultB);

        vm.warp(oracle.pendingVaultReadyAt() + 7 days + 1);
        vm.expectRevert(VaultLinked.ProposalExpired.selector);
        oracle.executeVaultChange();
        assertEq(oracle.vault(), vault, "a stale proposal must not take effect");

        // Re-proposing restarts the full public notice period.
        oracle.proposeVault(vaultB);
        assertEq(oracle.pendingVaultReadyAt(), block.timestamp + 7 days);
        vm.warp(block.timestamp + 7 days);
        oracle.executeVaultChange();
        assertEq(oracle.vault(), vaultB);
    }

    function test_ProposeRefusedWhenExecutionWindowWouldNotFit() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();
        vm.warp(oracle.bootstrapEnds() - 7 days - 7 days + 1);

        vm.expectRevert(VaultLinked.WindowTooShort.selector);
        oracle.proposeVault(vaultB);
    }

    function test_SealClearsAPendingChange() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();
        oracle.proposeVault(vaultB);
        oracle.seal();

        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(VaultLinked.AlreadySealed.selector);
        oracle.executeVaultChange();
        assertEq(oracle.vault(), vault);
    }

    function test_VaultChangeStateView() public {
        address vaultB = makeAddr("vaultB");
        _serveOnce();
        (address t0, uint256 e0, uint256 x0) = oracle.vaultChangeState();
        assertEq(t0, address(0));
        assertEq(e0, 0);
        assertEq(x0, 0);

        oracle.proposeVault(vaultB);
        (address t1, uint256 e1, uint256 x1) = oracle.vaultChangeState();
        assertEq(t1, vaultB);
        assertEq(e1, block.timestamp + 7 days);
        assertEq(x1, block.timestamp + 14 days);
    }
}
