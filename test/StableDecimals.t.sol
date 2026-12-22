// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console2 } from "forge-std/Test.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { MockPair, MockERC20 } from "./mocks/MockPair.sol";

/**
 * Does a pool whose stable side has SIX decimals price the same as one with
 * eighteen, at the same economic price?
 *
 * It did not. Both price paths divided the RAW stable reserve by the WPLS
 * reserve and rescaled the quotient afterwards:
 *
 *   p = (r_stable * 1e18) / r_wpls      // 6-decimal stable -> a single digit
 *   p = _normalizeTo1e18(p, 6)          // multiplied back up by 1e12
 *
 * For a 6-decimal stable against 18-decimal WPLS that quotient is a number
 * like 4, so the price came back as exactly 4e12 — every fractional digit
 * gone, and the pool able to report only whole multiples of 1e-6 USD.
 *
 * It was not academic. On PulseChain three of the five pools are 6-decimal
 * (USDC twice, USDT), two of those qualified on depth, and together they
 * carried $532,081 of $874,819 — a majority of the weight. The live median
 * read $0.000004000 against a true $0.000004899: 18.3% low, which understates
 * every borrower's collateral ratio by the same factor and makes a vault at a
 * genuine 134.7% read as 110% and liquidatable.
 *
 * NOT ONE ORACLE TEST USED A SIX-DECIMAL STABLE. Every fixture in the suite
 * built `MockERC20(18)`, three of them in a variable named `stable18`, so the
 * whole class was invisible to it. That is why this file exists, and why it
 * leads with the mixed-decimal case rather than a tidy single-decimal one:
 * production is mixed, and a bug that scales both sides equally hides in a
 * uniform fixture.
 */
contract StableDecimalsTest is Test {
    ThalerOracle internal oracle;
    MockPair[5] internal pairs;
    address internal wpls;
    address internal stable18;
    address internal stable6;
    address internal vault = makeAddr("vault");

    uint256 internal constant START = 1_700_000_000;

    /// 1e10 WPLS, which at the price below is $48,986 of depth per pool —
    /// comfortably over MIN_RESERVE_USD, so every pool qualifies.
    uint112 constant R_WPLS = 1e28;

    /// $0.0000048986. Deliberately NOT a whole number of 1e-6 USD: a price of
    /// exactly $0.000005 divides cleanly and the old code returned it
    /// correctly, which is how a fixture can sit on this bug and feel fine.
    uint256 constant P = 4_898_600_000_000;
    uint112 constant R_STABLE_18 = 48_986e18;
    uint112 constant R_STABLE_6 = 48_986e6;

    /// A second price, also not a whole 1e-6, for the TWAP arm.
    uint256 constant P2 = 5_251_600_000_000;
    uint112 constant R2_STABLE_18 = 52_516e18;
    uint112 constant R2_STABLE_6 = 52_516e6;

    function setUp() public {
        vm.warp(START);
        wpls = address(new MockERC20(18));
        stable18 = address(new MockERC20(18));
        stable6 = address(new MockERC20(6));
    }

    /// Mirrors PulseChain: the DAI pairs hold WPLS as token0 with an 18-decimal
    /// stable, the USDC and USDT pairs hold a 6-decimal stable as token0.
    function _deployProductionShaped() internal {
        pairs[0] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        pairs[1] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        pairs[2] = new MockPair(stable6, wpls, R_STABLE_6, R_WPLS);
        pairs[3] = new MockPair(stable6, wpls, R_STABLE_6, R_WPLS);
        pairs[4] = new MockPair(stable6, wpls, R_STABLE_6, R_WPLS);
        _link();
    }

    function _deployAllSixDecimal() internal {
        for (uint256 i; i < 5; i++) {
            pairs[i] = new MockPair(stable6, wpls, R_STABLE_6, R_WPLS);
        }
        _link();
    }

    function _link() internal {
        oracle = new ThalerOracle(
            address(pairs[0]),
            address(pairs[1]),
            address(pairs[2]),
            address(pairs[3]),
            address(pairs[4]),
            wpls,
            5
        );
        oracle.linkVault(vault);
    }

    // ── The decisive property ────────────────────────────────────────────────

    /// Five pools, identical economic price, three of them 6-decimal. The
    /// median must be that price. Before the fix the three 6-decimal pools
    /// reported 4e12 and owned the weight, so the median was 4e12 — 18% low.
    function test_MixedDecimalPoolsAtOnePriceReportThatOnePrice() public {
        _deployProductionShaped();

        uint256 spot = oracle.getSpotPrice();
        console2.log("true price   :", P);
        console2.log("spot median  :", spot);
        console2.log("quantised to :", (spot / 1e12) * 1e12);

        assertEq(spot, P, "a pool's decimals must not change the price it reports");
        assertEq(oracle.lastPrice(), P, "and the bootstrap takes that median");
    }

    /// The sharp form, independent of any expected constant: a price derived by
    /// dividing before rescaling can only ever be a whole multiple of 1e12 for
    /// these pools. A correct one keeps the remainder.
    function test_ASixDecimalPoolKeepsPrecisionBelowTheStableUnit() public {
        _deployAllSixDecimal();

        uint256 spot = oracle.getSpotPrice();
        assertEq(spot, P, "full precision from a 6-decimal pool");
        assertTrue(spot % 1e12 != 0, "a quantised price is a multiple of 1e12; this must not be");
    }

    /// The same pools, differing only in decimals, must not disagree.
    function test_SixAndEighteenDecimalPoolsDoNotDisagree() public {
        pairs[0] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        pairs[1] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        pairs[2] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        pairs[3] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        pairs[4] = new MockPair(wpls, stable18, R_WPLS, R_STABLE_18);
        _link();
        uint256 eighteen = oracle.getSpotPrice();

        _deployAllSixDecimal();
        uint256 six = oracle.getSpotPrice();

        console2.log("18-decimal pools:", eighteen);
        console2.log(" 6-decimal pools:", six);
        assertEq(six, eighteen, "decimals are a representation, not a price");
    }

    // ── The TWAP arm, which had the same defect ──────────────────────────────

    /// `_tryTWAP` divided the cumulative delta before rescaling too, so the
    /// averaged price was quantised exactly as the spot one was. Move the
    /// 6-decimal pools to a second non-integer price and the target the
    /// staircase aims at must carry that price's full precision.
    function test_TheTwapArmKeepsPrecisionToo() public {
        _deployAllSixDecimal();
        assertEq(oracle.lastPrice(), P, "bootstrap");

        // Trade to the new price, then let a full step period of it accumulate.
        vm.warp(block.timestamp + 1);
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(R2_STABLE_6, R_WPLS);
        }
        vm.warp(block.timestamp + 31 minutes);
        for (uint256 i; i < 5; i++) {
            pairs[i].sync();
        }

        oracle.poke();

        uint256 target = oracle.pendingTarget();
        uint256 observed = target != 0 ? target : oracle.lastPrice();
        console2.log("true new price :", P2);
        console2.log("oracle aims at :", observed);

        assertTrue(observed > P, "the TWAP must have seen the rise at all");
        assertTrue(
            observed % 1e12 != 0, "a TWAP that divides before rescaling can only land on 1e12 steps"
        );
        assertApproxEqRel(observed, P2, 0.01e18, "and must land on the real price, within a step");
    }

    /// A move smaller than one stable unit must register. Under the old
    /// arithmetic a 6-decimal pool needed a ~25% move at this price level
    /// before its reported price changed by even one wei.
    function test_ASubUnitMoveOnASixDecimalPoolRegisters() public {
        _deployAllSixDecimal();
        uint256 before = oracle.getSpotPrice();

        // +2%, which is 0.098e-6 USD — a fifth of one stable unit.
        uint112 nudged = uint112((uint256(R_STABLE_6) * 10_200) / 10_000);
        for (uint256 i; i < 5; i++) {
            pairs[i].setReserves(nudged, R_WPLS);
        }

        uint256 moved = oracle.getSpotPrice();
        console2.log("before:", before);
        console2.log("after :", moved);

        assertGt(moved, before, "a 2% move must move the price");
        assertApproxEqRel(moved, (before * 10_200) / 10_000, 0.0001e18, "by about 2%");
    }

    // ── Depth was never the broken part, and must stay that way ──────────────

    /// `MIN_RESERVE_USD` and `maxSafeDebt` always scaled the reserve before
    /// comparing, so they were correct throughout. Pin that, so a fix to the
    /// price arm cannot quietly regress the depth arm.
    function test_DepthIsMeasuredTheSameInBothRepresentations() public {
        _deployProductionShaped();
        uint256 mixed = oracle.maxSafeDebt();

        _deployAllSixDecimal();
        uint256 allSix = oracle.maxSafeDebt();

        assertEq(allSix, mixed, "five equal pools are five equal pools");
        assertGt(allSix, 0, "and they clear the depth floor");
    }
}
