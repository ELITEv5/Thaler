// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console } from "forge-std/Test.sol";
import { Thaler } from "../src/Thaler.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { ThalerLens } from "../src/ThalerLens.sol";

interface IPair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function sync() external;
}

interface ILiveReferenceOracle {
    function getSpotPrice() external view returns (uint256);
    function lastPrice() external view returns (uint256);
}

/**
 * FORK TESTS — the protocol against the real PulseChain pools.
 *
 * Everything else in this repo runs against MockPair, which was built to the
 * oracle's assumptions. These tests run it against pools nobody built for it.
 * Two differences from the fixtures matter and are exactly the shape of bug a
 * mock cannot catch:
 *
 *   - TOKEN ORDERING FLIPS. WPLS is token0 in both DAI pools and token1 in all
 *     three USDC/USDT pools. The fixtures only ever had it as token0.
 *   - DECIMALS DIFFER. DAI is 18, USDC and USDT are 6. The fixtures were all
 *     18, so every `10 ** (18 - stableDecimals)` scaling was multiplying by 1.
 *
 * Run with:
 *   forge test --match-path test/ForkPulseChain.t.sol \
 *     --fork-url https://pulsechain-rpc.publicnode.com
 */
contract ForkPulseChainTest is Test {
    address constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;
    address constant PAIR_DAI_V1 = 0xE56043671df55dE5CDf8459710433C10324DE0aE;
    address constant PAIR_DAI_V2 = 0x146E1f1e060e5b5016Db0D118D2C5a11A240ae32;
    address constant PAIR_USDC_V1 = 0x6753560538ECa67617A9Ce605178F788bE7E524E;
    address constant PAIR_USDC_V2 = 0x8eBe62D5e9D26b637673d91f56900233d6A4910d;
    address constant PAIR_USDT_V1 = 0x322Df7921F28F1146Cdf62aFdaC0D6bC0Ab80711;

    /// An independently deployed live PLS oracle, used only as a second
    /// opinion on the price this one derives from the same pools.
    address constant REFERENCE_ORACLE = 0xaaa9e184BA6Ef908c464A2c9e91B990bEAb7faB7;

    uint256 constant DEBT_CEILING = 10_000_000e18;

    Thaler internal thlr;
    ThalerOracle internal oracle;
    ThalerVault internal vault;
    ThalerSortedVaults internal sorted;
    ThalerLens internal lens;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        // Skip the whole suite when not forked, so a plain `forge test` is green.
        if (block.chainid != 369) return;
        _deployAll();
    }

    function _deployAll() internal {
        thlr = new Thaler();
        oracle = new ThalerOracle(
            PAIR_DAI_V1, PAIR_DAI_V2, PAIR_USDC_V1, PAIR_USDC_V2, PAIR_USDT_V1, WPLS, 5
        );
        vault = new ThalerVault(WPLS, address(thlr), address(oracle), DEBT_CEILING, DEBT_CEILING);
        sorted = new ThalerSortedVaults(address(vault));
        vault.setSortedVaults(address(sorted));
        thlr.linkVault(address(vault));
        oracle.linkVault(address(vault));
        lens = new ThalerLens(address(vault));
    }

    modifier onlyFork() {
        if (block.chainid != 369) {
            console.log("SKIPPED: not forked. Pass --fork-url for the real-pool tests.");
            return;
        }
        _;
    }

    /// Advance time and restamp every pool, so the TWAP has a real window.
    function _advance(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + secs / 10);
        address[5] memory ps = [PAIR_DAI_V1, PAIR_DAI_V2, PAIR_USDC_V1, PAIR_USDC_V2, PAIR_USDT_V1];
        for (uint256 i; i < 5; i++) {
            IPair(ps[i]).sync();
        }
    }

    // ── Integration: did we read the real pools correctly at all? ────────────

    /// @dev THE test the mocks could not run. Both orderings and both decimal
    ///      scalings, read off chain rather than off a fixture.
    function test_PoolOrientationAndDecimalsAreReadCorrectly() public onlyFork {
        address[5] memory ps = [PAIR_DAI_V1, PAIR_DAI_V2, PAIR_USDC_V1, PAIR_USDC_V2, PAIR_USDT_V1];

        for (uint256 i; i < 5; i++) {
            (,, uint40 ts, uint8 dec, bool wplsIs0) = _pairAt(i);
            bool trueWplsIs0 = IPair(ps[i]).token0() == WPLS;
            address stable = trueWplsIs0 ? IPair(ps[i]).token1() : IPair(ps[i]).token0();
            uint8 trueDec = IERC20Dec(stable).decimals();

            assertEq(wplsIs0, trueWplsIs0, "orientation misread");
            assertEq(dec, trueDec, "decimals misread");
            assertGt(ts, 0, "pool never stamped at construction");
            console.log("pool", i, wplsIs0 ? "WPLS=token0" : "WPLS=token1", trueDec);
        }
    }

    /// @dev Both orderings must actually be present, or this test proves nothing.
    function test_TheRealPoolsCoverBothOrderings() public view onlyFork {
        bool sawToken0;
        bool sawToken1;
        address[5] memory ps = [PAIR_DAI_V1, PAIR_DAI_V2, PAIR_USDC_V1, PAIR_USDC_V2, PAIR_USDT_V1];
        for (uint256 i; i < 5; i++) {
            if (IPair(ps[i]).token0() == WPLS) sawToken0 = true;
            else sawToken1 = true;
        }
        assertTrue(sawToken0 && sawToken1, "the fixture gap this file exists to close");
    }

    /// @dev The bootstrap price against a read of the same reserves performed
    ///      HERE, in the test, from scratch.
    ///
    ///      This test used to compare against REFERENCE_ORACLE and require
    ///      agreement within 2%. It passed, and it was worthless: the two
    ///      agreed TO THE WEI on a ratio that cannot divide evenly, because
    ///      both truncated a 6-decimal pool's price to a single digit and
    ///      scaled it back up. Thaler's oracle is a port of that contract, so
    ///      "two implementations agree" was one implementation agreeing with
    ///      itself. Exact agreement on a messy ratio is evidence of a shared
    ///      bug, not of correctness.
    ///
    ///      So this computes the weighted median independently and demands the
    ///      oracle return exactly it. A weighted median returns one of its
    ///      inputs, so equality is the right assertion, not a tolerance.
    function test_BootstrapPriceMatchesAnIndependentReadOfTheSameReserves() public view onlyFork {
        uint256[5] memory px;
        uint256[5] memory wt;
        uint256 n;

        for (uint256 i; i < 5; i++) {
            (address pair,,, uint8 dec, bool wplsIs0) = _pairAt(i);
            (uint112 r0, uint112 r1,) = IPair(pair).getReserves();
            if (r0 == 0 || r1 == 0) continue;

            uint256 stable = uint256(wplsIs0 ? r1 : r0) * (10 ** (18 - dec));
            if (stable < oracle.MIN_RESERVE_USD()) continue;

            // Scale first, divide second — the whole point.
            px[n] = (stable * 1e18) / uint256(wplsIs0 ? r0 : r1);
            wt[n] = stable;
            n++;
        }

        assertGe(n, oracle.MIN_VALID_POOLS(), "not enough live pools to check against");

        // Weighted median, computed here rather than borrowed from the oracle.
        uint256 total;
        for (uint256 i; i < n; i++) {
            total += wt[i];
        }
        for (uint256 i; i < n; i++) {
            for (uint256 j = i + 1; j < n; j++) {
                if (px[j] < px[i]) {
                    (px[i], px[j]) = (px[j], px[i]);
                    (wt[i], wt[j]) = (wt[j], wt[i]);
                }
            }
        }
        uint256 run;
        uint256 expected;
        for (uint256 i; i < n; i++) {
            run += wt[i];
            if (run * 2 >= total) {
                expected = px[i];
                break;
            }
        }

        console.log("independently computed:", expected);
        console.log("thaler bootstrap      :", oracle.lastPrice());

        assertGt(expected, 0, "the test itself derived no price");
        assertEq(oracle.lastPrice(), expected, "the oracle must agree with an honest read");
    }

    /// @dev The reference oracle this one was ported from, reported on rather
    ///      than asserted against.
    ///
    ///      An earlier version of this test REQUIRED the two to differ, guarded
    ///      by `if (ours % 1e12 != 0)`. That guard was circular: a regression
    ///      that re-quantised Thaler's output would make `ours % 1e12 == 0` and
    ///      SKIP the very assertion meant to catch it. It was also wrong on its
    ///      own terms — a shift in pool weights can make the weighted median
    ///      select an 18-decimal pool, at which point the reference agrees
    ///      legitimately and a required disagreement fails for no reason.
    ///
    ///      What actually protects against reconciling Thaler back to the live
    ///      value is the test above, which computes the median independently
    ///      and demands equality. That one is not circular, because the
    ///      expected value does not come from the implementation under test.
    ///      So this test asserts only facts about the REFERENCE, and otherwise
    ///      reports, which is all a comparison against a known-wrong oracle can
    ///      honestly do.
    function test_ReportDivergenceFromTheQuantisedReferenceOracle() public view onlyFork {
        uint256 ours = oracle.lastPrice();
        uint256 theirs = ILiveReferenceOracle(REFERENCE_ORACLE).getSpotPrice();

        assertGt(ours, 0, "we derived no price at all from the real pools");
        assertGt(theirs, 0, "the reference returned nothing to compare against");

        console.log("thaler            :", ours);
        console.log("reference (ported):", theirs);

        // The reference's quantisation is REPORTED, NOT ASSERTED. Its 6-decimal
        // pools can only contribute whole multiples of 1e-6 USD, but whether its
        // median LANDS on one of them depends on live reserve weights, which no
        // test controls. Asserting it would put a third party's pool composition
        // on the deployment path: the day an 18-decimal pool outweighs the
        // 6-decimal ones, the reference stops quantising and this test fails
        // having learned nothing about Thaler. Diagnostic only.
        if (theirs % 1e12 == 0) {
            console.log("reference is quantised to 1e-6 USD  : yes");
        } else {
            console.log("reference is quantised to 1e-6 USD  : no - its median landed on an 18-dp pool");
        }

        // Both directions, because they have DIFFERENT DENOMINATORS and quoting
        // one as the other overstates or understates the gap.
        if (ours > theirs) {
            console.log("reference is low by (bps of thaler)  :", ((ours - theirs) * 10_000) / ours);
            console.log(
                "thaler is high by   (bps of reference):", ((ours - theirs) * 10_000) / theirs
            );
        } else if (theirs > ours) {
            console.log("reference is high by (bps of thaler) :", ((theirs - ours) * 10_000) / ours);
        } else {
            console.log("equal - PLS is sitting on a 1e-6 boundary, which is legitimate");
        }
    }

    /// @dev How many of the five actually clear MIN_RESERVE_USD right now. This
    ///      is the real margin of safety, and it is lower than "5 pools" implies.
    function test_ReportRealDepthAndQualifyingPoolCount() public view onlyFork {
        address[5] memory ps = [PAIR_DAI_V1, PAIR_DAI_V2, PAIR_USDC_V1, PAIR_USDC_V2, PAIR_USDT_V1];
        uint256 qualifying;

        for (uint256 i; i < 5; i++) {
            (,,, uint8 dec, bool wplsIs0) = _pairAt(i);
            (uint112 r0, uint112 r1,) = IPair(ps[i]).getReserves();
            uint256 stableReserve = wplsIs0 ? r1 : r0;
            uint256 usd = stableReserve * (10 ** (18 - dec));
            if (usd >= oracle.MIN_RESERVE_USD()) qualifying++;
            console.log("pool", i, "depth USD", usd / 1e18);
        }

        console.log("qualifying pools:", qualifying);
        console.log("MIN_VALID_POOLS :", oracle.MIN_VALID_POOLS());
        assertGe(qualifying, oracle.MIN_VALID_POOLS(), "live depth is below the oracle's own floor");
    }

    // ── The staircase, driven by real reserves ───────────────────────────────

    /// @dev A poke against real pools must produce a sane price, not revert and
    ///      not fall back.
    function test_PokeAgainstRealPoolsProducesASanePrice() public onlyFork {
        uint256 bootstrap = oracle.lastPrice();

        _advance(31 minutes);
        oracle.poke();

        (uint256 price,, bool stale, bool fallbackUsed,,) = oracle.priceWithStatus();
        console.log("after one real poke:", price);
        assertGt(price, 0);
        assertFalse(stale, "a just-poked oracle must not read stale");
        assertFalse(fallbackUsed, "real pools must not need the fallback");
        // Nothing moved on chain, so the TWAP should land on the bootstrap.
        assertApproxEqRel(price, bootstrap, 0.03e18, "a quiet market must not move the price");
    }

    /// @dev Depth-derived capacity computed from real reserves. This is the
    ///      number that decides how much debt the system will permit on day one.
    function test_ReportRealDebtCapacity() public view onlyFork {
        uint256 oracleCap = oracle.maxSafeDebt();
        uint256 effective = vault.effectiveDebtCeiling();
        console.log("oracle depth-derived cap :", oracleCap / 1e18);
        console.log("effective debt ceiling   :", effective / 1e18);
        assertGt(effective, 0, "the system would permit no debt at all");
        assertLe(effective, DEBT_CEILING, "the hard ceiling must still bind");
    }

    // ── A real position, end to end ──────────────────────────────────────────

    /// @dev Open, borrow, repay and close using real PLS at the real price.
    function test_AFullPositionLifecycleAtTheRealPrice() public onlyFork {
        uint256 price = oracle.lastPrice();
        // $1,500 of PLS, so $1,000 of debt sits at the 150% minimum.
        uint256 col = (1500e18 * 1e18) / price;
        vm.deal(alice, col * 2);

        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(900e18, address(0), address(0));

        assertEq(vault.debtOf(alice), 900e18);
        assertGt(vault.collateralRatio(alice), 150, "opened under the minimum");
        console.log("real-price CR (percent):", vault.collateralRatio(alice));

        // And the list tracks it.
        assertEq(sorted.getLast(), alice, "the only borrower is the riskiest");
        assertEq(lens.borrowerCount(), 1);

        // Repay most of it; the rest needs interest that was never minted.
        vm.startPrank(alice);
        thlr.approve(address(vault), type(uint256).max);
        vault.repay(400e18, address(0), address(0));
        vm.stopPrank();
        assertEq(vault.debtOf(alice), 500e18);
    }

    /// @dev A redemption against real collateral, real price and a real sorted
    ///      list — the path that gives the peg its floor.
    function test_RedemptionWorksAtTheRealPrice() public onlyFork {
        uint256 price = oracle.lastPrice();

        // Alice safe, bob thin: bob must be the redemption target.
        uint256 colA = (4000e18 * 1e18) / price;
        uint256 colB = (1600e18 * 1e18) / price;
        vm.deal(alice, colA);
        vm.deal(bob, colB);

        vm.startPrank(alice);
        vault.depositPLS{ value: colA }(address(0), address(0));
        vault.mint(1000e18, address(0), address(0));
        vm.stopPrank();

        vm.startPrank(bob);
        vault.depositPLS{ value: colB }(address(0), address(0));
        vault.mint(1000e18, address(0), address(0));
        vm.stopPrank();

        assertEq(sorted.getLast(), bob, "bob is the thinnest position");

        (uint256 redeemable, address partialTarget,,,) = lens.redemptionPlan(200e18, 10);
        console.log("lens says redeemable:", redeemable);
        assertGt(redeemable, 0, "the lens refuses a redemption the vault would take");

        uint256 balBefore = alice.balance;
        // The token refuses to let any vault burn a balance it was not granted
        // rights over, so a redeemer must approve first. Deliberate, and worth
        // having a fork test prove rather than assume.
        vm.startPrank(alice);
        thlr.approve(address(vault), type(uint256).max);
        vault.redeem(200e18, 10, 10_000, address(0), address(0));
        vm.stopPrank();

        assertGt(alice.balance, balBefore, "the redeemer got no collateral");
        assertEq(vault.debtOf(bob), 800e18, "the redemption did not land on the riskiest vault");
        partialTarget; // silence
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    /// @dev The oracle's generated struct getters, redeclared with `address` in
    ///      place of IUniswapV2Pair. Identical ABI encoding, so this decodes the
    ///      same calldata without dragging the oracle's internal interface in.
    function _pairAt(uint256 i)
        internal
        view
        returns (address pair, uint256 cumulative, uint40 ts, uint8 dec, bool wplsIs0)
    {
        bytes4[5] memory sels = [
            IOraclePairs.pairDAIv1.selector,
            IOraclePairs.pairDAIv2.selector,
            IOraclePairs.pairUSDCv1.selector,
            IOraclePairs.pairUSDCv2.selector,
            IOraclePairs.pairUSDT.selector
        ];
        (bool ok, bytes memory data) = address(oracle).staticcall(abi.encodeWithSelector(sels[i]));
        require(ok, "pair getter reverted");
        return abi.decode(data, (address, uint256, uint40, uint8, bool));
    }
}

interface IOraclePairs {
    function pairDAIv1() external view returns (address, uint256, uint40, uint8, bool);
    function pairDAIv2() external view returns (address, uint256, uint40, uint8, bool);
    function pairUSDCv1() external view returns (address, uint256, uint40, uint8, bool);
    function pairUSDCv2() external view returns (address, uint256, uint40, uint8, bool);
    function pairUSDT() external view returns (address, uint256, uint40, uint8, bool);
}

interface IERC20Dec {
    function decimals() external view returns (uint8);
}
