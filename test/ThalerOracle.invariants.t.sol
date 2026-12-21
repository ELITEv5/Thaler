// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

/**
 * Hostile-handler invariant suite for the oracle.
 *
 * The unit tests check behaviour we designed. These check properties that must
 * hold under ANY ordering the fuzzer can find: violent price moves in both
 * directions, pools draining below the reserve floor and refilling, time
 * jumping across confirmation and catch-up boundaries, pokes racing vault
 * calls, and relinks racing all of it.
 *
 * The property that matters most is the bound on catch-up. Letting one call
 * consume missed periods is what makes convergence independent of call rate,
 * and the thing that
 * must never follow from it is a single transaction moving the committed price
 * further than MAX_CATCHUP_STEPS allows.
 */
contract OracleHandler is Test {
    ThalerOracle public oracle;
    MockPair[5] public pairs;
    address public vault;

    uint112 constant R_WPLS = 1e28;

    // Ghosts
    uint256 public maxSingleCallMoveBps;
    uint256 public lastStepTimeSeen;
    bool public stepTimeWentBackwards;
    uint256 public pokesLanded;
    uint256 public stepsTaken;
    uint256 public confirmationsStarted;
    uint256 public priceMoves;
    bool public bootstrapUnset;

    /// Externally observed clock: the last time this handler SAW a median land.
    /// Kept independently of the oracle's own `lastMedianTime` so the staleness
    /// invariant cross-checks the contract rather than restating it.
    uint256 public ghostLastMedianLanded;

    /// Coverage ghosts. Read with a temporary afterInvariant() log whenever the
    /// handler changes: an invariant the campaign never reaches proves nothing.
    /// Last measured per run: holdsSeen 52, multiStepCatchups 4,
    /// maxSingleCallMoveBps 3061 (well past one 1000bps up-step).
    uint256 public holdsSeen;
    uint256 public clock;
    uint256 public multiStepCatchups;

    constructor(ThalerOracle _oracle, MockPair[5] memory _pairs, address _vault) {
        ghostLastMedianLanded = block.timestamp;
        oracle = _oracle;
        pairs = _pairs;
        vault = _vault;
    }

    function _before() internal view returns (uint256) {
        return oracle.lastPrice();
    }

    function _after(uint256 pricePre) internal {
        uint256 post = oracle.lastPrice();
        if (pricePre != 0 && post != pricePre) {
            priceMoves++;
            uint256 diff = post > pricePre ? post - pricePre : pricePre - post;
            uint256 bps = (diff * 10_000) / pricePre;
            if (bps > maxSingleCallMoveBps) maxSingleCallMoveBps = bps;
            // One down-step is 300bps and one up-step 1000bps, so anything past
            // those came from consuming more than one missed period.
            if (bps > 1000) multiStepCatchups++;
        }
        if (!oracle.bootstrapped()) bootstrapUnset = true;

        if (oracle.lastMedianTime() == block.timestamp) {
            ghostLastMedianLanded = block.timestamp;
        }
        (,,, bool pend) = oracle.pendingUpdate();
        if (pend && block.timestamp > oracle.lastUpdateTimestamp()) holdsSeen++;

        (,, uint256 stepTime, bool active) = oracle.pendingUpdate();
        if (active && stepTime != 0) {
            if (stepTime < lastStepTimeSeen) stepTokenBackwards();
            lastStepTimeSeen = stepTime;
        } else if (!active) {
            lastStepTimeSeen = 0;
        }
    }

    function stepTokenBackwards() internal {
        stepTimeWentBackwards = true;
    }

    /// @dev Move all pools to an arbitrary price within a wide band.
    function movePrice(uint16 bpsOfCurrent) public {
        uint256 bps = uint256(bpsOfCurrent) % 30_000; // 0..300% of current
        if (bps < 500) bps = 500;
        for (uint256 i; i < 5; i++) {
            (uint112 r0, uint112 r1,) = pairs[i].getReserves();
            if (r0 == 0 || r1 == 0) continue;
            pairs[i].setReserves(r0, uint112((uint256(r1) * bps) / 10_000));
        }
    }

    /// @dev Drain or refill a pool's stable side across the MIN_RESERVE_USD floor.
    function setDepth(uint8 which, uint112 stableReserve) public {
        uint112 r = stableReserve == 0 ? 1 : stableReserve;
        pairs[which % 5].setReserves(R_WPLS, r);
    }

    function syncAll() public {
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }
    }

    function poke() public {
        uint256 pre = _before();
        try oracle.poke() {
            pokesLanded++;
        } catch { }
        _after(pre);
    }

    /// @dev The realistic keeper pattern: warp one cooldown and poke, several
    ///      times running. Without this the 30-minute cooldown means a run
    ///      lands only a handful of pokes, the TWAPs never diverge far enough
    ///      to start a confirmation, and every staircase invariant is vacuous.
    /// @dev `clock` is storage on purpose. Under viaIR the optimiser treats
    ///      TIMESTAMP as pure and re-materialises it, so `vm.warp(block.timestamp
    ///      + x)` inside a loop can warp to the SAME instant every iteration —
    ///      which silently reduced this action to a single poke and left every
    ///      staircase invariant vacuous.
    function keeperCycles(uint8 n) public {
        _cycles((uint256(n) % 10) + 1);
    }

    /// @dev The scenario the staircase exists for: the keeper settles the TWAP,
    ///      the market then moves hard, and the keeper keeps running. Reaching
    ///      this needs a settle → move → re-read ORDER; picking actions
    ///      uniformly almost never produces it, which left every confirmation
    ///      and catch-up invariant vacuous.
    function marketMoveUnderKeeper(uint8 before_, uint16 bps, uint8 after_) public {
        // Other actions drain pools below the depth floor and never refill, so
        // without this the median cannot form and the scenario is unreachable.
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, 5e22);
        }
        _cycles((uint256(before_) % 4) + 2); // settle a recent snapshot
        movePrice(bps);
        _cycles((uint256(after_) % 12) + 1); // keep poking through the move
    }

    /// @dev The case time-proportional catch-up exists for: a confirmation ripens,
    ///      the keeper then goes quiet for hours while the pools keep trading,
    ///      and ONE poke arrives. Pools must keep trading through the gap or the
    ///      median cannot be read, `_updateIfValid` returns before the staircase
    ///      and catch-up is never reached at all.
    function keeperAsleepThenPoke(uint8 bpsSeed, uint8 gapSeed) public {
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R_WPLS, 5e22);
        }
        _cycles(3); // settle, and arm the confirmation on the move below
        movePrice(uint16(2000 + (uint256(bpsSeed) % 14_000))); // -80% .. +60%
        _cycles(1); // start the confirmation

        uint256 gaps = (uint256(gapSeed) % 24) + 1; // up to 12h of silence
        if (clock < block.timestamp) clock = block.timestamp;
        for (uint256 i; i < gaps; i++) {
            clock += 30 minutes;
            vm.warp(clock);
            for (uint256 j; j < 5; j++) {
                pairs[j].sync(); // the market does not stop because we did
            }
        }

        uint256 pre = _before();
        try oracle.poke() {
            pokesLanded++;
        } catch { }
        _after(pre);
    }

    function _cycles(uint256 cycles) internal {
        if (clock < block.timestamp) clock = block.timestamp;
        for (uint256 i; i < cycles; i++) {
            clock += 30 minutes + 1;
            vm.warp(clock);
            for (uint256 j; j < 5; j++) {
                pairs[j].sync();
            }
            uint256 pre = _before();
            try oracle.poke() {
                pokesLanded++;
            } catch { }
            _after(pre);
        }
    }

    function vaultCall(uint256 who) public {
        uint256 pre = _before();
        vm.prank(who % 3 == 0 ? vault : address(uint160(who | 1)));
        try oracle.getPriceWithTimestamp() { } catch { }
        _after(pre);
    }

    function warp(uint32 secs) public {
        if (clock < block.timestamp) clock = block.timestamp;
        clock += (uint256(secs) % 6 hours) + 1;
        vm.warp(clock);
    }

    function observe() public {
        (,,, bool active) = oracle.pendingUpdate();
        if (active) confirmationsStarted++;
        _after(oracle.lastPrice());
    }
}

contract ThalerOracleInvariantsTest is Test {
    ThalerOracle internal oracle;
    OracleHandler internal handler;
    MockPair[5] internal pairs;

    uint256 internal constant START = 1_700_000_000;
    uint112 constant R_WPLS = 1e28;
    uint112 constant R_STABLE = 5e22;

    function setUp() public {
        vm.warp(START);
        address wpls = address(new MockERC20(18));
        address stable = address(new MockERC20(18));
        for (uint256 i; i < 5; i++) {
            pairs[i] = new MockPair(wpls, stable, R_WPLS, R_STABLE);
        }
        oracle = new ThalerOracle(
            address(pairs[0]),
            address(pairs[1]),
            address(pairs[2]),
            address(pairs[3]),
            address(pairs[4]),
            wpls,
            5
        );
        address vault = makeAddr("vault");
        oracle.linkVault(vault);

        handler = new OracleHandler(oracle, pairs, vault);
        targetContract(address(handler));
    }

    /// @dev THE property behind the catch-up change. One call may consume missed
    ///      periods, but never more than MAX_CATCHUP_STEPS of them, so no single
    ///      transaction can walk the committed price an unbounded distance.
    ///      Down steps are 3% and up steps 10%, so the up direction binds:
    ///      1.10^12 - 1 = 213.8%. A generous ceiling still proves boundedness.
    function invariant_NoSingleCallMovesPriceUnbounded() public view {
        assertLe(handler.maxSingleCallMoveBps(), 21_400, "a call exceeded 12 up-steps");
    }

    /// @dev Consumed step periods are never refunded: lastStepTime only ever
    ///      advances within the life of one pending update.
    function invariant_StepTimeNeverRewinds() public view {
        assertFalse(handler.stepTimeWentBackwards(), "a consumed period was re-spent");
    }

    /// @dev Whatever the pools do, the price a liquidation sees is bounded to
    ///      the committed TWAP. This is what caps manipulation profit.
    function invariant_LiquidationPriceWithinClamp() public view {
        (uint256 p,) = oracle.getLiquidationPrice();
        uint256 last = oracle.lastPrice();
        if (last == 0) return;
        assertGe(p, (last * 8500) / 10_000);
        assertLe(p, (last * 11_500) / 10_000);
    }

    /// @dev REGRESSION: an unclamped stale fallback serves a RAW spot median. No
    ///      price this contract hands out may ever escape the clamp.
    function invariant_PeekNeverEscapesTheClamp() public view {
        (uint256 p,) = oracle.peekPriceView();
        uint256 last = oracle.lastPrice();
        if (last == 0) return;
        assertGe(p, (last * 8500) / 10_000);
        assertLe(p, (last * 11_500) / 10_000);
    }

    /// @dev Capacity can never exceed what present depth supports, so flash
    ///      liquidity cannot inflate the debt ceiling.
    function invariant_MaxSafeDebtNeverExceedsCurrentDepth() public view {
        uint256 cap = oracle.maxSafeDebt();
        uint256 depth;
        for (uint256 i; i < 5; i++) {
            (uint112 r0, uint112 r1,) = pairs[i].getReserves();
            if (r0 == 0 || r1 == 0) continue;
            if (uint256(r1) < oracle.MIN_RESERVE_USD()) continue;
            depth += r1;
        }
        assertLe(cap, depth * oracle.SAFE_CAPACITY_MULTIPLIER());
    }

    /// @dev Once a real median has been committed the oracle never reverts to
    ///      an uninitialised state, so the bootstrap path cannot be re-entered.
    function invariant_BootstrapIsOneWay() public view {
        assertFalse(handler.bootstrapUnset(), "bootstrapped must never un-set");
        assertTrue(oracle.bootstrapped());
    }

    /// @dev REGRESSION: staleness is a LIVENESS signal, not the age of the
    ///      committed price. The staircase deliberately freezes
    ///      `lastUpdateTimestamp` for up to CONFIRM_TIME_DOWN (4 hours), so an
    ///      oracle that keys staleness off the price clock declares itself
    ///      broken on every move it was built to absorb. Checked against the
    ///      handler's own observation of when a median last landed, so wiring
    ///      `stale` back to the price clock fails here.
    function invariant_StalenessTracksTheMedianClockNotThePriceClock() public view {
        (,, bool stale,,,) = oracle.priceWithStatus();
        uint256 ghostAge = block.timestamp - handler.ghostLastMedianLanded();
        if (ghostAge <= oracle.STALE_FALLBACK_AFTER()) {
            assertFalse(stale, "fed oracle reported itself stale");
        } else {
            assertTrue(stale, "unfed oracle must report stale");
        }
    }

    /// @dev An active pending update always carries a real target.
    function invariant_PendingUpdateIsWellFormed() public view {
        (uint256 target, uint256 firstSeen,, bool active) = oracle.pendingUpdate();
        if (active) {
            assertGt(target, 0);
            assertGt(firstSeen, 0);
            assertLe(firstSeen, block.timestamp);
        }
    }

    /// @dev The epoch is the thing that bounds how long the oracle may refuse
    ///      to converge, so a LEAKED epoch — one still set after the
    ///      confirmation it belonged to has gone — is a real defect: the next
    ///      disagreement would inherit a clock that is already part-spent and
    ///      could be forced through the staircase early.
    function invariant_EpochIsOpenExactlyWhileDisagreeing() public view {
        (,,, bool active) = oracle.pendingUpdate();
        uint256 epoch = oracle.confirmationEpochStart();
        if (!active) {
            assertEq(epoch, 0, "epoch leaked past the confirmation that opened it");
        } else {
            assertGt(epoch, 0, "disagreeing with no epoch to bound it");
            assertLe(epoch, block.timestamp);
        }
    }

    /// @dev The epoch may never be newer than the confirmation clock it bounds:
    ///      restarts inherit it, so it is always at or before `firstSeen`.
    function invariant_EpochNeverStartsAfterTheClockItBounds() public view {
        (, uint256 firstSeen,, bool active) = oracle.pendingUpdate();
        if (active) {
            assertLe(oracle.confirmationEpochStart(), firstSeen, "epoch cannot postdate its own clock");
        }
    }
}
