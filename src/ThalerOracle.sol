// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { VaultLinked } from "./VaultLinked.sol";

interface IUniswapV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function price0CumulativeLast() external view returns (uint256);
    function price1CumulativeLast() external view returns (uint256);
}

/**
 * ╔══════════════════════════════════════════════════════════════════════════╗
 * ║  THALER ORACLE — WPLS/USD from five PulseX pools                         ║
 * ║  Reserve-weighted median · asymmetric staircase · no keeper, by design   ║
 * ╚══════════════════════════════════════════════════════════════════════════╝
 *
 * This oracle exists because PulseChain has no external price feed. There is no
 * Chainlink here, so the price has to be built from the only thing the chain
 * has: its own DEX. Everything below follows from that one constraint.
 *
 * The core is five mechanisms composed so that each covers a failure the others
 * admit: a reserve-weighted median of five pool TWAPs, an asymmetric staircase that
 * admits bad news slowly and good news quickly, a cumulative-drift check that
 * stops many small steps doing what one large step may not, a spot-divergence
 * arm whose liquidation price is hard-clamped to the committed TWAP, and a
 * rolling-minimum liquidity buffer so debt capacity cannot be inflated by
 * flash liquidity.
 *
 * ── THE FIVE PROPERTIES THAT ARE EASIEST TO GET WRONG ─────────────────────
 *
 * 1. TIME-PROPORTIONAL CATCH-UP. A staircase that moves one fixed step per
 *    call, however long a confirmation has been ripe, cannot converge faster
 *    than somebody calls it. Measured in production, that stranded a TWAP 34.7%
 *    above market for ~100 days: every individual step was correct and the
 *    result was still wrong, because correctness per call says nothing about
 *    convergence over time. A single step still
 *    covers STEP_PERIOD; a call that arrives late may consume the periods it
 *    missed, capped at MAX_CATCHUP_STEPS, and `lastStepTime` advances by
 *    exactly the periods consumed so none is ever counted twice. The result is
 *    identical to what a diligent keeper would have produced, which is the
 *    point — it removes the penalty for sparse calling without widening what
 *    any single confirmed move is allowed to do.
 *
 * 2. NO MAGIC SENTINEL. Reading `lastPrice == 1e18` as "not yet initialised"
 *    skips the entire staircase the moment the price is genuinely $1, which is
 *    a perfectly legal price. An explicit `bootstrapped` flag carries that
 *    state instead, so no price can ever be mistaken for an absence of one.
 *
 * 3. THE STALE FALLBACK IS CLAMPED. Serving a raw, unclamped spot median once
 *    the TWAP is 24h old, while the vault stays operational up to the 7-day
 *    death threshold, opens a window in which a suppressed spot reaches logic
 *    that assumed a manipulation-bounded price. The fallback
 *    is now clamped exactly like `getLiquidationPrice`, and `priceWithStatus()`
 *    reports staleness and fallback explicitly so a vault can refuse rather
 *    than guess.
 *
 * 4. MISSING HISTORY IS NOT PERMISSIVE. A drift check that returns "no drift"
 *    when the rolling buffer lacks history makes a freshly deployed oracle its
 *    own most permissive version — weakest exactly when it is least proven.
 *    It falls back to the
 *    `lastPrice` anchor, so a thin buffer costs nothing and grants nothing.
 *
 * 5. THE VAULT CAN BE REPOINTED during the bootstrap window, on the same terms
 *    as the token. See VaultLinked. If only the token were repointable the
 *    window would be useless, since a vault the oracle will not serve is not a
 *    working vault.
 *
 * ── WHY THESE FIVE POOLS ──────────────────────────────────────────────────
 *
 * Measured on PulseChain 2026-12-19. Every WPLS/stable pair on both PulseX
 * factories, by stable-side depth:
 *
 *     PulseX v1 WPLS/USDC   $318,995      <- in the median
 *     PulseX v1 WPLS/DAI    $317,355      <- in the median
 *     PulseX v1 WPLS/USDT   $221,392      <- in the median
 *     PulseX v2 WPLS/DAI    $ 30,606      <- in the median
 *     PulseX v2 WPLS/USDC   $  9,932      <- below MIN_RESERVE_USD
 *     PulseX v2 WPLS/USDT   $  1,195      <- not wired; hopeless
 *
 * So these five ARE the venue. There is nothing better to point at: 9mm's v2
 * WPLS/stable pairs hold single-digit dollars and have been untouched for over
 * a year, its v3 WPLS/DAI holds $752, and the only other deep "stable" pair on
 * PulseX is WPLS/USDL — Liberty Lend's own CDP synthetic, whose peg is itself
 * maintained against PLS. Pricing PLS through it would be circular and would
 * hand a competitor's solvency a vote in this protocol's liquidations.
 *
 * Two consequences worth stating plainly rather than discovering later:
 *
 *   - MIN_VALID_POOLS is 3, and the achievable maximum today is 4, not 5.
 *     ONE v2 slot is below the depth floor, not two: PulseX v2 WPLS/USDC at
 *     $9,932, as the table above says. PulseX v2 WPLS/DAI at $30,606 passes
 *     and IS counted -- the four in the median are the three v1 pools plus
 *     DAI v2.
 *
 *     An earlier revision of this comment said "the two v2 slots sit below the
 *     depth floor and contribute nothing", which contradicts the table four
 *     lines above it. The arithmetic it fed into was right; the reason given
 *     was not, and the distinction changes which pool is which:
 *
 *       - USDC v2 is the cheap fix. It sits roughly $50 under the floor, so a
 *         small top-up turns 4 into 5 and the margin above quorum from one
 *         pool into two.
 *       - DAI v2 is NOT a free option in reserve. It is load-bearing today at
 *         about 3x the floor, and it is the thinnest thing holding the count
 *         at 4. If it drains, the median drops to exactly MIN_VALID_POOLS with
 *         no margin at all.
 *
 *     So the margin above the minimum is one pool, and the pool most likely to
 *     remove it is one that the old wording described as contributing nothing.
 *
 *   - DAI, USDC and USDT here are all "... from Ethereum" bridge copies with no
 *     issuer and no redemption on this chain. They are not three independent
 *     dollar opinions; they are one bridge's opinion, three times. A common
 *     depeg moves all three together and the median cannot see it. That is not
 *     fixable with the liquidity that exists — it is the accepted cost of
 *     denominating in dollars on PulseChain, and the vault should size its
 *     collateral ratios knowing it.
 *
 * MAX_TWAP_PAIR_AGE = 900s, raised from 300s after measuring what 300s cost.
 *
 * An earlier revision left it at 300s on this reasoning: `cumulative += spot *
 * delta` extrapolates the untraded tail at the current spot, so the cutoff is
 * "the share of a poke interval that is instantaneous rather than
 * time-weighted — 300s of 1800s is one sixth, 900s would be one half".
 *
 * BOTH HALVES OF THAT ARE WRONG, and the second is the important one.
 *
 *   - The denominator is not the poke interval. The TWAP window is
 *     `now - oracleTimestampLast`: the time since THIS ORACLE last read THIS
 *     pair, which bottoms out at MIN_TWAP_INTERVAL = 60s. A pool that has not
 *     traded inside the window contributes pure extrapolated spot no matter
 *     what the cutoff is, because the whole window is tail. The fraction never
 *     behaves the way that sentence assumes.
 *
 *   - It cannot deter a manipulator, because manipulating a pool means TRADING
 *     it, and trading it sets `blockTimestampLast` to now. An attacker's pool
 *     is always maximally fresh. This cutoff excludes only the pools nobody is
 *     attacking. What actually resists manipulation is MIN_RESERVE_USD, the
 *     reserve-weighted median over MIN_VALID_POOLS, the staircase, the
 *     cumulative-drift check, and `_conservativePrice`'s minimum — none of
 *     which this parameter touches.
 *
 * What the cutoff really bounds is the AGE of the last executed price a quiet
 * pool contributes. That is a lag bound, and the failure it was causing was
 * worse than the lag it prevents: with no quorum `_updateIfValid` returns
 * early, so the staircase does not step AT ALL and the committed price lags
 * without bound until quorum returns.
 *
 * Measured on live PulseChain, 60-block windows, >=3 pools passing depth AND
 * freshness:
 *
 *      300s   42-52%   quorum, gaps of 7-10 minutes
 *      600s   100%     (the three deep pools are all 100% here)
 *      900s   100%     (adds USDT v1 at ~18%)
 *     1800s   100%
 *
 * 600s is the smallest value that reaches full availability on the three deep
 * pools alone. 900s is that with 50% margin for quieter periods than the ones
 * sampled, while keeping the admitted staleness well inside MAX_MEDIAN_AGE.
 * The layering is deliberate: pair freshness 15 min < median freshness 1 h <
 * oracle dead 7 days.
 *
 * ── WHO CALLS `poke()` ─────────────────────────────────────────
 *
 * Nobody in particular, by design. There is no privileged keeper and no funded
 * bot, and this is a decision rather than an omission. Three properties make it
 * hold, and each is load-bearing:
 *
 *   1. SPARSE CALLING DEFERS MOVEMENT, IT DOES NOT DESTROY IT. A call applies
 *      up to MAX_CATCHUP_STEPS — twelve — MATURED step periods at once, and
 *      then advances `lastStepTime` by EXACTLY the periods it consumed. The
 *      periods it could not consume are therefore still owed, and the next
 *      call takes them. Nothing is forfeited. An earlier version of this
 *      comment said unconsumed periods were "forfeited", which contradicts the
 *      `lastStepTime` arithmetic three screens below; it was wrong.
 *
 *      So the committed price is a function of ELAPSED TIME and the target,
 *      not of how often anyone called — provided the target holds still. Two
 *      honest qualifications on that "provided":
 *
 *        - A single call cannot apply more than twelve steps, so draining a
 *          long backlog takes several calls, spread over blocks.
 *        - Call frequency does change WHICH prices get observed: when the TWAP
 *          window is read, when a confirmation starts, and whether a target is
 *          superseded or recovers before it is ever reached. Equivalence is a
 *          statement about the staircase, not about the whole oracle.
 *
 *      What matters operationally: twelve matured steps per call. Do not read
 *      that as "twelve steps are available the instant a confirmation
 *      ripens" — at the ripening moment exactly ONE period has matured. See
 *      the table in `_stepTowardTarget`.
 *
 *      This is the property a fixed-step staircase lacks entirely, and lacking
 *      it is what stranded a production TWAP 34.7% above market for a hundred
 *      days: there the error was permanent rather than merely deferred.
 *
 *   2. THE PEOPLE WHO NEED A FRESH PRICE CAN PRODUCE ONE. `poke()` is
 *      permissionless and costs one transaction. Everybody who is hurt by a
 *      stale price is also able to fix it, and is paid to: a borrower cannot
 *      mint against a stale oracle, and a liquidator earns the bonus only after
 *      the staircase has walked down to where the position is underwater. The
 *      vault's own price call advances this contract too, so ordinary minting
 *      is itself a poke. The quiet periods are the periods in which nothing
 *      depends on the answer.
 *
 *   3. NO SINGLE POKE IS DANGEROUS. A poke refreshes the freshness clock, and
 *      the obvious worry is that it re-enables minting at a committed price the
 *      staircase has not yet walked down to. It cannot: the same call that
 *      refreshes the clock also publishes `pendingTarget()`, and the vault
 *      mints at the MINIMUM of the committed price and that target. A poke
 *      arriving into a crash lowers the borrowing price immediately and raises
 *      the liquidation price only as slowly as the staircase allows, which is
 *      the asymmetry the whole design is built on.
 *
 * What a quiet day does cost is samples. The liquidity ring is fed only by
 * `poke()` and by the vault's price call, so a day with neither empties the
 * 24h window. So the rolling liquidity minimum ignores sample age entirely and
 * takes the minimum over every sample the ring holds — see
 * `_minLiquiditySampled`. Eviction is driven by observations rather than by the
 * clock, which is the only version of that buffer the first caller back cannot
 * walk past with liquidity they flash in themselves.
 *
 * This contract holds no funds and has no payable path. If paying for pokes
 * ever turns out to be necessary, it belongs in a separate, replaceable
 * contract: `poke()` is permissionless, so an incentive wrapper needs no
 * authority here and cannot put this price at risk.
 */
contract ThalerOracle is VaultLinked {
    string public constant VERSION = "ThalerOracle_v1";

    // ── Pairs ────────────────────────────────────────────────────────────────
    struct PairData {
        IUniswapV2Pair pair;
        uint256 priceCumulativeLast;
        uint40 oracleTimestampLast;
        uint8 stableDecimals;
        bool wplsIsToken0;
    }

    struct PendingPriceUpdate {
        uint256 targetPrice;
        uint256 firstSeenTime;
        /// @dev Zero until the first step is taken, then advanced by exactly the
        ///      periods consumed, so catch-up can never double-count a period.
        uint256 lastStepTime;
        bool isActive;
    }

    struct RollingSample {
        uint256 price;
        uint40 ts;
    }

    struct LiquiditySample {
        uint256 depth;
        uint40 ts;
    }

    PairData public pairDAIv1;
    PairData public pairDAIv2;
    PairData public pairUSDCv1;
    PairData public pairUSDCv2;
    PairData public pairUSDT;

    address public immutable wpls;

    // ── Price state ──────────────────────────────────────────────────────────
    uint256 public lastPrice;

    /// @notice When the COMMITTED price last changed. This is the honest age of
    ///         the number itself, and it deliberately does not move while the
    ///         staircase is holding a price back.
    uint256 public lastUpdateTimestamp;

    /// @notice When a valid pool median was last successfully read. This is the
    ///         liveness signal — "is anybody feeding me?" — and it is NOT the
    ///         same question as "how old is this price?".
    ///
    ///         Conflating the two is a load-bearing mistake: a
    ///         confirmation holds `lastUpdateTimestamp` still for up to
    ///         CONFIRM_TIME_DOWN (4 hours) by design, so a perfectly maintained
    ///         oracle reported an hour-old price on every move past the 3%
    ///         recovery band — exactly the moves it exists to handle. Any gate
    ///         built on price age - a one-hour `isUXSafe()`, say - therefore
    ///         shuts minting off for four hours whenever collateral actually
    ///         falls, which is the worst possible time to shut it off.
    uint256 public lastMedianTime;

    uint256 public lastPokeTime;
    PendingPriceUpdate public pendingUpdate;

    /// @notice When the current unbroken run of disagreement with the market
    ///         began. Survives the confirmation restarts inside that run, and
    ///         is cleared only when the oracle actually commits to the market
    ///         price — by an instant move, a recovery, or the staircase
    ///         arriving at its target — or when the market crosses back
    ///         through the committed price. Zero means "not disagreeing".
    uint256 public confirmationEpochStart;

    /// @notice False until a real median has been committed. Carries this state
    ///         explicitly so no legal price can be read as an absence of one.
    bool public bootstrapped;

    /// @notice True once the oracle has served a price to its vault. Until then a
    ///         relink can harm nobody, because no position was ever priced by it.
    bool public hasServedVault;

    uint256 public spotWarningStart;

    // ── Ring buffers ─────────────────────────────────────────────────────────
    uint8 public constant ROLLING_BUF_SIZE = 8;
    RollingSample[ROLLING_BUF_SIZE] public rollingBuf;
    uint8 public rollingHead;
    uint8 public rollingCount;

    uint8 public constant LIQUIDITY_BUF_SIZE = 8;
    LiquiditySample[LIQUIDITY_BUF_SIZE] public liquidityBuf;
    uint8 public liquidityHead;
    uint8 public liquidityCount;

    // ── Constants ────────────────────────────────────────────────────────────
    uint256 public constant PRECISION = 1e18;
    uint256 public constant MIN_RESERVE_USD = 10_000 * 1e18;
    /// @notice How stale a PAIR's last trade may be and still count toward the
    ///         TWAP median. See the header for why this is 900 and not 300.
    uint256 public constant MAX_TWAP_PAIR_AGE = 15 minutes;

    /// @dev Retained at 300s because it governs `isHealthy()` only — a view on
    ///      how recently THIS ORACLE committed a price, which is a different
    ///      quantity from how recently a pair traded. Not used to gate TWAP
    ///      inclusion any more; `MAX_TWAP_PAIR_AGE` does that.
    uint256 public constant MAX_PRICE_AGE = 300;
    uint256 public constant MIN_TWAP_INTERVAL = 60;
    uint256 public constant CONFIRM_TIME_DOWN = 4 hours;
    uint256 public constant CONFIRM_TIME_UP = 30 minutes;
    uint256 public constant STEP_SIZE_DOWN_BPS = 300;
    uint256 public constant STEP_SIZE_UP_BPS = 1000;
    uint256 public constant INSTANT_UPDATE_DOWN_BPS = 100;
    uint256 public constant INSTANT_UPDATE_UP_BPS = 500;
    uint256 public constant RECOVERY_BPS = 300;
    uint256 public constant TARGET_SHIFT_BPS = 300;
    uint256 public constant MIN_POKE_INTERVAL = 30 minutes;

    /// @notice Outer bound on how long the oracle may refuse to converge.
    ///         Below it, `_processPendingUpdate` applies the strict rule:
    ///         any material shift in the target restarts the confirmation, so
    ///         the committed price never chases a market that is still moving.
    ///         Past it, the staircase is allowed to run against an unsettled
    ///         market. See the comment at the backstop for why an unbounded
    ///         version selects for quiet prices rather than honest ones.
    uint256 public constant MAX_CONFIRMATION_FREEZE = 12 hours;
    uint8 public constant MIN_VALID_POOLS = 3;
    uint256 public constant SPOT_WARNING_BPS = 500;
    uint256 public constant SPOT_CONFIRM_TIME = 90 minutes;
    uint256 public constant MAX_SPOT_DEVIATION_BPS = 1500;
    /// @notice How many multiples of observed stable depth may exist as debt.
    ///         Set once at deployment and immutable thereafter.
    ///
    /// @dev    WHY THIS IS A CONSTRUCTOR ARGUMENT AND NOT A CONSTANT.
    ///
    ///         It was `= 5`, chosen before any measurement existed, and
    ///         permanent for the deployment that inherited it. That is the one
    ///         shape of mistake this protocol has already paid for once: a
    ///         figure that cannot be known before launch, welded in at compile
    ///         time, with redeploy-everything as the only remedy.
    ///
    ///         This is NOT a growth limit and should not be read as one.
    ///         `maxSafeDebt()` multiplies it by the live rolling minimum of
    ///         real pool depth, so capacity rises on its own as PulseChain
    ///         liquidity rises - no redeploy, no governance, no action. What it
    ///         bounds is the ratio between the two, and that ratio is what
    ///         keeps the spot-divergence arm from paying for itself: pushing
    ///         spot 15% under the TWAP across three pools for SPOT_CONFIRM_TIME
    ///         makes every vault between LIQUIDATION_RATIO and about 129%
    ///         liquidatable at a 2-5% bonus. The profit from that scales with
    ///         total system debt; the cost scales with pool depth. Debt is
    ///         therefore tied to depth, and this is the knot.
    uint256 public immutable SAFE_CAPACITY_MULTIPLIER;

    /// @notice Ceiling on the above, enforced at construction.
    ///
    /// @dev    A deploy-time parameter with no bound is not a parameter, it is
    ///         a way of removing the check while appearing to keep it. At
    ///         today's measured depth of roughly $888k this permits about $88M
    ///         of debt, which is far beyond anything PulseChain's stable pools
    ///         plausibly support in the near term and still a real limit rather
    ///         than a formality. Chosen by the author of this contract, not by
    ///         measurement - it is a bound on a judgement, so it only has to be
    ///         generous enough not to bind on an honest deployment.
    uint256 public constant MAX_CAPACITY_MULTIPLIER = 100;
    uint256 public constant STALE_FALLBACK_AFTER = 24 hours;
    uint256 public constant STAIRCASE_WINDOW = 30 minutes;
    uint256 public constant ROLLING_SAMPLE_INTERVAL = STAIRCASE_WINDOW / ROLLING_BUF_SIZE;
    uint256 public constant LIQUIDITY_WINDOW = 24 hours;
    uint256 public constant LIQUIDITY_SAMPLE_INTERVAL = LIQUIDITY_WINDOW / LIQUIDITY_BUF_SIZE;

    /// @notice NEW: one staircase step covers this much elapsed ripeness. Equal
    ///         to the poke cooldown, so catch-up reproduces exactly what a
    ///         keeper calling every interval would have produced.
    uint256 public constant STEP_PERIOD = MIN_POKE_INTERVAL;

    /// @notice NEW: most periods one call may consume. Bounds both gas and how
    ///         far a single transaction can move the committed price.
    uint256 public constant MAX_CATCHUP_STEPS = 12;

    event PriceUpdated(uint256 price, uint256 timestamp, bool stepped);
    event ConfirmationStarted(uint256 target, uint256 firstSeen, bool isDown);
    event ConfirmationCancelled(uint8 reason);
    event ConfirmationForced(uint256 target, uint256 epochStart, bool isDown);
    event SteppedTowardTarget(uint256 from, uint256 to, uint256 periodsConsumed);
    event SpotWarningTriggered(uint256 spot, uint256 twap, uint256 at);
    event SpotWarningCleared(uint256 spot, uint256 twap);

    error InvalidPair();
    error PairMissingWPLS();
    error NoValidPrice();
    error InvalidCapacityMultiplier();

    constructor(
        address _pairDAIv1,
        address _pairDAIv2,
        address _pairUSDCv1,
        address _pairUSDCv2,
        address _pairUSDT,
        address _wpls,
        uint256 _safeCapacityMultiplier
    ) VaultLinked() {
        if (
            _pairDAIv1 == address(0) || _pairDAIv2 == address(0) || _pairUSDCv1 == address(0)
                || _pairUSDCv2 == address(0) || _pairUSDT == address(0) || _wpls == address(0)
        ) revert InvalidPair();
        if (_safeCapacityMultiplier == 0 || _safeCapacityMultiplier > MAX_CAPACITY_MULTIPLIER) {
            revert InvalidCapacityMultiplier();
        }

        SAFE_CAPACITY_MULTIPLIER = _safeCapacityMultiplier;
        wpls = _wpls;
        pairDAIv1 = _initPair(_pairDAIv1, _wpls);
        pairDAIv2 = _initPair(_pairDAIv2, _wpls);
        pairUSDCv1 = _initPair(_pairUSDCv1, _wpls);
        pairUSDCv2 = _initPair(_pairUSDCv2, _wpls);
        pairUSDT = _initPair(_pairUSDT, _wpls);

        (uint256 initial,) = _spotMedian();
        if (initial > 0) {
            lastPrice = initial;
            bootstrapped = true;
            _pushRollingSample(initial);
            emit PriceUpdated(initial, block.timestamp, false);
        }
        lastUpdateTimestamp = block.timestamp;
        lastMedianTime = block.timestamp;
        lastPokeTime = block.timestamp;
        _pushLiquiditySample(_sumValidReserves());
    }

    function _initPair(address pairAddr, address _wpls) internal view returns (PairData memory d) {
        IUniswapV2Pair p = IUniswapV2Pair(pairAddr);
        bool wplsIs0 = p.token0() == _wpls;
        if (!wplsIs0 && p.token1() != _wpls) revert PairMissingWPLS();
        address stable = wplsIs0 ? p.token1() : p.token0();

        // ── THE BASELINE MUST DESCRIBE THE SAME INSTANT AS ITS TIMESTAMP ────
        //
        // `price0CumulativeLast` is accurate as of the pair's OWN last
        // `_update`, not as of now: a pool nobody has traded in six hours
        // reports a value six hours behind. Storing it beside
        // `block.timestamp` makes the first TWAP divide a numerator spanning
        // [pairLastUpdate, now] by a denominator spanning [deploy, now], and a
        // price that never moved once comes back inflated by the ratio between
        // them — measured at 180x for a six-hour quiet period before
        // deployment, and inflated UPWARD, which is the direction that
        // overstates collateral.
        //
        // MAX_TWAP_PAIR_AGE does not save it. Excluding pools whose last trade
        // is older than the cutoff only means the pool must have traded
        // recently to count — which is exactly the trade that flushes the
        // whole stale interval into a short measuring window.
        //
        // `_tryTWAP` already carries this counterfactual forward on every
        // read. The constructor has to start from the same place or the very
        // first average is wrong. See test/OracleInitBias.t.sol.
        (uint112 r0, uint112 r1, uint32 tsPair) = p.getReserves();
        uint256 cumulative = wplsIs0 ? p.price0CumulativeLast() : p.price1CumulativeLast();
        unchecked {
            uint32 delta = uint32(block.timestamp) - tsPair;
            if (delta > 0 && r0 != 0 && r1 != 0) {
                uint256 spot = wplsIs0 ? (uint256(r1) << 112) / r0 : (uint256(r0) << 112) / r1;
                cumulative += spot * delta;
            }
        }

        d = PairData({
            pair: p,
            priceCumulativeLast: cumulative,
            oracleTimestampLast: uint40(block.timestamp),
            stableDecimals: _getDecimals(stable),
            wplsIsToken0: wplsIs0
        });
    }

    /// @inheritdoc VaultLinked
    /// @dev Free until the oracle has priced anything for its vault.
    function _relinkIsFree() internal view override returns (bool) {
        return !hasServedVault;
    }

    // ── External interface ───────────────────────────────────────────────────

    /// @notice Advance state and return the conservative price. Vault only.
    function getPriceWithTimestamp() external onlyVault returns (uint256 price, uint256 timestamp) {
        hasServedVault = true;
        (price, timestamp) = _updateIfNeeded();
        _updateSpotWarning(lastPrice);
        _pushLiquiditySample(_sumValidReserves());
        if (price == 0) revert NoValidPrice();
    }

    /// @notice Conservative price without advancing state.
    /// @dev    The stale fallback is CLAMPED, never a raw spot median.
    function peekPriceView() external view returns (uint256 price, uint256 timestamp) {
        (price, timestamp,,) = _peek();
    }

    /// @notice Everything a caller needs to decide whether to trust this price.
    ///
    /// @dev A vault must gate on `medianAge`, never on `block.timestamp -
    ///      timestamp`. The second is large precisely when the staircase is
    ///      protecting the protocol, so gating on it turns the protocol off
    ///      during every real move. `holding` says so explicitly.
    ///
    /// @return price        the conservative price
    /// @return timestamp    when the committed price was established
    /// @return stale        no median has been read in STALE_FALLBACK_AFTER —
    ///                      the oracle is unmaintained, not merely lagging
    /// @return fallbackUsed price came from the clamped spot fallback
    /// @return medianAgeSeconds seconds since a valid pool median was last read
    /// @return holding      a confirmation is pending, so the committed price
    ///                      is deliberately behind the pools
    function priceWithStatus()
        external
        view
        returns (
            uint256 price,
            uint256 timestamp,
            bool stale,
            bool fallbackUsed,
            uint256 medianAgeSeconds,
            bool holding
        )
    {
        (price, timestamp, stale, fallbackUsed) = _peek();
        medianAgeSeconds = block.timestamp - lastMedianTime;
        holding = pendingUpdate.isActive;
    }

    /// @notice Seconds since a valid pool median was last read. The number a
    ///         vault's freshness gate belongs on.
    /// @notice The price a live confirmation is holding out for, or zero when
    ///         none is. Exposed so a consumer can be CONSERVATIVE against an
    ///         unconfirmed move without the oracle itself committing to it:
    ///         taking `min(lastPrice, pendingTarget)` is safe in both
    ///         directions, because manipulation of this value can only ever
    ///         make the consumer value collateral LOWER, never higher.
    ///
    ///         Deliberately NOT used for redemption payouts, where a lower
    ///         price pays out MORE collateral and an unconfirmed target would
    ///         hand a manipulator an instant payoff with no staircase to wait
    ///         through. Redemptions price off the committed value only.
    function pendingTarget() external view returns (uint256) {
        return pendingUpdate.isActive ? pendingUpdate.targetPrice : 0;
    }

    function medianAge() external view returns (uint256) {
        return block.timestamp - lastMedianTime;
    }

    function _peek() internal view returns (uint256, uint256, bool, bool) {
        // Keyed on the MEDIAN clock, not the price clock. A held price is not a
        // stale one, and falling back to spot because the staircase is working
        // as designed would discard the very protection being applied.
        bool stale = block.timestamp - lastMedianTime > STALE_FALLBACK_AFTER;
        if (!stale) return (lastPrice, lastUpdateTimestamp, false, false);

        (uint256 spot,) = _spotMedian();
        if (spot == 0 || lastPrice == 0) return (lastPrice, lastUpdateTimestamp, true, false);
        return (_clampToLastPrice(spot), block.timestamp, true, true);
    }

    /// @notice Raw five-pool spot median. Unclamped by definition — use
    ///         `getLiquidationPrice` for anything that moves value.
    function getSpotPrice() external view returns (uint256 price) {
        (price,) = _spotMedian();
    }

    /// @notice Price for liquidation eligibility and rewards. When the spot arm
    ///         is active, the spot median hard-clamped to the committed TWAP,
    ///         bounding manipulation profit however far spot is pushed.
    function getLiquidationPrice() external view returns (uint256 price, bool isSpot) {
        if (spotWarningStart != 0 && block.timestamp - spotWarningStart >= SPOT_CONFIRM_TIME) {
            (uint256 spot,) = _spotMedian();
            if (spot > 0 && lastPrice > 0) return (_clampToLastPrice(spot), true);
        }
        return (lastPrice, false);
    }

    function _clampToLastPrice(uint256 p) internal view returns (uint256) {
        uint256 lower = (lastPrice * (10_000 - MAX_SPOT_DEVIATION_BPS)) / 10_000;
        uint256 upper = (lastPrice * (10_000 + MAX_SPOT_DEVIATION_BPS)) / 10_000;
        if (p < lower) return lower;
        if (p > upper) return upper;
        return p;
    }

    function isSpotLiquidationEnabled() external view returns (bool) {
        if (spotWarningStart == 0) return false;
        return block.timestamp - spotWarningStart >= SPOT_CONFIRM_TIME;
    }

    function spotWarningElapsed() external view returns (uint256) {
        if (spotWarningStart == 0) return 0;
        return block.timestamp - spotWarningStart;
    }

    function isStale(uint256 threshold) external view returns (bool) {
        return block.timestamp - lastUpdateTimestamp > threshold;
    }

    function isHealthy() external view returns (bool) {
        return (block.timestamp - lastUpdateTimestamp) < (MAX_PRICE_AGE * 2);
    }

    /// @notice Debt capacity from real depth: min(current, rolling 24h minimum)
    ///         of every valid pool's stable reserve, times the multiplier.
    function maxSafeDebt() external view returns (uint256) {
        uint256 current = _sumValidReserves();
        (uint256 windowMin, bool found) = _minLiquiditySampled();
        uint256 depth = (found && windowMin < current) ? windowMin : current;
        return depth * SAFE_CAPACITY_MULTIPLIER;
    }

    // ── Poke ─────────────────────────────────────────────────────────────────

    /// @notice Permissionless state advance, rate-limited to MIN_POKE_INTERVAL.
    function poke() external {
        if (block.timestamp < lastPokeTime + MIN_POKE_INTERVAL) revert PokeCooldown();
        lastPokeTime = block.timestamp;
        _updateIfValid();
        _updateSpotWarning(lastPrice);
        _pushLiquiditySample(_sumValidReserves());
    }

    error PokeCooldown();

    function canPoke() external view returns (bool) {
        return block.timestamp >= lastPokeTime + MIN_POKE_INTERVAL;
    }

    function timeUntilNextPoke() external view returns (uint256) {
        if (block.timestamp >= lastPokeTime + MIN_POKE_INTERVAL) return 0;
        return (lastPokeTime + MIN_POKE_INTERVAL) - block.timestamp;
    }

    /// @notice How many catch-up periods a call right now would consume, and how
    ///         many remain after it. Lets a keeper see it is behind.
    function pendingCatchup() external view returns (uint256 available, uint256 capped) {
        if (!pendingUpdate.isActive) return (0, 0);
        uint256 base = _stepBase();
        if (block.timestamp < base) return (0, 0);
        available = ((block.timestamp - base) / STEP_PERIOD) + 1;
        capped = available > MAX_CATCHUP_STEPS ? MAX_CATCHUP_STEPS : available;
    }

    // ── Spot warning ─────────────────────────────────────────────────────────

    function _updateSpotWarning(uint256 twapPrice) internal {
        if (twapPrice == 0) return;
        (uint256 spot,) = _spotMedian();
        if (spot == 0) return;

        uint256 threshold = (twapPrice * (10_000 - SPOT_WARNING_BPS)) / 10_000;
        if (spot < threshold) {
            if (spotWarningStart == 0) {
                spotWarningStart = block.timestamp;
                emit SpotWarningTriggered(spot, twapPrice, block.timestamp);
            }
        } else if (spotWarningStart != 0) {
            spotWarningStart = 0;
            emit SpotWarningCleared(spot, twapPrice);
        }
    }

    // ── Staircase ────────────────────────────────────────────────────────────

    function _updateIfNeeded() internal returns (uint256, uint256) {
        if (block.timestamp - lastUpdateTimestamp > MIN_TWAP_INTERVAL) return _updateIfValid();
        return (lastPrice, lastUpdateTimestamp);
    }

    function _updateIfValid() internal returns (uint256, uint256) {
        uint256 newPrice = _getMedianPrice();
        if (newPrice == 0) return (lastPrice, lastUpdateTimestamp);

        // A median was read. The oracle is being fed, whatever the staircase
        // then decides to do with the number.
        lastMedianTime = block.timestamp;

        // First real median ever seen: commit it directly. Gated on an explicit
        // flag, never on the value of lastPrice.
        if (!bootstrapped) {
            bootstrapped = true;
            _setLastPrice(newPrice);
            emit PriceUpdated(newPrice, block.timestamp, false);
            return (newPrice, block.timestamp);
        }
        return _processPriceUpdate(newPrice);
    }

    function _processPriceUpdate(uint256 newPrice) internal returns (uint256, uint256) {
        uint256 diff = newPrice > lastPrice ? newPrice - lastPrice : lastPrice - newPrice;
        uint256 divergenceBps = (diff * 10_000) / lastPrice;
        bool isDown = newPrice < lastPrice;

        uint256 instantThreshold = isDown ? INSTANT_UPDATE_DOWN_BPS : INSTANT_UPDATE_UP_BPS;
        uint256 cumulativeDriftBps = _cumulativeDriftBps(newPrice);

        if (divergenceBps <= instantThreshold && cumulativeDriftBps <= instantThreshold) {
            if (pendingUpdate.isActive) {
                delete pendingUpdate;
                confirmationEpochStart = 0;
                emit ConfirmationCancelled(0);
            }
            _setLastPrice(newPrice);
            emit PriceUpdated(newPrice, block.timestamp, false);
            return (newPrice, block.timestamp);
        }

        if (!pendingUpdate.isActive) return _startConfirmation(newPrice, isDown);
        return _processPendingUpdate(newPrice, divergenceBps, isDown);
    }

    function _startConfirmation(uint256 newPrice, bool isDown) internal returns (uint256, uint256) {
        // Only the FIRST confirmation of a run opens the epoch; the restarts
        // that follow deliberately inherit it, which is what bounds them.
        if (confirmationEpochStart == 0) confirmationEpochStart = block.timestamp;
        pendingUpdate = PendingPriceUpdate({
            targetPrice: newPrice,
            firstSeenTime: block.timestamp,
            lastStepTime: 0,
            isActive: true
        });
        emit ConfirmationStarted(newPrice, block.timestamp, isDown);
        return (lastPrice, lastUpdateTimestamp);
    }

    function _processPendingUpdate(uint256 newPrice, uint256 divergenceBps, bool isDown)
        internal
        returns (uint256, uint256)
    {
        uint256 pendingDiff = newPrice > pendingUpdate.targetPrice
            ? newPrice - pendingUpdate.targetPrice
            : pendingUpdate.targetPrice - newPrice;
        uint256 pendingDivergenceBps = (pendingDiff * 10_000) / pendingUpdate.targetPrice;

        // Checked FIRST, before any retarget. A price that has come back to
        // within RECOVERY_BPS of the committed value is a reversal. Testing
        // the target shift ahead of this is the natural ordering and the wrong
        // one: a price that had returned home would open a fresh confirmation
        // instead of simply being accepted.
        if (divergenceBps <= RECOVERY_BPS) {
            delete pendingUpdate;
            confirmationEpochStart = 0;
            emit ConfirmationCancelled(0);
            _setLastPrice(newPrice);
            emit PriceUpdated(newPrice, block.timestamp, false);
            return (newPrice, block.timestamp);
        }

        if (pendingDivergenceBps > TARGET_SHIFT_BPS) {
            bool pendingIsDown = pendingUpdate.targetPrice < lastPrice;
            bool stillSameSide = pendingIsDown ? newPrice < lastPrice : newPrice > lastPrice;

            if (!stillSameSide) {
                // A genuine change of direction: the market has crossed back
                // through the committed price, so the disagreement this epoch
                // was about is over. Reset the backstop and start clean.
                confirmationEpochStart = 0;
                emit ConfirmationCancelled(1);
                return _startConfirmation(newPrice, isDown);
            }

            if (block.timestamp - confirmationEpochStart >= MAX_CONFIRMATION_FREEZE) {
                // ── THE BACKSTOP ────────────────────────────────────────────
                // "Do not chase a moving target" is the right instinct and it
                // is kept verbatim in the `else` below. But as an
                // UNCONDITIONAL rule it has a fatal property: it keys off
                // whether the price is SETTLED, and a manipulator pinning the
                // pools produces the steadiest series that can exist, while an
                // honest crash produces a moving one. So the rule admits the
                // attacker it was written to stop and rejects the market it
                // was written to track. A fall faster than TARGET_SHIFT_BPS
                // per poke restarts the clock on every poke and the committed
                // price never moves AT ALL, for as long as the fall lasts.
                //
                // The bound fixes the direction of that selectivity without
                // giving up the stickiness. Below MAX_CONFIRMATION_FREEZE the
                // strict rule applies unchanged. Past it, the oracle stops waiting
                // for a settlement that is not coming and lets the staircase
                // run — still only STEP_SIZE_DOWN_BPS per STEP_PERIOD.
                //
                // This makes nothing cheaper to manipulate. A pin still costs
                // CONFIRM_TIME_DOWN plus the staircase, unchanged; a drag now
                // costs MAX_CONFIRMATION_FREEZE plus the staircase, which is
                // LONGER than the unconditional rule demands. The only behaviour removed
                // is the one where the oracle never converges.
                pendingUpdate.targetPrice = newPrice;
                if (pendingUpdate.lastStepTime == 0) {
                    // Treat the confirmation as ripe as of one period ago, so
                    // exactly one step is available now and the rate limit is
                    // untouched. Guarded for chains/tests whose clock is small.
                    pendingUpdate.lastStepTime =
                        block.timestamp > STEP_PERIOD ? block.timestamp - STEP_PERIOD : 1;
                }
                emit ConfirmationForced(newPrice, confirmationEpochStart, pendingIsDown);
            } else {
                // The strict rule: the target moved materially, so the
                // market has not settled. Do not chase it — start over.
                emit ConfirmationCancelled(1);
                return _startConfirmation(newPrice, isDown);
            }
        }

        if (block.timestamp < _stepBase()) return (lastPrice, lastUpdateTimestamp);
        return _stepTowardTarget();
    }

    /// @dev The time from which unconsumed step periods are counted: the moment
    ///      the confirmation ripened, then advanced by each consumed period.
    function _stepBase() internal view returns (uint256) {
        if (pendingUpdate.lastStepTime != 0) return pendingUpdate.lastStepTime;
        bool targetIsDown = pendingUpdate.targetPrice < lastPrice;
        return pendingUpdate.firstSeenTime + (targetIsDown ? CONFIRM_TIME_DOWN : CONFIRM_TIME_UP);
    }

    /// @dev Applies up to MAX_CATCHUP_STEPS periods of movement, each identical
    ///      to one unassisted step, and advances `lastStepTime` by exactly the periods
    ///      consumed so none can be spent twice.
    ///
    ///      HOW MANY STEPS ARE ACTUALLY AVAILABLE, AND WHEN. `periods` is
    ///      `((now - base) / STEP_PERIOD) + 1`, so at the instant a
    ///      confirmation ripens — `now == base` — exactly ONE period has
    ///      matured. The twelfth becomes available eleven STEP_PERIODs later.
    ///      For a DOWNWARD move, measured from the moment the oracle first
    ///      SAW the new target (not from when the market moved):
    ///
    ///        4.0h  (confirmation ripens)   1 step    committed  -3.0%
    ///        4.5h                          2 steps              -5.9%
    ///        6.0h                          5 steps             -14.1%
    ///        9.5h  (cap reached)          12 steps             -30.6%
    ///
    ///      Anyone quoting "-30.6% in one call at the four-hour mark" has
    ///      confused the per-call CAP with what has matured by then. The
    ///      README carried exactly that error.
    function _stepTowardTarget() internal returns (uint256, uint256) {
        uint256 target = pendingUpdate.targetPrice;
        bool targetIsDown = target < lastPrice;
        uint256 stepSizeBps = targetIsDown ? STEP_SIZE_DOWN_BPS : STEP_SIZE_UP_BPS;

        uint256 base = _stepBase();
        uint256 periods = ((block.timestamp - base) / STEP_PERIOD) + 1;
        if (periods > MAX_CATCHUP_STEPS) periods = MAX_CATCHUP_STEPS;

        uint256 price = lastPrice;
        uint256 used;
        for (; used < periods; used++) {
            uint256 maxMove = (price * stepSizeBps) / 10_000;
            uint256 remaining = targetIsDown ? price - target : target - price;
            if (remaining <= maxMove) {
                price = target;
                used++;
                break;
            }
            price = targetIsDown ? price - maxMove : price + maxMove;
        }

        emit SteppedTowardTarget(lastPrice, price, used);

        if (price == target) {
            // Converged: the committed price IS the market price again.
            delete pendingUpdate;
            confirmationEpochStart = 0;
        } else {
            pendingUpdate.lastStepTime = base + (used * STEP_PERIOD);
        }

        _setLastPrice(price);
        emit PriceUpdated(price, block.timestamp, true);
        return (price, block.timestamp);
    }

    function _setLastPrice(uint256 newPrice) internal {
        lastPrice = newPrice;
        lastUpdateTimestamp = block.timestamp;
        _pushRollingSample(newPrice);
    }

    // ── Ring buffers ─────────────────────────────────────────────────────────

    function _pushRollingSample(uint256 price) internal {
        if (rollingCount > 0) {
            uint8 lastIdx = rollingHead == 0 ? ROLLING_BUF_SIZE - 1 : rollingHead - 1;
            if (block.timestamp - rollingBuf[lastIdx].ts < ROLLING_SAMPLE_INTERVAL) return;
        }
        rollingBuf[rollingHead] = RollingSample({ price: price, ts: uint40(block.timestamp) });
        rollingHead = uint8((rollingHead + 1) % ROLLING_BUF_SIZE);
        if (rollingCount < ROLLING_BUF_SIZE) rollingCount++;
    }

    function _pushLiquiditySample(uint256 depth) internal {
        if (liquidityCount > 0) {
            uint8 lastIdx = liquidityHead == 0 ? LIQUIDITY_BUF_SIZE - 1 : liquidityHead - 1;
            if (block.timestamp - liquidityBuf[lastIdx].ts < LIQUIDITY_SAMPLE_INTERVAL) return;
        }
        liquidityBuf[liquidityHead] = LiquiditySample({ depth: depth, ts: uint40(block.timestamp) });
        liquidityHead = uint8((liquidityHead + 1) % LIQUIDITY_BUF_SIZE);
        if (liquidityCount < LIQUIDITY_BUF_SIZE) liquidityCount++;
    }

    /// @dev The rolling minimum over EVERY sample the ring holds, with no
    ///      filter on age. Eviction is driven by samples, not by the clock.
    ///
    ///      This is what makes the protocol safe without a paid keeper, and it
    ///      took two attempts to get right, so both are recorded. The ring is
    ///      fed only by `poke()` and by the vault's own price call, so a day
    ///      with neither leaves nothing inside a 24h window. Filtering by age
    ///      then reported "no history", and `maxSafeDebt` resolved that by
    ///      trusting raw current depth — switching off the flash-liquidity
    ///      protection precisely when nobody was watching.
    ///
    ///      Falling back to the ring's minimum only when the window came up
    ///      empty was NOT enough, and the test that caught it is
    ///      `test_AQuietDayDoesNotReopenTheFlashLiquidityHole`. The caller who
    ///      arrives after the quiet day pushes their own sample first, so the
    ///      window is no longer empty — it holds exactly one sample, theirs,
    ///      taken while their flash liquidity was in the pool. An age filter
    ///      hands a sparse-traffic oracle to whoever shows up with the deepest
    ///      momentary pool.
    ///
    ///      Dropping the filter is also the more honest reading of what a
    ///      rolling minimum is for. Capacity should follow depth that has
    ///      PERSISTED, and persistence is measured in observations, not in
    ///      wall-clock time: eight samples at LIQUIDITY_SAMPLE_INTERVAL or more
    ///      apart still clear the ring, and until they do the older, honest
    ///      depth stays in the comparison. Growth is credited slowly; a FALL
    ///      still lands immediately, because `maxSafeDebt` takes the minimum of
    ///      this and current depth.
    function _minLiquiditySampled() internal view returns (uint256 minDepth, bool found) {
        minDepth = type(uint256).max;
        for (uint8 i = 0; i < liquidityCount; i++) {
            uint256 depth = liquidityBuf[i].depth;
            found = true;
            if (depth < minDepth) minDepth = depth;
        }
    }

    function _oldestSampleInWindow() internal view returns (uint256 price, bool found) {
        uint256 cutoff = block.timestamp > STAIRCASE_WINDOW ? block.timestamp - STAIRCASE_WINDOW : 0;
        uint256 oldestTs = type(uint256).max;
        for (uint8 i = 0; i < rollingCount; i++) {
            RollingSample memory s = rollingBuf[i];
            if (uint256(s.ts) >= cutoff && uint256(s.ts) < oldestTs) {
                oldestTs = s.ts;
                price = s.price;
                found = true;
            }
        }
    }

    /// @dev With no history inside the window, anchor on `lastPrice` rather than
    ///      reporting zero drift. Reporting zero disables the check entirely and
    ///      makes a freshly deployed oracle its own most permissive version.
    function _cumulativeDriftBps(uint256 newPrice) internal view returns (uint256) {
        (uint256 anchor, bool found) = _oldestSampleInWindow();
        if (!found || anchor == 0) anchor = lastPrice;
        if (anchor == 0) return 0;
        uint256 diff = newPrice > anchor ? newPrice - anchor : anchor - newPrice;
        return (diff * 10_000) / anchor;
    }

    // ── Pool reads ───────────────────────────────────────────────────────────

    function _getMedianPrice() internal returns (uint256) {
        uint256[5] memory px;
        bool[5] memory valid;
        uint256[5] memory w;

        // `_tryTWAP` already returns 1e18. It has to: the decimal scale must be
        // applied inside its division, not to its result.
        (px[0], valid[0], w[0]) = _tryTWAP(pairDAIv1);
        (px[1], valid[1], w[1]) = _tryTWAP(pairDAIv2);
        (px[2], valid[2], w[2]) = _tryTWAP(pairUSDCv1);
        (px[3], valid[3], w[3]) = _tryTWAP(pairUSDCv2);
        (px[4], valid[4], w[4]) = _tryTWAP(pairUSDT);

        uint256[5] memory prices;
        uint256[5] memory weights;
        uint8 count;
        for (uint8 i; i < 5; i++) {
            if (!valid[i] || px[i] == 0) continue;
            prices[count] = px[i];
            weights[count] = w[i];
            count++;
        }
        if (count < MIN_VALID_POOLS) return 0;
        return _weightedMedian(prices, weights, count);
    }

    function _tryTWAP(PairData storage d)
        internal
        returns (uint256 price, bool valid, uint256 weight)
    {
        (uint112 r0, uint112 r1, uint32 tsPair) = d.pair.getReserves();
        if (r0 == 0 || r1 == 0) return (0, false, 0);
        if (block.timestamp <= d.oracleTimestampLast) return (0, false, 0);

        uint32 elapsed = uint32(block.timestamp - uint256(d.oracleTimestampLast));

        uint112 stableReserve = d.wplsIsToken0 ? r1 : r0;
        uint256 scaledReserve = uint256(stableReserve) * (10 ** (18 - d.stableDecimals));
        if (scaledReserve < MIN_RESERVE_USD) return (0, false, 0);
        if (elapsed < MIN_TWAP_INTERVAL) return (0, false, 0);

        uint256 cumulative =
            d.wplsIsToken0 ? d.pair.price0CumulativeLast() : d.pair.price1CumulativeLast();

        unchecked {
            uint32 delta = uint32(block.timestamp) - tsPair;
            if (delta > 0) {
                uint256 spot =
                    d.wplsIsToken0 ? (uint256(r1) << 112) / r0 : (uint256(r0) << 112) / r1;
                cumulative += spot * delta;
            }
        }

        uint256 diff = cumulative - d.priceCumulativeLast;
        // Same rule as `_spotMedian`: the cumulative is a ratio of RAW token
        // units, so the decimal scale belongs in the numerator, before the
        // division. Taking the quotient first and rescaling after truncates a
        // 6-decimal pool's price to a single digit.
        uint256 avg = Math.mulDiv(
            diff, PRECISION * (10 ** (18 - d.stableDecimals)), uint256(elapsed) << 112
        );

        d.priceCumulativeLast = cumulative;
        d.oracleTimestampLast = uint40(block.timestamp);

        // Modular, to match the `delta` arithmetic above: `tsPair` is the
        // pair's truncated uint32 clock, so comparing it against a full-width
        // `block.timestamp` would read every pool as infinitely stale for one
        // window after the 2106 rollover. Not a deployment risk; it is a
        // correctness one, and costs nothing to get right.
        uint32 pairAge;
        unchecked {
            pairAge = uint32(block.timestamp) - tsPair;
        }
        return (avg, pairAge <= MAX_TWAP_PAIR_AGE, scaledReserve);
    }

    function _spotMedian() internal view returns (uint256 price, uint256 ts) {
        uint256[5] memory px;
        uint256[5] memory weights;
        uint8 count;
        PairData[5] memory arr = [pairDAIv1, pairDAIv2, pairUSDCv1, pairUSDCv2, pairUSDT];

        for (uint256 i; i < 5; i++) {
            (uint112 r0, uint112 r1, uint32 t0) = arr[i].pair.getReserves();
            if (r0 == 0 || r1 == 0) continue;

            uint112 stableReserve = arr[i].wplsIsToken0 ? r1 : r0;
            uint256 scaledReserve = uint256(stableReserve) * (10 ** (18 - arr[i].stableDecimals));
            if (scaledReserve < MIN_RESERVE_USD) continue;

            // SCALE BEFORE DIVIDING. `scaledReserve` is the stable side already
            // carried to 18 decimals; dividing the RAW reserve first and
            // rescaling afterwards destroys the price, because for a 6-decimal
            // stable against 18-decimal WPLS the quotient is a single digit.
            // That was live: every USDC and USDT pool reported a multiple of
            // 1e-6 USD, 18% below the DAI pools, and carried enough depth to
            // own the median.
            uint256 wplsReserve = arr[i].wplsIsToken0 ? uint256(r0) : uint256(r1);
            px[count] = Math.mulDiv(scaledReserve, PRECISION, wplsReserve);
            weights[count] = scaledReserve;
            count++;
            ts = t0;
        }
        if (count < MIN_VALID_POOLS) return (0, block.timestamp);
        return (_weightedMedian(px, weights, count), ts);
    }

    function _sumValidReserves() internal view returns (uint256 total) {
        PairData[5] memory arr = [pairDAIv1, pairDAIv2, pairUSDCv1, pairUSDCv2, pairUSDT];
        for (uint256 i; i < 5; i++) {
            (uint112 r0, uint112 r1,) = arr[i].pair.getReserves();
            if (r0 == 0 || r1 == 0) continue;
            uint112 stableReserve = arr[i].wplsIsToken0 ? r1 : r0;
            uint256 scaled = uint256(stableReserve) * (10 ** (18 - arr[i].stableDecimals));
            if (scaled < MIN_RESERVE_USD) continue;
            total += scaled;
        }
    }

    // ── Helpers ──────────────────────────────────────────────────────────────

    function _getDecimals(address token) internal view returns (uint8) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || data.length == 0) return 18;
        uint8 d = abi.decode(data, (uint8));
        return (d < 6 || d > 18) ? 18 : d;
    }

    /// @notice Reserve-weighted median: the price at which cumulative weight
    ///         first crosses half the total, so a deep pool needs fewer allies
    ///         to set the price than a thin one.
    function _weightedMedian(uint256[5] memory prices, uint256[5] memory weights, uint8 count)
        internal
        pure
        returns (uint256)
    {
        for (uint8 i = 1; i < count; i++) {
            uint256 keyP = prices[i];
            uint256 keyW = weights[i];
            uint8 j = i;
            while (j > 0 && prices[j - 1] > keyP) {
                prices[j] = prices[j - 1];
                weights[j] = weights[j - 1];
                j--;
            }
            prices[j] = keyP;
            weights[j] = keyW;
        }

        uint256 totalWeight;
        for (uint8 i = 0; i < count; i++) totalWeight += weights[i];
        if (totalWeight == 0) return prices[count / 2];

        uint256 cumulative;
        for (uint8 i = 0; i < count; i++) {
            cumulative += weights[i];
            if (cumulative * 2 >= totalWeight) return prices[i];
        }
        return prices[count - 1];
    }
}
