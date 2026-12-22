// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ThalerSortedVaults } from "./ThalerSortedVaults.sol";

interface IWPLS {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

interface IThalerToken {
    function mint(address to, uint256 amount) external;
    function burn(uint256 amount) external;
    function burnFrom(address from, uint256 amount) external;
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

interface IThalerOracle {
    function getPriceWithTimestamp() external returns (uint256 price, uint256 timestamp);
    function peekPriceView() external view returns (uint256 price, uint256 timestamp);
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
        );
    function medianAge() external view returns (uint256);
    function getLiquidationPrice() external view returns (uint256 price, bool isSpot);
    function pendingTarget() external view returns (uint256);
    function maxSafeDebt() external view returns (uint256);
}

/**
 * ╔══════════════════════════════════════════════════════════════════════════╗
 * ║  THALER VAULT — PLS-collateralised THLR, from ten dollars to billions    ║
 * ║  PulseChain · self-custodied · no admin key over any position            ║
 * ╚══════════════════════════════════════════════════════════════════════════╝
 *
 * ── THE EIGHT DECISIONS THAT SHAPE THIS VAULT ─────────────────────────────
 *
 * 1. REDEMPTIONS. Anyone may hand in THLR and take collateral out of the
 *    riskiest vaults at face value. This is the only mechanism in the design
 *    that puts a floor under THLR without depending on how deep a DEX pool
 *    happens to be, and it is therefore the thing that makes the protocol
 *    size-independent. The usual alternative - "a borrower buys cheap THLR to
 *    repay at par" - needs both pool depth and a willing borrower, and at
 *    scale it needs more of both than will exist. Redemption needs neither.
 *
 * 2. INTEREST THROUGH A GLOBAL INDEX, NOT PER-VAULT ACCRUAL. Accruing each
 *    vault's interest lazily when that vault is touched makes two vaults with
 *    identical collateral and identical debt owe different amounts, purely
 *    because one was touched more recently. That is tolerable while nothing
 *    compares vaults - and fatal once redemptions must find the riskiest one,
 *    because the ordering then decays silently. Debt is held as
 *    SHARES against an index that is a pure function of time, so every vault
 *    grows in lockstep, the ordering is exact forever, and accrual is O(1) for
 *    the whole system instead of O(1) per vault. See `debtIndex`.
 *
 * 3. NO VAULT ENUMERATION ARRAY. Pushing every depositor into a permanent
 *    `vaultOwners` array gives you something unordered and spammable with
 *    dust, whose cost to walk grows with everyone who ever deposited.
 *    ThalerSortedVaults holds only vaults that carry debt, ordered by risk, so
 *    state growth is bounded by ACTIVE BORROWERS and a liquidator gets
 *    `getLast()` instead of a paginated scan.
 *
 * 4. ONE DEBT-INCREASE PATH. A convenience entry point that borrows on the
 *    caller's behalf is the one most people will use, and duplicating the
 *    gates along it is how the one-click path ends up the unguarded one.
 *    EVERY increase in debt goes through `_increaseDebt`, which carries every
 *    gate exactly once. There is no second place to forget one.
 *
 * 5. THE AUCTION CLOCK RESETS. Clearing `undercollateralizedSince` only
 *    inside `_finalizeLiquidation` leaves a recovered vault carrying a running
 *    clock, which hands the next liquidator a matured 5% bonus on a position
 *    that has been healthy for hours. It is cleared wherever a vault is observed
 *    to be safe - on deposit, on repay, after a liquidation and after bad-debt
 *    cleanup - and, because those only cover recoveries the BORROWER causes, by
 *    a permissionless `clearAuctionClock`.
 *
 *    That last one is the whole fix rather than a nicety, and this comment
 *    previously claimed a recovery "by a price rise" was already covered when
 *    it was not. Nobody has any reason to touch a vault that healed because the
 *    market healed, so the clock survived the entire healthy period;
 *    `markUndercollateralized` is permissionless, so the clock could be PLANTED
 *    during a one-block wick and left to mature for free. Measured, the dip that
 *    followed paid 499bps instead of 200bps out of the borrower's collateral.
 *    See `clearAuctionClock` and test/AuctionClock.t.sol.
 *
 * 6. STABILITY POOL: WITHDRAWAL NO LONGER STRANDS A WIPED DEPOSITOR'S GAIN.
 *    Harvesting first and THEN requiring a non-zero compounded deposit makes a
 *    depositor whose deposit was fully consumed hit the revert and roll back
 *    their own collateral payout. The gain is always payable here.
 *
 * 7. STABILITY POOL: A WITHDRAWAL COOLDOWN. Without one, a depositor joins,
 *    triggers a liquidation and leaves inside a single transaction, capturing
 *    the liquidation reward with no exposure to the risk it is paid for.
 *
 * 8. NO FLASH LIQUIDATION. A `liquidateWithFlashMint` is a tempting thing to
 *    offer and it does not do what its name suggests: it is a flash loan of
 *    COLLATERAL, and it does not remove the liquidator's need to source THLR.
 *    Nothing can, inside one
 *    transaction: the reward arrives as collateral and the obligation is
 *    denominated in THLR, so a swap sits between them either way. What it did
 *    add was the vault's only external callback into an arbitrary contract,
 *    fired halfway through a liquidation. The swap-free paths are
 *    `liquidateFromStabilityPool` and redemption, and that is where solvency at
 *    scale actually rests, so the callback bought nothing and is gone. A
 *    liquidator holding THLR uses `liquidate`; one who is not uses the pool.
 *
 * ── SCALE ─────────────────────────────────────────────────────────────────
 *
 * MIN_DEBT is 5 THLR, which at the 150% minimum ratio is a position of about
 * $7.50 — under the ten-dollar floor this is built for. Above that nothing in
 * the contract carries a size assumption: there are no loops over users, no
 * per-vault accrual, and every ratio is computed with `mulDiv` so a
 * billion-dollar position multiplies without overflowing. What does bound the
 * top end is `oracle.maxSafeDebt()`, which tracks real pool depth — by design,
 * because debt the market cannot absorb is not capacity.
 */
contract ThalerVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    string public constant VERSION = "ThalerVault_v1";

    // ── Immutables ───────────────────────────────────────────────────────────
    IERC20 public immutable wpls;
    IThalerToken public immutable thaler;
    IThalerOracle public immutable oracle;
    ThalerSortedVaults public sortedVaults;
    address public immutable deployer;

    /// @notice PERMANENT outer bound on the adjustable ceiling below. Fixed at
    ///         deployment and reachable by nothing — not the deployer, not a
    ///         timelock, not a compromised key. Whatever this is set to is the
    ///         most debt this deployment can ever permit.
    uint256 public immutable MAX_DEBT_CEILING;

    /// @notice The hard ceiling actually enforced. The enforced limit is the
    ///         lesser of this and the oracle's depth-derived capacity.
    ///
    /// @dev    WHY THIS IS NOT IMMUTABLE.
    ///
    ///         It used to be, and that made the deploy-time figure permanent.
    ///         A fork test against the real PulseX pools put the consequence in
    ///         numbers: ~$888k of qualifying stable depth, which at a capacity
    ///         multiplier of 5 is a $4.44M depth-derived cap. If the right
    ///         ceiling turns out to be something else in production, an
    ///         immutable one leaves exactly one remedy — redeploy the token, the
    ///         oracle and the vault and re-point every integration. (The oracle's
    ///         SAFE_CAPACITY_MULTIPLIER was a `constant` for the same bad reason
    ///         and is now a bounded constructor argument.)
    ///         Hard-coding it is a dead end, and not one worth walking into
    ///         over a single number that cannot be known before launch.
    ///
    ///         The power is deliberately small: bounded above by
    ///         MAX_DEBT_CEILING, available only to the deployer, only until
    ///         `ceilingWindowEnds`, and asymmetric — see `lowerDebtCeiling`.
    uint256 public debtCeiling;

    /// @notice The instant the deployer loses the power to change `debtCeiling`,
    ///         whether or not anyone calls `sealDebtCeiling`. Set at deployment
    ///         and never extendable.
    uint256 public immutable ceilingWindowEnds;

    /// @notice Set once `debtCeiling` can never change again. One-way.
    bool public ceilingSealed;

    /// @notice A proposed RAISE, and the instant it becomes executable. Zero
    ///         when none is outstanding.
    uint256 public pendingCeiling;
    uint256 public pendingCeilingReadyAt;

    /// @notice The instant the interest index starts from.
    uint256 public immutable genesis;

    // ── Ratios and limits ────────────────────────────────────────────────────
    uint256 public constant PRECISION = 1e18;
    uint256 public constant NICR_PRECISION = 1e20;
    uint256 public constant COLLATERAL_RATIO = 150;
    uint256 public constant AUTO_MINT_RATIO = 155;
    uint256 public constant LIQUIDATION_RATIO = 110;
    uint256 public constant MIN_SYSTEM_HEALTH = 130;

    /// @notice Smallest debt a vault may carry. Keeps liquidation and
    ///         redemption worth the gas and keeps the sorted list free of dust.
    uint256 public constant MIN_DEBT = 5e18;
    uint256 public constant MIN_ACTION_AMOUNT = 1e14;
    uint256 public constant WITHDRAW_COOLDOWN = 300;

    // ── Interest ─────────────────────────────────────────────────────────────
    uint256 public constant INTEREST_BPS = 100; // 1% per year, simple

    /// @notice The share of realised interest retained against future losses
    ///         instead of being paid to Stability Pool depositors.
    /// @dev    Depositors therefore see 0.75%/yr of debt rather than 1%, which
    ///         is still half again what a 0.5% rate paid them in full. The
    ///         point of raising the rate and then taking a cut of it is that
    ///         nobody in the previous design is made worse off to fund the
    ///         reserve: the cut comes out of the increase.
    uint256 public constant RESERVE_CUT_BPS = 2500; // 25% of interest

    /// @notice The reserve stops accruing at this share of outstanding debt,
    ///         after which depositors take the whole fee.
    /// @dev    Self-limiting, because an uncapped reserve is dead capital and
    ///         there is no governance here to decide when it is enough. Maker
    ///         caps its surplus buffer and burns the excess as MKR; Thaler has
    ///         no token to burn, so the cap has to hand the flow back to
    ///         depositors instead. If debt is later repaid far enough that the
    ///         reserve exceeds the cap, the excess simply stops growing — it
    ///         is NOT returned, because every path that returns it is a path
    ///         that drains it, which is the defect this whole mechanism exists
    ///         to avoid.
    uint256 public constant RESERVE_CAP_BPS = 500; // 5% of total debt
    uint256 public constant SECONDS_PER_YEAR = 31_536_000;

    // ── Liquidation ──────────────────────────────────────────────────────────
    uint256 public constant MIN_LIQUIDATION_BPS = 2000;
    uint256 public constant MIN_BONUS_BPS = 200;
    uint256 public constant MAX_BONUS_BPS = 500;
    uint256 public constant AUCTION_TIME = 3 hours;
    uint256 public constant LIQUIDATION_CALLER_TIP_BPS = 50;

    // ── Redemption ───────────────────────────────────────────────────────────
    /// @notice Floor on the redemption fee, charged even with no recent volume.
    uint256 public constant REDEMPTION_FEE_FLOOR_BPS = 50; // 0.5%
    uint256 public constant MAX_REDEMPTION_FEE_BPS = 1000; // 10%
    /// @notice Redeeming this fraction of supply in one go adds 100% of the
    ///         remaining headroom to the base rate. Lower = steeper.
    uint256 public constant REDEMPTION_BETA = 2;
    /// @notice The base rate decays linearly to zero over this long. Linear
    ///         rather than Liquity's half-life: the purpose is "a burst costs
    ///         more and relaxes over hours", and linear says that without
    ///         on-chain exponentiation or its precision traps.
    uint256 public constant REDEMPTION_DECAY_WINDOW = 12 hours;

    // ── Oracle trust ─────────────────────────────────────────────────────────
    /// @notice How stale the oracle's MEDIAN may be before minting stops. This
    ///         is deliberately measured against `medianAge()` — whether anyone
    ///         is feeding the oracle — and never against the age of the
    ///         committed price, which the staircase holds still for hours
    ///         during exactly the moves the protocol exists to survive.
    uint256 public constant MAX_MEDIAN_AGE = 1 hours;
    uint256 public constant ORACLE_DEAD_THRESHOLD = 7 days;

    /// @notice How long the deployer may adjust `debtCeiling` for. Expires on
    ///         its own; no action is needed to end it.
    /// @dev    A YEAR, NOT A QUARTER, AND THE ASYMMETRY IS THE REASON.
    ///         Whatever `debtCeiling` holds when this expires is frozen for
    ///         ever — `ceilingFrozen()` admits no raise and no lowering after
    ///         it, and the token's vault pointer is permanent from the first
    ///         mint, so outgrowing that number later means a new token, split
    ///         liquidity and a reset of every holder's trust.
    ///
    ///         A ninety-day window therefore does not make the protocol safer;
    ///         it forces the permanent decision to be made after three months
    ///         of operation, which is not long enough to learn whether a CDP
    ///         protocol works. A year gives that decision real evidence.
    ///
    ///         IT IS A TRADE, NOT A FREE OPTION. The asymmetry is only that a
    ///         long window CAN become a short one through `sealDebtCeiling()`
    ///         while the reverse is impossible. Sealing early is the
    ///         deployer's choice and nobody can compel it, so a short window
    ///         buys users something a long one does not: an earlier and
    ///         ENFORCEABLE commitment to fixed limits. The year is chosen
    ///         deliberately against that cost, not in ignorance of it.
    ///
    ///         What bounds the cost: raising is NOT a minting power — it only
    ///         permits more borrowing against collateral at 150% — every raise
    ///         is visible for seven days before it can land, lowering stays
    ///         available throughout the window — though it ENDS WITH IT, since
    ///         `ceilingFrozen()` gates both directions, so the window closing
    ///         is not a one-way ratchet down — and the oracle's depth-derived
    ///         cap binds independently of all of it.
    uint256 public constant CEILING_WINDOW = 365 days;
    /// @notice A RAISE waits this long after being proposed, so the change is
    ///         visible on chain before it can take effect.
    uint256 public constant CEILING_RAISE_DELAY = 7 days;
    /// @notice And must then be executed inside this window, or be re-proposed.
    uint256 public constant CEILING_EXECUTION_WINDOW = 7 days;
    uint256 public constant MAX_VAULTS_AT_CAP = 10;

    // ── Vault state ──────────────────────────────────────────────────────────
    struct Vault {
        uint256 collateral;
        uint256 debtShares;
        uint64 lastDepositTime;
        uint64 undercollateralizedSince;
    }

    mapping(address => Vault) public vaults;
    uint256 public totalCollateral;
    uint256 public totalDebtShares;

    /// @notice Collateral owed back to a borrower whose vault was closed out by
    ///         a redemption or a full liquidation. Held rather than pushed, so
    ///         a borrower who cannot receive PLS can never block the close.
    mapping(address => uint256) public collateralSurplus;
    uint256 public totalCollateralSurplus;

    /// @notice Collateral the protocol itself holds — redemption fees waiting to
    ///         be paid to Stability Pool depositors. Tracked separately so that
    ///         `totalCollateral` stays exactly the sum of borrowers' collateral
    ///         and the contract's WPLS balance can be reconciled against the
    ///         four buckets that claim it.
    uint256 public protocolCollateral;

    /// @notice Index at the last time accrued interest was turned into real
    ///         THLR for Stability Pool depositors.
    uint256 public lastRealizedIndex;

    uint256 public surplusBuffer;

    /// @notice Interest retained to absorb bad debt before it is socialised
    ///         across THLR holders.
    /// @dev    THE DISTINCTION FROM `surplusBuffer` IS THE WHOLE MECHANISM.
    ///         `surplusBuffer` is depositor money in transit — interest that
    ///         accrued with nobody to pay it to — and `sweepSurplusToPool()`
    ///         is a permissionless drain that hands all of it over the moment
    ///         there are depositors. A reserve routed there would be swept to
    ///         zero by anyone, immediately, for ever.
    ///
    ///         This balance has NO such path. The only way it leaves is
    ///         `_reconcile()` burning it against `badDebtAccumulated`. There
    ///         is deliberately no sweep, no withdraw, and no admin reach: not
    ///         because a withdrawal would be abused, but because a reserve
    ///         anyone can move is not a reserve.
    uint256 public lossReserve;
    uint256 public badDebtAccumulated;

    // ── Redemption state ─────────────────────────────────────────────────────
    uint256 public baseRateBps;
    uint256 public lastBaseRateUpdate;

    // ── Stability Pool ───────────────────────────────────────────────────────
    uint256 public constant SCALE_FACTOR = 1e9;
    uint256 public constant SP_WITHDRAW_COOLDOWN = 10 minutes;

    /// @notice Below this, the Stability Pool is treated as EMPTY.
    /// @dev    `totalStabilityDeposits` can be non-zero while nobody can claim
    ///         a wei of it. Each fee distribution grows the total by the whole
    ///         fee but grows depositors' compounded claims by a floored share,
    ///         so a few hundred wei of unowned residue is left behind every
    ///         time. Once ANY depositor has fully withdrawn, the total is
    ///         therefore permanently non-zero.
    ///
    ///         Testing `deposits == 0` to decide whether there is anybody to
    ///         pay then reads "yes" for ever, and revenue is credited to a
    ///         pool with no claimants, which destroys it. MEASURED: 1,000 wei
    ///         of residue absorbed 75 THLR of a year's interest, with nothing
    ///         reaching the buffer. That is an ordinary-operation leak, not a
    ///         wind-down corner — it fires the first time a lone depositor
    ///         leaves.
    ///
    ///         1e14 is `MIN_ACTION_AMOUNT` — the protocol's existing notion of
    ///         the smallest meaningful amount — and is eleven orders of
    ///         magnitude above the few hundred wei a distribution leaves, so
    ///         it cannot be reached by dusting the pool. A
    ///         genuine depositor below it forgoes fees while they are alone;
    ///         the fees are not lost, they wait in `surplusBuffer` and are
    ///         swept in once the pool is payable again.
    uint256 public constant MIN_PAYABLE_POOL = 1e14;

    struct StabilitySnapshot {
        uint256 P;
        uint256 S;
        uint128 scale;
        uint128 epoch;
    }

    uint256 public totalStabilityDeposits;

    /// @dev The epoch in which an address is currently counted, stored as
    ///      `epoch + 1` so that zero means "not counted".
    ///
    ///      MEMBERSHIP, NOT MERELY A BALANCE, and the distinction is the whole
    ///      point. A full-pool wipe zeroes the count while leaving every
    ///      individual record and snapshot standing, so after one, a stale
    ///      record proves nothing about the current epoch: reading it to
    ///      decide whether an address is already counted silently skips
    ///      counting a genuine new depositor, and decrementing on it silently
    ///      removes somebody else's. Either way the count can reach zero while
    ///      real deposits are in the pool — and residue absorption, which
    ///      rests entirely on zero meaning "nothing is claimable", would then
    ///      take money that belongs to a depositor.
    ///
    ///      Scoping membership to the epoch fixes both directions at once and
    ///      keeps the liveness property: entries from a wiped epoch can never
    ///      affect the current count, so they cannot block settlement either.
    mapping(address => uint256) internal countedEpoch;

    /// @notice How many addresses still have a recorded deposit.
    /// @dev    A CONSERVATIVE UPPER BOUND, and that is what makes it safe to
    ///         act on. It is decremented only when an address's own recorded
    ///         deposit reaches zero through a call it made, so a pool wiped
    ///         wholesale by a liquidation leaves the count high until each
    ///         depositor touches it. The error therefore always runs toward
    ///         "somebody may still be owed", never away from it — which means
    ///         `stabilityDepositorCount == 0` is PROOF that nothing in the
    ///         pool is claimable, not an estimate of it.
    uint256 public stabilityDepositorCount;
    uint256 public stabilityPoolCollateral;
    mapping(address => uint256) public stabilityDeposits;
    mapping(address => StabilitySnapshot) public depositSnapshots;
    mapping(address => uint256) public stabilityDepositTime;

    uint256 public P = PRECISION;
    uint128 public currentScale;
    uint128 public currentEpoch;
    mapping(uint128 => mapping(uint128 => uint256)) public epochToScaleToSum;

    uint256 internal lastCollateralError_Offset;
    uint256 internal lastDebtLossError_Offset;
    uint256 internal lastFeeGainError_Offset;

    // ── Errors ───────────────────────────────────────────────────────────────
    error ZeroAddress();
    error ZeroAmount();
    error AmountTooSmall();
    error AlreadyInitialised();
    error NotDeployer();
    /// @dev Deliberately coarse. Both fire only on the deployer-only ceiling
    ///      path, where every input to the decision is public state the caller
    ///      can read; spending contract size on five distinct selectors for an
    ///      admin call made a handful of times is not a good trade against
    ///      headroom for a future correctness fix.
    error InvalidCeiling();
    error CeilingFrozen();
    error OnlyWPLS();
    error SystemNotSafe();
    error DebtCeilingReached();
    error VaultCapReached();
    error InsufficientCollateral();
    error DebtBelowMinimum();
    error NothingToWithdraw();
    error WithdrawCooldown();
    error InvalidAmount();
    error VaultIsSafe();
    error NoDebt();
    error SelfLiquidation();
    error LiquidationTooSmall();
    error StabilityPoolEmpty();
    /// @dev Unreachable by construction; see the two-increment branch in
    ///      `_offset`. Kept because the thing it guards is a dead pool.
    error ProductUnderflow();
    error NoDeposit();
    error StabilityCooldown();
    error NotUnderwater();
    error OracleDead();
    error NothingRedeemed();
    error ExcessiveRedemptionFee();
    error PriceUnavailable();

    /// @dev Raised when residue would be absorbed while somebody may still
    ///      have a claim on the pool.
    error DepositorsRemain();

    /// @dev Raised when a RISK-INCREASING action is attempted while the oracle
    ///      cannot see the market. Distinct from `SystemNotSafe`, which is
    ///      about system health rather than about freshness.
    error PriceTooStale();
    error TransferFailed();

    // ── Events ───────────────────────────────────────────────────────────────
    event Deposit(address indexed user, uint256 amount);
    event Withdraw(address indexed user, uint256 amount);
    event Mint(address indexed user, uint256 amount);
    event Repay(address indexed user, uint256 amount);
    event VaultClosed(address indexed user, uint256 collateralReturned);
    event CollateralSurplusClaimed(address indexed user, uint256 amount);
    event InterestRealized(uint256 amount, uint256 indexFrom, uint256 indexTo);
    event Liquidation(
        address indexed user,
        uint256 debtRepaid,
        address indexed liquidator,
        uint256 reward,
        bool spotPrice
    );
    event LiquidatedFromStabilityPool(
        address indexed user,
        uint256 debtOffset,
        uint256 collateralToPool,
        uint256 callerTip,
        address indexed caller
    );
    event Redemption(
        address indexed redeemer,
        uint256 thlrRedeemed,
        uint256 collateralSent,
        uint256 feeCollateral,
        uint256 newBaseRateBps
    );
    event VaultRedeemedAgainst(
        address indexed user, uint256 debtCancelled, uint256 collateralTaken, bool closed
    );
    event BadDebtCleared(
        address indexed user, uint256 collateralReturned, uint256 debtRepaid, address indexed caller
    );
    event BadDebtRecorded(address indexed user, uint256 amount);
    event LossReserveFunded(uint256 amount, uint256 cap);
    event LossReserveApplied(uint256 amount);
    event LossReserveReleased(uint256 amount);
    event PoolResidueAbsorbed(uint256 amount);
    event DebtSettled(uint256 amount, address indexed settler);
    event SurplusReconciled(uint256 amount);
    event VaultMarkedUndercollateralized(address indexed user, uint256 timestamp);
    event StabilityDeposit(address indexed depositor, uint256 amount);
    event StabilityWithdraw(address indexed depositor, uint256 amount);
    event CollateralGainWithdrawn(address indexed depositor, uint256 amount);
    event StabilityPoolOffset(uint256 debtOffset, uint256 collateralAdded);
    event StabilityPoolEmptied(uint128 newEpoch);
    event StabilityPoolFeeDistributed(uint256 feeAmount);
    event OracleFallbackUsed(uint256 price);
    event DebtCeilingChanged(uint256 newCeiling);
    event DebtCeilingRaiseProposed(uint256 newCeiling, uint256 readyAt);
    event DebtCeilingSealed(uint256 finalCeiling);

    // ── Construction ─────────────────────────────────────────────────────────

    constructor(
        address _wpls,
        address _thaler,
        address _oracle,
        uint256 _debtCeiling,
        uint256 _maxDebtCeiling
    ) {
        if (_wpls == address(0) || _thaler == address(0) || _oracle == address(0)) revert ZeroAddress();
        if (_debtCeiling == 0) revert ZeroAmount();
        if (_maxDebtCeiling < _debtCeiling) revert InvalidCeiling();

        wpls = IERC20(_wpls);
        thaler = IThalerToken(_thaler);
        oracle = IThalerOracle(_oracle);
        debtCeiling = _debtCeiling;
        MAX_DEBT_CEILING = _maxDebtCeiling;
        ceilingWindowEnds = block.timestamp + CEILING_WINDOW;
        deployer = msg.sender;

        genesis = block.timestamp;
        lastRealizedIndex = PRECISION;
        lastBaseRateUpdate = block.timestamp;

        (uint256 p,) = IThalerOracle(_oracle).peekPriceView();
        if (p == 0) revert PriceUnavailable();
    }

    /// @notice Attach the sorted list. Separate from the constructor only
    ///         because the list needs this vault's address to exist first, and
    ///         callable exactly once so the ordering can never be repointed.
    function setSortedVaults(address _sorted) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(sortedVaults) != address(0)) revert AlreadyInitialised();
        if (_sorted == address(0)) revert ZeroAddress();
        if (ThalerSortedVaults(_sorted).vault() != address(this)) revert ZeroAddress();
        sortedVaults = ThalerSortedVaults(_sorted);
    }

    // ── Debt ceiling, during the bootstrap window only ───────────────────────

    /// @notice True once `debtCeiling` is frozen for good — whether sealed by
    ///         hand or simply because the window ran out.
    function ceilingFrozen() public view returns (bool) {
        return ceilingSealed || block.timestamp > ceilingWindowEnds;
    }

    /// @notice LOWER the ceiling. Takes effect immediately and needs no delay.
    /// @dev    The asymmetry is the point. Lowering can only ever refuse NEW
    ///         debt: it does not touch an existing position, cannot make one
    ///         unsafe, cannot trigger a liquidation and cannot block a repay, a
    ///         withdrawal, a redemption or a close. There is nothing for a
    ///         timelock to protect anyone from, and making a borrower wait
    ///         seven days to tighten a limit in a crisis would be worse than
    ///         the risk it guards against. Raising is the dangerous direction,
    ///         and that one waits.
    function lowerDebtCeiling(uint256 newCeiling) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (ceilingFrozen()) revert CeilingFrozen();
        if (newCeiling == 0) revert ZeroAmount();
        if (newCeiling >= debtCeiling) revert InvalidCeiling();

        debtCeiling = newCeiling;
        _clearPendingCeiling();
        emit DebtCeilingChanged(newCeiling);
    }

    function _clearPendingCeiling() internal {
        delete pendingCeiling;
        delete pendingCeilingReadyAt;
    }

    /// @notice Propose a RAISE. Executable after CEILING_RAISE_DELAY and only
    ///         inside CEILING_EXECUTION_WINDOW after that.
    /// @dev    The proposal must be able to RIPEN AND BE EXECUTED before the
    ///         window shuts, so the deployer cannot queue a change on day 89
    ///         and land it after the power was supposed to have expired.
    function proposeDebtCeilingRaise(uint256 newCeiling) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (ceilingFrozen()) revert CeilingFrozen();
        if (newCeiling <= debtCeiling) revert InvalidCeiling();
        if (newCeiling > MAX_DEBT_CEILING) revert InvalidCeiling();
        if (block.timestamp + CEILING_RAISE_DELAY + CEILING_EXECUTION_WINDOW > ceilingWindowEnds) {
            revert CeilingFrozen();
        }

        pendingCeiling = newCeiling;
        pendingCeilingReadyAt = block.timestamp + CEILING_RAISE_DELAY;
        emit DebtCeilingRaiseProposed(newCeiling, pendingCeilingReadyAt);
    }

    /// @notice Execute a ripe raise. Permissionless: the timelock is the
    ///         protection, and whoever pays the gas changes nothing about what
    ///         the deployer already committed to in public.
    function executeDebtCeilingRaise() external {
        if (ceilingFrozen()) revert CeilingFrozen();
        uint256 readyAt = pendingCeilingReadyAt;
        if (readyAt == 0) revert InvalidCeiling();
        if (block.timestamp < readyAt) revert InvalidCeiling();
        if (block.timestamp > readyAt + CEILING_EXECUTION_WINDOW) revert InvalidCeiling();

        uint256 newCeiling = pendingCeiling;
        // Re-checked at execution: a lowering may have moved the floor under it.
        if (newCeiling <= debtCeiling || newCeiling > MAX_DEBT_CEILING) revert InvalidCeiling();

        debtCeiling = newCeiling;
        _clearPendingCeiling();
        emit DebtCeilingChanged(newCeiling);
    }

    /// @notice Give up the power early and for ever, cancelling anything queued.
    function sealDebtCeiling() external {
        if (msg.sender != deployer) revert NotDeployer();
        if (ceilingSealed) revert CeilingFrozen();

        ceilingSealed = true;
        _clearPendingCeiling();
        emit DebtCeilingSealed(debtCeiling);
    }

    receive() external payable {
        // Only the WPLS contract unwrapping on our behalf. Anything else would
        // be collateral nobody has a claim on.
        if (msg.sender != address(wpls)) revert OnlyWPLS();
    }

    // ── Interest ─────────────────────────────────────────────────────────────

    /// @notice Debt per share, 1e18-scaled. A PURE FUNCTION OF TIME: it depends
    ///         on nothing anyone can influence, carries no path dependence, and
    ///         needs no storage write to stay current. Simple rather than
    ///         compound interest, which over any realistic horizon at 1% is a
    ///         difference of basis points and buys exactness in return.
    function debtIndex() public view returns (uint256) {
        unchecked {
            return PRECISION + (PRECISION * INTEREST_BPS * (block.timestamp - genesis))
                / (SECONDS_PER_YEAR * 10_000);
        }
    }

    function totalDebt() public view returns (uint256) {
        return Math.mulDiv(totalDebtShares, debtIndex(), PRECISION);
    }

    /// @notice Debt as of the last interest realization. Every unit of THIS
    ///         must have a THLR in existence to settle it; interest accrued
    ///         since is not yet minted, and every settlement path realizes
    ///         before it touches a position.
    function realizedDebt() public view returns (uint256) {
        return Math.mulDiv(totalDebtShares, lastRealizedIndex, PRECISION);
    }

    function debtOf(address user) public view returns (uint256) {
        return Math.mulDiv(vaults[user].debtShares, debtIndex(), PRECISION);
    }

    /// @dev Shares for an amount of debt being CREATED. Rounded down, so a
    ///      borrower is never recorded as owing more than was minted to them
    ///      and the token supply always covers the debt it represents.
    function _sharesForDebt(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, PRECISION, debtIndex());
    }

    /// @dev Shares for an amount of debt being EXTINGUISHED. Rounded UP, so a
    ///      payment always cancels at least as much debt as the THLR it burned.
    ///      Rounding this down instead loses a wei of debt relief per partial
    ///      payment, and over many payments the supply drifts below the debt it
    ///      has to settle — the same shortfall the minting fix above closes,
    ///      arriving by a slower road.
    function _sharesForDebtCeil(uint256 amount) internal view returns (uint256) {
        return Math.mulDiv(amount, PRECISION, debtIndex(), Math.Rounding.Ceil);
    }

    /// @notice Turn interest accrued since the last call into real THLR for
    ///         Stability Pool depositors. Permissionless and O(1).
    /// @dev    MUST run before any change to `totalDebtShares`. The amount owed
    ///         is `shares x indexDelta`, which is only correct when the share
    ///         count held steady across the whole interval — so the interval is
    ///         closed before the count moves, never after.
    function realizeInterest() public {
        uint256 idx = debtIndex();
        uint256 prev = lastRealizedIndex;
        if (idx <= prev) return;
        lastRealizedIndex = idx;

        uint256 shares = totalDebtShares;
        if (shares == 0) return;

        // The DIFFERENCE OF THE TWO FLOORS, not the floor of the difference.
        // `totalDebt()` is itself `floor(shares * index / 1e18)`, so this is
        // exactly how much debt grew — no remainder is discarded and none has
        // to be carried. Computing `floor(shares * (idx - prev) / 1e18)`
        // instead silently drops a wei per realization, and the supply drifts
        // below the debt it has to settle: sixty one-second realizations on a
        // 5.1 THLR loan were already four wei short.
        uint256 interest =
            Math.mulDiv(shares, idx, PRECISION) - Math.mulDiv(shares, prev, PRECISION);
        if (interest == 0) return;
        _distributeFee(interest);
        emit InterestRealized(interest, prev, idx);
    }

    // ── Capacity ─────────────────────────────────────────────────────────────

    function effectiveDebtCeiling() public view returns (uint256) {
        uint256 dynamicCap = oracle.maxSafeDebt();
        uint256 hardCap = debtCeiling;
        return dynamicCap < hardCap ? dynamicCap : hardCap;
    }

    function vaultCap() public view returns (uint256) {
        return oracle.maxSafeDebt() / MAX_VAULTS_AT_CAP;
    }

    // ── Price ────────────────────────────────────────────────────────────────

    /// @notice The oracle's conservative price, advancing its state.
    ///
    /// @dev There is deliberately NO second rate limiter here. Wrapping the
    ///      oracle in a vault-level tolerance with its own remembered price -
    ///      say 10%, holding back any larger jump for an hour on the way down -
    ///      looks like defence in depth and is the opposite.
    ///
    ///      Two rate limiters in series do not make a price safer; they make it
    ///      older. The oracle already bounds how fast the committed price may
    ///      move (the staircase), bounds how far many small moves may add up
    ///      (the drift check), and bounds the stale fallback to +/-15% of the
    ///      committed price. Everything reaching here has already passed all
    ///      three. Holding it back again only means the vault prices positions
    ///      off a number the oracle has itself superseded — and in the DOWN
    ///      direction that is precisely how bad debt forms: for the length of
    ///      the vault's own cooldown a vault that is genuinely below the
    ///      liquidation ratio reports that it is not, and no liquidator can
    ///      touch it. That failure has been observed in production on this
    ///      design, which is why the second limiter is absent rather than
    ///      merely unused.
    ///
    ///      Where the price is unavailable this returns zero rather than
    ///      substituting a remembered one. Callers divide on that honestly:
    ///      actions that REDUCE risk (adding collateral, repaying) need no
    ///      price and continue to work, while actions that INCREASE it
    ///      (borrowing, withdrawing) fail closed.
    /// @notice The price used to decide how much debt a position may carry.
    ///         The lower of the committed price and any price a confirmation
    ///         is currently holding out for.
    ///
    /// @dev    WHY THIS EXISTS, AND WHY ONLY HERE.
    ///
    ///         The oracle is deliberately sticky: it will not commit to a
    ///         large move until the market has held it. That stickiness is
    ///         there to protect EXISTING borrowers from being liquidated on a
    ///         wick. It was never meant to let NEW debt be issued against a
    ///         price the market has already left behind, and with the
    ///         freshness clock now keyed off `medianAge()` rather than the
    ///         committed price, a maintained oracle stays "fresh" for the
    ///         whole of a confirmation — so minting would otherwise run at the
    ///         stale value for up to MAX_CONFIRMATION_FREEZE.
    ///
    ///         Taking the MINIMUM is what makes this safe to read from an
    ///         unconfirmed value: pushing the pending target in either
    ///         direction can only lower the price this returns, so the single
    ///         thing an attacker can buy is a borrowing limit that is too
    ///         TIGHT. The same shape as Gearbox's "Safe Price = lower of the
    ///         two feeds" and Angle's per-collateral mint deviation gate.
    ///
    ///         Not used on the redemption path. There a lower price pays out
    ///         MORE collateral per THLR, so reading an unconfirmed target
    ///         would hand a manipulator an immediate payout with no staircase
    ///         to sit through. Redemptions price off the committed value only.
    function _conservativePrice() internal returns (uint256 p) {
        p = _safeMintPrice();
        uint256 t = oracle.pendingTarget();
        if (t != 0 && t < p) p = t;
    }

    function _safeMintPrice() internal returns (uint256 p) {
        try oracle.getPriceWithTimestamp() returns (uint256 _p, uint256) {
            p = _p;
        } catch {
            (p,) = oracle.peekPriceView();
            emit OracleFallbackUsed(p);
        }
    }

    function _priceView() internal view returns (uint256) {
        (uint256 p,) = oracle.peekPriceView();
        return p;
    }

    /// @notice Price for liquidation eligibility and rewards.
    function _liquidationPrice() internal returns (uint256 price, bool isSpot) {
        (uint256 p, bool spot) = oracle.getLiquidationPrice();
        if (spot && p > 0) return (p, true);
        return (_safeMintPrice(), false);
    }

    function _liquidationPriceView() internal view returns (uint256 price, bool isSpot) {
        (uint256 p, bool spot) = oracle.getLiquidationPrice();
        if (spot && p > 0) return (p, true);
        return (_priceView(), false);
    }

    // ── Health ───────────────────────────────────────────────────────────────

    /// @notice Whether the system will allow new debt right now.
    /// @dev    Freshness is `medianAge()`, not the age of the committed price.
    function isUXSafe() public view returns (bool) {
        (uint256 p,) = oracle.peekPriceView();
        if (p == 0) return false;
        if (oracle.medianAge() > MAX_MEDIAN_AGE) return false;
        return systemHealth() >= MIN_SYSTEM_HEALTH;
    }

    function isOracleDead() public view returns (bool) {
        return oracle.medianAge() > ORACLE_DEAD_THRESHOLD;
    }

    function systemHealth() public view returns (uint256) {
        uint256 debt = totalDebt();
        if (debt == 0) return type(uint256).max;
        return Math.mulDiv(totalCollateral * 100, _priceView(), debt * PRECISION);
    }

    function collateralRatio(address user) public view returns (uint256) {
        uint256 debt = debtOf(user);
        if (debt == 0) return type(uint256).max;
        return Math.mulDiv(vaults[user].collateral * 100, _priceView(), debt * PRECISION);
    }

    /// @notice Collateral per unit of debt, free of both price and the interest
    ///         index. The ordering key for ThalerSortedVaults.
    function nominalCollateralRatio(address user) public view returns (uint256) {
        Vault storage v = vaults[user];
        if (v.debtShares == 0) return type(uint256).max;
        return Math.mulDiv(v.collateral, NICR_PRECISION, v.debtShares);
    }

    function _isSafeAt(uint256 col, uint256 debt, uint256 price) internal pure returns (bool) {
        if (debt == 0) return true;
        return Math.mulDiv(col * 100, price, PRECISION) >= debt * COLLATERAL_RATIO;
    }

    function _ratioAt(uint256 col, uint256 debt, uint256 price) internal pure returns (uint256) {
        if (debt == 0) return type(uint256).max;
        return Math.mulDiv(col * 100, price, debt * PRECISION);
    }

    // ── Position bookkeeping ─────────────────────────────────────────────────

    /// @dev Keeps ThalerSortedVaults in step with a position that just changed.
    ///      Called AFTER the vault's own storage is final, because the list
    ///      reads the NICR back rather than taking it on trust.
    ///
    ///      A vault with debt and no collateral is removed from the list
    ///      entirely: it has no defined rank, nothing for a redemption to take,
    ///      and leaving it at the tail would make it a permanent redemption
    ///      target that can never be satisfied. It becomes bad debt instead.
    function _syncList(address user, address prevHint, address nextHint) internal {
        Vault storage v = vaults[user];
        bool present = sortedVaults.contains(user);

        if (v.debtShares == 0 || v.collateral == 0) {
            if (present) sortedVaults.remove(user);
            return;
        }
        if (present) {
            // With no hint supplied, the node's CURRENT neighbours are the best
            // available starting point: every operation here moves a vault a
            // short distance, so the search from its old position is short.
            // Without this, an unhinted re-insert restarts from the safest end
            // of the whole list and costs O(n).
            if (prevHint == address(0) && nextHint == address(0)) {
                prevHint = sortedVaults.getPrev(user);
                nextHint = sortedVaults.getNext(user);
            }
            sortedVaults.reInsert(user, prevHint, nextHint);
        } else {
            sortedVaults.insert(user, prevHint, nextHint);
        }
    }

    /// @dev Shares representing at least MIN_DEBT of nominal debt.
    function _minShares() internal view returns (uint256) {
        return Math.mulDiv(MIN_DEBT, PRECISION, debtIndex(), Math.Rounding.Ceil);
    }

    /// @dev Shares to remove when settling `amount` of a position's debt, with
    ///      the remainder required to be either nothing or a usable position.
    ///
    ///      The check is on the RESULTING SHARES, not on `debt - amount`. Burn
    ///      paths round shares up, so they cancel slightly more debt than the
    ///      THLR they consume — and a nominal check that said "this leaves
    ///      exactly MIN_DEBT" could therefore leave MIN_DEBT minus a wei. That
    ///      is a dust position by the only definition that matters, the one the
    ///      rest of the contract enforces.
    function _sharesToRemove(uint256 vaultShares, uint256 debt, uint256 amount)
        internal
        view
        returns (uint256 shares)
    {
        shares = amount >= debt ? vaultShares : _sharesForDebtCeil(amount);
        if (shares > vaultShares) shares = vaultShares;
        uint256 left = vaultShares - shares;
        if (left != 0 && Math.mulDiv(left, debtIndex(), PRECISION) < MIN_DEBT) {
            revert DebtBelowMinimum();
        }
    }

    /// @dev A vault either carries no debt or carries at least MIN_DEBT. Dust
    ///      positions are not worth a liquidator's gas and clog the ordering.
    function _requireValidDebt(address user) internal view {
        uint256 shares = vaults[user].debtShares;
        if (shares == 0) return;
        if (Math.mulDiv(shares, debtIndex(), PRECISION) < MIN_DEBT) revert DebtBelowMinimum();
    }

    /// @dev The auction clock must stop the moment a vault is no longer
    ///      liquidatable, however it recovered. Clearing it only after a
    ///      liquidation leaves a vault rescued by a deposit or a price rise
    ///      carrying a running clock, and hands the next liquidator a matured
    ///      bonus it did nothing to earn.
    function _clearAuctionClockIfSafe(address user, uint256 price) internal {
        Vault storage v = vaults[user];
        if (v.undercollateralizedSince == 0) return;
        if (v.debtShares == 0) {
            v.undercollateralizedSince = 0;
            return;
        }
        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (_ratioAt(v.collateral, debt, price) >= LIQUIDATION_RATIO) {
            v.undercollateralizedSince = 0;
        }
    }

    function _sendPLS(address to, uint256 amount) internal {
        IWPLS(address(wpls)).withdraw(amount);
        (bool ok,) = payable(to).call{ value: amount }("");
        if (!ok) revert TransferFailed();
    }

    // ── Collateral in ────────────────────────────────────────────────────────

    function depositPLS(address prevHint, address nextHint) external payable nonReentrant {
        if (msg.value < MIN_ACTION_AMOUNT) revert AmountTooSmall();
        IWPLS(address(wpls)).deposit{ value: msg.value }();
        _addCollateral(msg.sender, msg.value, prevHint, nextHint);
    }

    function depositWPLS(uint256 amount, address prevHint, address nextHint) external nonReentrant {
        if (amount < MIN_ACTION_AMOUNT) revert AmountTooSmall();
        wpls.safeTransferFrom(msg.sender, address(this), amount);
        _addCollateral(msg.sender, amount, prevHint, nextHint);
    }

    function _addCollateral(address user, uint256 amount, address prevHint, address nextHint)
        internal
    {
        Vault storage v = vaults[user];
        v.collateral += amount;
        v.lastDepositTime = uint64(block.timestamp);
        totalCollateral += amount;

        _syncList(user, prevHint, nextHint);
        _clearAuctionClockIfSafe(user, _priceView());
        emit Deposit(user, amount);
    }

    // ── Debt out ─────────────────────────────────────────────────────────────

    /// @notice Borrow THLR against collateral already deposited.
    function mint(uint256 amount, address prevHint, address nextHint) external nonReentrant {
        _increaseDebt(msg.sender, amount, prevHint, nextHint);
    }

    /// @notice Deposit PLS and borrow against it in one call, targeting
    ///         AUTO_MINT_RATIO.
    /// @dev    Routed through the same `_increaseDebt` as `mint`. This is the
    ///         convenience path, and so exactly the one that must not have a
    ///         gate list of its own - see header item 4.
    function depositAndMintPLS(address prevHint, address nextHint) external payable nonReentrant {
        if (msg.value < MIN_ACTION_AMOUNT) revert AmountTooSmall();
        IWPLS(address(wpls)).deposit{ value: msg.value }();
        _addCollateral(msg.sender, msg.value, prevHint, nextHint);

        uint256 price = _conservativePrice();
        uint256 valueUSD = Math.mulDiv(msg.value, price, PRECISION);
        uint256 mintAmount = (valueUSD * 100) / AUTO_MINT_RATIO;
        if (mintAmount == 0) revert AmountTooSmall();

        _increaseDebt(msg.sender, mintAmount, prevHint, nextHint);
    }

    /// @notice THE one path by which system debt grows. Every gate lives here
    ///         exactly once, so no entry point can be added later that quietly
    ///         skips one.
    function _increaseDebt(address user, uint256 amount, address prevHint, address nextHint)
        internal
    {
        if (amount == 0) revert ZeroAmount();
        if (!isUXSafe()) revert SystemNotSafe();

        realizeInterest();

        uint256 price = _conservativePrice();
        if (price == 0) revert PriceUnavailable();

        Vault storage v = vaults[user];
        uint256 newDebt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION) + amount;

        if (totalDebt() + amount > effectiveDebtCeiling()) revert DebtCeilingReached();
        if (newDebt > vaultCap()) revert VaultCapReached();
        if (newDebt < MIN_DEBT) revert DebtBelowMinimum();
        if (!_isSafeAt(v.collateral, newDebt, price)) revert InsufficientCollateral();

        uint256 shares = _sharesForDebt(amount);
        if (shares == 0) revert AmountTooSmall();

        // MIN_DEBT has to bind on the debt that will actually EXIST after the
        // share conversion, not on the nominal amount asked for. `_sharesForDebt`
        // floors — it must, so that supply is never short of debt — so once the
        // index has grown past 1.0, a mint of exactly MIN_DEBT lands one wei
        // UNDER it, and the check written to prevent dust positions creates one.
        //
        // The nominal check above is kept as a cheap early-out (nominal is
        // always >= realized, so it can only reject sooner, never later). This
        // is the one that is load-bearing.
        //
        // Same class as the trim-path defect from review round 2. That fix
        // moved the trim onto `_minShares()`; it did not cover the mint path,
        // and an index of exactly 1.0 hides the difference, which is why 334
        // tests passed over it.
        if (Math.mulDiv(v.debtShares + shares, debtIndex(), PRECISION) < MIN_DEBT) {
            revert DebtBelowMinimum();
        }

        v.debtShares += shares;
        totalDebtShares += shares;

        _syncList(user, prevHint, nextHint);
        thaler.mint(user, amount);
        emit Mint(user, amount);
    }

    // ── Debt in ──────────────────────────────────────────────────────────────

    /// @notice Repay THLR. Pass an amount at or above the outstanding debt to
    ///         clear it completely.
    /// @dev    Takes the THLR through `burnFrom`, so the borrower must have
    ///         approved this vault. That is the price of the token refusing to
    ///         let any vault burn a balance it was never granted rights over —
    ///         the approval is the grant. THLR implements EIP-2612, so a
    ///         front-end can bundle it into a single transaction.
    function repay(uint256 amount, address prevHint, address nextHint) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        realizeInterest();

        Vault storage v = vaults[msg.sender];
        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (debt == 0) revert NoDebt();

        uint256 pay = amount > debt ? debt : amount;
        uint256 shares = pay == debt ? v.debtShares : _sharesForDebtCeil(pay);
        if (shares > v.debtShares) shares = v.debtShares;

        v.debtShares -= shares;
        totalDebtShares -= shares;

        thaler.burnFrom(msg.sender, pay);

        _requireValidDebt(msg.sender);
        _syncList(msg.sender, prevHint, nextHint);
        _clearAuctionClockIfSafe(msg.sender, _priceView());
        emit Repay(msg.sender, pay);
    }

    // ── Collateral out ───────────────────────────────────────────────────────

    function withdrawPLS(uint256 amount, address prevHint, address nextHint) external nonReentrant {
        uint256 sent = _removeCollateral(msg.sender, amount, prevHint, nextHint);
        _sendPLS(msg.sender, sent);
    }

    function withdrawWPLS(uint256 amount, address prevHint, address nextHint)
        external
        nonReentrant
    {
        uint256 sent = _removeCollateral(msg.sender, amount, prevHint, nextHint);
        wpls.safeTransfer(msg.sender, sent);
    }

    function _removeCollateral(address user, uint256 amount, address prevHint, address nextHint)
        internal
        returns (uint256)
    {
        Vault storage v = vaults[user];
        if (amount == 0) revert ZeroAmount();
        if (amount > v.collateral) revert InsufficientCollateral();
        if (block.timestamp <= uint256(v.lastDepositTime) + WITHDRAW_COOLDOWN) {
            revert WithdrawCooldown();
        }

        realizeInterest();

        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        uint256 price = debt > 0 ? _conservativePrice() : 0;

        // ── FRESHNESS, ON THE SAME TERMS AS MINTING ─────────────────────────
        //
        // Taking collateral out from under live debt is risk-increasing in
        // exactly the way minting against it is, so it has to answer to the
        // same freshness rule. Minting is gated on `isUXSafe()`; this is NOT,
        // because `isUXSafe()` also requires MIN_SYSTEM_HEALTH, and refusing a
        // healthy borrower their own surplus collateral because OTHER vaults
        // are stressed traps people for no gain to anybody. Freshness only.
        //
        // Checked AFTER `_conservativePrice()`, which is deliberate and is
        // what keeps this invisible in normal operation: that call advances
        // the oracle, so when the pools are healthy the median it just took is
        // seconds old and the gate passes without the caller noticing. It
        // fires only when the oracle genuinely cannot see the market — too few
        // pools over MIN_RESERVE_USD, or every pool's last trade beyond
        // MAX_PRICE_AGE — in which case `lastPrice` is a frozen number that
        // forms no pending target, and `_conservativePrice()` has nothing
        // conservative left to take the minimum against.
        //
        // Repayment and deposits stay open at all times. They reduce risk, and
        // an outage must never be able to trap a borrower who wants out.
        if (debt > 0 && oracle.medianAge() > MAX_MEDIAN_AGE) revert PriceTooStale();

        v.collateral -= amount;
        totalCollateral -= amount;

        if (debt > 0 && !_isSafeAt(v.collateral, debt, price)) revert InsufficientCollateral();

        _syncList(user, prevHint, nextHint);
        emit Withdraw(user, amount);
        return amount;
    }

    /// @notice Repay everything outstanding and take all collateral back.
    function closeVault() external nonReentrant {
        realizeInterest();

        Vault storage v = vaults[msg.sender];
        uint256 col = v.collateral;
        if (col == 0 && v.debtShares == 0) revert NothingToWithdraw();
        if (block.timestamp <= uint256(v.lastDepositTime) + WITHDRAW_COOLDOWN) {
            revert WithdrawCooldown();
        }

        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (debt > 0) {
            totalDebtShares -= v.debtShares;
            v.debtShares = 0;
            thaler.burnFrom(msg.sender, debt);
        }

        v.collateral = 0;
        totalCollateral -= col;
        v.undercollateralizedSince = 0;

        if (sortedVaults.contains(msg.sender)) sortedVaults.remove(msg.sender);

        if (col > 0) _sendPLS(msg.sender, col);
        emit Repay(msg.sender, debt);
        emit VaultClosed(msg.sender, col);
    }

    /// @notice Take collateral left over after a redemption or full liquidation
    ///         closed your vault.
    function claimCollateralSurplus() external nonReentrant {
        uint256 amount = collateralSurplus[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        collateralSurplus[msg.sender] = 0;
        // The bucket total must fall with the balance it describes. Omitting
        // this left `totalCollateralSurplus` claiming collateral that had
        // already been paid out, which is exactly the silent drift the
        // collateral-accounting invariant exists to catch.
        totalCollateralSurplus -= amount;
        _sendPLS(msg.sender, amount);
        emit CollateralSurplusClaimed(msg.sender, amount);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  STABILITY POOL
    //
    //  Liquity's product-sum accounting, ported and diffed against the
    //  reference rather than re-derived. `P` shrinks
    //  multiplicatively on every loss the pool absorbs and grows on every fee
    //  it earns; `S` accumulates the collateral-gain rate per epoch and scale.
    //  A depositor's balance is their deposit scaled by how far P has moved
    //  since their snapshot, so payouts are exactly pro-rata with no iteration
    //  over depositors — which is what lets the pool hold a billion dollars
    //  across any number of participants for the same gas.
    // ═══════════════════════════════════════════════════════════════════════

    function provideToStabilityPool(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        realizeInterest();
        _harvestAndSnapshot(msg.sender);

        IERC20(address(thaler)).safeTransferFrom(msg.sender, address(this), amount);

        stabilityDeposits[msg.sender] += amount;
        totalStabilityDeposits += amount;
        // After the deposit lands, so the effective claim is non-zero.
        _countDepositor(msg.sender);
        stabilityDepositTime[msg.sender] = block.timestamp;

        emit StabilityDeposit(msg.sender, amount);
    }

    /// @notice Withdraw up to `amount` of your compounded deposit, and take any
    ///         collateral gain with it.
    /// @dev    Harvesting and THEN requiring a non-zero compounded deposit
    ///         makes a depositor whose deposit was entirely consumed by
    ///         liquidations hit that revert and roll back their own
    ///         collateral payout. The gain belongs to them whether or not any
    ///         deposit survived, so nothing here can revert on its account.
    function withdrawFromStabilityPool(uint256 amount) external nonReentrant {
        if (stabilityDeposits[msg.sender] == 0) revert NoDeposit();
        if (block.timestamp < stabilityDepositTime[msg.sender] + SP_WITHDRAW_COOLDOWN) {
            revert StabilityCooldown();
        }
        realizeInterest();
        _harvestAndSnapshot(msg.sender);

        uint256 remaining = stabilityDeposits[msg.sender];
        if (remaining == 0) {
            // Wiped out by liquidations; the gain has just been paid.
            _uncountDepositor(msg.sender);
            return;
        }

        uint256 take = amount > remaining ? remaining : amount;
        if (take == 0) return;

        stabilityDeposits[msg.sender] = remaining - take;
        if (remaining == take) _uncountDepositor(msg.sender);
        totalStabilityDeposits -= take;

        IERC20(address(thaler)).safeTransfer(msg.sender, take);
        emit StabilityWithdraw(msg.sender, take);
    }

    /// @notice Take your collateral gain without touching your deposit.
    function claimCollateralGain() external nonReentrant {
        if (stabilityDeposits[msg.sender] == 0) revert NoDeposit();
        realizeInterest();
        _harvestAndSnapshot(msg.sender);
        // The harvest rewrites the recorded deposit to its compounded value,
        // which liquidations may have taken to zero.
        if (stabilityDeposits[msg.sender] == 0) _uncountDepositor(msg.sender);
    }

    /// @dev Every effect lands before the collateral is sent. Re-entry is
    ///      already impossible — each caller is `nonReentrant` — but the
    ///      snapshot used to be written AFTER the transfer, which left a window
    ///      during which an observer reading `getDepositorCollateralGain` saw
    ///      the new deposit against the old snapshot and so a gain that had
    ///      already been paid. Nothing here can exploit that; a contract
    ///      integrating with Thaler and reading it mid-transfer could.
    /// @dev Idempotent within an epoch: counting an address already counted
    ///      in this one does nothing.
    function _countDepositor(address a) internal {
        uint256 e = uint256(currentEpoch) + 1;
        if (countedEpoch[a] != e) {
            countedEpoch[a] = e;
            stabilityDepositorCount++;
        }
    }

    /// @dev Only ever removes a membership this epoch actually holds, so an
    ///      address carrying a record from a wiped epoch cannot decrement a
    ///      count it was never part of — and the count cannot underflow.
    function _uncountDepositor(address a) internal {
        if (countedEpoch[a] == uint256(currentEpoch) + 1) {
            countedEpoch[a] = 0;
            stabilityDepositorCount--;
        }
    }

    function _harvestAndSnapshot(address depositor) internal {
        uint256 gain;
        if (stabilityDeposits[depositor] > 0) {
            gain = _collateralGain(depositor);
            stabilityDeposits[depositor] = _compoundedDeposit(depositor);
            if (gain > stabilityPoolCollateral) gain = stabilityPoolCollateral;
            stabilityPoolCollateral -= gain;
        }

        depositSnapshots[depositor] = StabilitySnapshot({
            P: P,
            S: epochToScaleToSum[currentEpoch][currentScale],
            scale: currentScale,
            epoch: currentEpoch
        });

        if (gain > 0) {
            _sendPLS(depositor, gain);
            emit CollateralGainWithdrawn(depositor, gain);
        }
    }

    function _compoundedDeposit(address depositor) internal view returns (uint256) {
        uint256 initial = stabilityDeposits[depositor];
        if (initial == 0) return 0;
        StabilitySnapshot memory snap = depositSnapshots[depositor];
        if (snap.P == 0) return 0;
        if (snap.epoch < currentEpoch) return 0;

        uint128 scaleDiff = currentScale - snap.scale;
        uint256 compounded;
        if (scaleDiff == 0) {
            compounded = Math.mulDiv(initial, P, snap.P);
        } else if (scaleDiff == 1) {
            compounded = Math.mulDiv(initial, P, snap.P) / SCALE_FACTOR;
        } else {
            return 0;
        }
        if (compounded < 1e9) return 0;
        return compounded;
    }

    function _collateralGain(address depositor) internal view returns (uint256) {
        uint256 initial = stabilityDeposits[depositor];
        if (initial == 0) return 0;
        StabilitySnapshot memory snap = depositSnapshots[depositor];
        if (snap.P == 0) return 0;

        uint128 gainEpoch = snap.epoch < currentEpoch ? snap.epoch : currentEpoch;
        uint256 firstPortion = epochToScaleToSum[gainEpoch][snap.scale] - snap.S;
        uint256 secondPortion = epochToScaleToSum[gainEpoch][snap.scale + 1] / SCALE_FACTOR;

        return Math.mulDiv(initial, firstPortion + secondPortion, snap.P) / PRECISION;
    }

    function getCompoundedStabilityDeposit(address d) external view returns (uint256) {
        return _compoundedDeposit(d);
    }

    function getDepositorCollateralGain(address d) external view returns (uint256) {
        return _collateralGain(d);
    }

    /// @dev Applies a liquidation loss to the pool: burns `debtToOffset` of the
    ///      pool's own THLR and credits `collToAdd` of collateral to depositors.
    function _offset(uint256 debtToOffset, uint256 collToAdd) internal {
        uint256 deposits = totalStabilityDeposits;
        if (deposits == 0 || debtToOffset == 0) return;

        uint256 collNumerator = collToAdd * PRECISION + lastCollateralError_Offset;
        uint256 collGainPerUnit = collNumerator / deposits;
        lastCollateralError_Offset = collNumerator - (collGainPerUnit * deposits);

        uint256 debtNumerator = debtToOffset * PRECISION + lastDebtLossError_Offset;
        uint256 lossPerUnit = debtNumerator / deposits;
        if (lossPerUnit > PRECISION) lossPerUnit = PRECISION;
        lastDebtLossError_Offset = debtNumerator - (lossPerUnit * deposits);

        uint256 newProductFactor = PRECISION - lossPerUnit;

        uint128 epochCached = currentEpoch;
        uint128 scaleCached = currentScale;
        uint256 pCached = P;

        // Deliberately NOT divided by PRECISION here: collGainPerUnit and P are
        // both PRECISION-scaled, and the read side divides by the snapshot P
        // and by PRECISION once each. Matches the reference algorithm.
        epochToScaleToSum[epochCached][scaleCached] += collGainPerUnit * pCached;

        uint256 newP;
        if (newProductFactor == 0) {
            currentEpoch = epochCached + 1;
            currentScale = 0;
            newP = PRECISION;

            // Every deposit is worth zero at this instant, so nobody holds a
            // THLR claim on the pool any more and the count must say so.
            // Without this it stays high for ever — none of those depositors
            // has to come back and zero their own record — and residue could
            // never be settled again, which is a liveness defect even though
            // it errs toward safety. Collateral gains are NOT affected: they
            // live in `stabilityPoolCollateral` against each depositor's
            // snapshot, and `absorbPoolResidue()` cannot touch them.
            stabilityDepositorCount = 0;

            emit StabilityPoolEmptied(currentEpoch);
        } else if ((pCached * newProductFactor) / PRECISION < SCALE_FACTOR) {
            // ── TWO INCREMENTS, NOT ONE, AND THE SECOND IS LOAD-BEARING ─────
            // One increment is not always enough. If P is already near the
            // bottom of its band when a near-total offset lands, multiplying
            // by SCALE_FACTOR leaves it STILL below the floor, and this
            // branch — in the form it had, with a single increment — simply
            // wrote that value and moved on.
            //
            // Measured, from an ordinary starting state and three offsets
            // that each consumed all but a 1e-18 fraction of the pool:
            // P went 1e18 -> 1e9 -> 2 -> 0. At zero the pool is finished:
            // `_compoundedDeposit` returns 0 on `snap.P == 0`, every later
            // depositor snapshots P = 0, and so every later deposit is
            // unrecoverable while `totalStabilityDeposits` goes on counting
            // it. Nothing resets P either — `currentEpoch` advances only on an
            // EXACT pool-emptying, and `debtToOffset` is floored, so that
            // equality is a knife-edge the loss path rounds straight past.
            //
            // The reference fixed this in March 2025 (liquity/dev 82e2a886cb,
            // "Make sure P cannot go below 1e9", and 288f500d69). This port
            // was taken from the 2021 code and inherited the bug with it,
            // which is the general hazard of porting: a battle-tested
            // algorithm is only as tested as the revision you copied.
            //
            // A second increment is sufficient and a third can never be
            // needed, because PRECISION == SCALE_FACTOR^2: the second form
            // below reduces to `pCached * newProductFactor`, which with
            // `pCached >= SCALE_FACTOR` and `newProductFactor >= 1` cannot
            // land under SCALE_FACTOR. That is what keeps P off zero, so the
            // guard beneath it should never fire.
            newP = (pCached * newProductFactor * SCALE_FACTOR) / PRECISION;
            uint128 newScale = scaleCached + 1;
            if (newP < SCALE_FACTOR) {
                newP = (pCached * newProductFactor * SCALE_FACTOR * SCALE_FACTOR) / PRECISION;
                newScale = scaleCached + 2;
            }
            currentScale = newScale;
        } else {
            newP = (pCached * newProductFactor) / PRECISION;
        }
        if (newP == 0) revert ProductUnderflow();
        P = newP;

        totalStabilityDeposits = deposits - debtToOffset;
        stabilityPoolCollateral += collToAdd;

        thaler.burn(debtToOffset);
        emit StabilityPoolOffset(debtToOffset, collToAdd);
    }

    /// @dev Pays fee revenue to depositors as auto-compounding yield. The
    ///      mirror image of `_offset`: a gain, so P grows rather than shrinks,
    ///      and no scale or epoch handling is needed because growth cannot
    ///      underflow P the way repeated losses can.
    function _distributeFee(uint256 feeAmount) internal {
        if (feeAmount == 0) return;

        // ── MINTED UNCONDITIONALLY, AND THAT IS THE POINT ──────────────────
        // Interest is added to what borrowers OWE the moment it accrues. If the
        // matching THLR is not created at the same moment, the system's debt
        // permanently exceeds the tokens that exist to settle it, and the
        // shortfall never goes away: borrowers can repay each other's debt by
        // passing the same tokens around, but the last of them cannot clear
        // theirs at any price, because the THLR to do it was never minted.
        //
        // Crediting this to `surplusBuffer` WITHOUT minting whenever the
        // Stability Pool is empty is the natural-looking shortcut, and the
        // pool is emptiest exactly when a protocol is new and every borrower
        // is early. Measured: one year on a single 1,000 THLR loan produces
        // 1,005 of debt against 1,000 tokens in existence.
        //
        // The tokens are held by this contract and tracked by `surplusBuffer`
        // until there are depositors to pay them to, or bad debt to burn them
        // against.
        thaler.mint(address(this), feeAmount);

        // ── THE RETAINED SLICE ──────────────────────────────────────────────
        // Taken BEFORE the pool-is-empty branch, deliberately. Routing the cut
        // only while there are depositors would build no reserve at all during
        // the period that needs one most: a new protocol with an empty pool and
        // every borrower early. The reserve's share does not depend on whether
        // anyone happens to be staking.
        //
        // `cut` can never consume the whole fee, because it is 25% of it, so
        // the routing below always has something to route.
        uint256 cut = (feeAmount * RESERVE_CUT_BPS) / 10_000;
        if (cut > 0) {
            uint256 cap = lossReserveCap();
            uint256 held = lossReserve;
            if (held + cut > cap) cut = held < cap ? cap - held : 0;
            if (cut > 0) {
                lossReserve = held + cut;
                feeAmount -= cut;
                emit LossReserveFunded(cut, cap);
            }
        }

        // Give back anything the cap no longer justifies holding. Called on
        // the accrual path AND exposed permissionlessly below, because a
        // shrinking debt shrinks the cap and nothing else would notice.
        _releaseExcessReserve();

        uint256 deposits = totalStabilityDeposits;
        if (deposits < MIN_PAYABLE_POOL) {
            surplusBuffer += feeAmount;
        } else {
            _creditFeeToPool(feeAmount, deposits);
        }

        // Called on BOTH paths now, where it used to run only on the empty-pool
        // one: the reserve can have grown either way, and a reserve that has
        // grown while bad debt is outstanding should be spent on it at once
        // rather than waiting for the next unrelated call. Early-returns on a
        // single SLOAD when there is no bad debt, which is the normal case.
        _reconcile();
    }

    /// @notice The share of outstanding debt at which `lossReserve` stops
    ///         accruing and depositors take the whole fee again.
    function lossReserveCap() public view returns (uint256) {
        uint256 cap = (totalDebt() * RESERVE_CAP_BPS) / 10_000;

        // ── THE MIN_DEBT BOUNDARY ───────────────────────────────────────────
        // Below this the cap is unsettleable and would strand the last
        // borrower, so it collapses to zero and the reserve is released whole.
        //
        // Geometric convergence is not enough on its own, because the contract
        // forbids the states it would have to pass through. With debt at 5
        // THLR the cap is 0.25, so the borrower can reach only 4.75: a partial
        // repayment would leave 0.25 of debt, which `repay` rejects as below
        // MIN_DEBT, and `closeVault` wants the whole 5. Neither call can
        // succeed and the collateral is locked for ever. The reserve must
        // therefore stop existing before the debt becomes too small to settle
        // around it, not merely shrink in proportion to it.
        //
        // A reserve below MIN_DEBT is worth nothing as a backstop anyway, and
        // reaching here at all means system debt is under 100 THLR — a
        // protocol that has already wound down.
        return cap < MIN_DEBT ? 0 : cap;
    }

    /// @notice Return reserve above the cap to depositors.
    /// @dev    THE VALVE THAT MAKES A WIND-DOWN POSSIBLE, and the reason this
    ///         exists is worth stating because the first version of the
    ///         reserve did not have it and was broken without it.
    ///
    ///         Interest is minted the moment it is owed, so supply always
    ///         equals debt. Tokens sitting in `lossReserve` are real but
    ///         unreachable: their only other exit is being burned against bad
    ///         debt. With no bad debt, the tokens borrowers collectively need
    ///         in order to repay are short by exactly the reserve, and the
    ///         last borrowers could never clear their positions at any price —
    ///         the precise failure `_distributeFee` mints eagerly to avoid.
    ///
    ///         A one-way reserve is therefore not a reserve, it is a trap.
    ///         Releasing the excess closes it: as debt is repaid the cap falls
    ///         with it, the excess is handed back, and the remaining debt can
    ///         be settled. Repeated, that converges on zero debt and zero
    ///         reserve. The PROTECTED portion is untouched — this can only
    ///         ever pay out what the cap formula no longer justifies, which is
    ///         why it is safe to leave permissionless.
    function releaseExcessReserve() external nonReentrant {
        _releaseExcessReserve();
    }

    function _releaseExcessReserve() internal {
        uint256 held = lossReserve;
        uint256 cap = lossReserveCap();
        if (held <= cap) return;

        uint256 excess = held - cap;
        lossReserve = cap;

        uint256 deposits = totalStabilityDeposits;
        if (deposits < MIN_PAYABLE_POOL) {
            surplusBuffer += excess;
        } else {
            _creditFeeToPool(excess, deposits);
        }
        emit LossReserveReleased(excess);
    }

    /// @dev Grow every depositor's balance by `feeAmount` proportionally. The
    ///      THLR must already be held by this contract.
    function _creditFeeToPool(uint256 feeAmount, uint256 deposits) internal {
        uint256 gainNumerator = feeAmount * PRECISION + lastFeeGainError_Offset;
        uint256 gainPerUnit = gainNumerator / deposits;
        lastFeeGainError_Offset = gainNumerator - (gainPerUnit * deposits);

        P = Math.mulDiv(P, PRECISION + gainPerUnit, PRECISION);

        totalStabilityDeposits = deposits + feeAmount;
        emit StabilityPoolFeeDistributed(feeAmount);
    }

    /// @notice Pay interest that accrued while the Stability Pool was empty out
    ///         to the depositors there are now. Permissionless; the THLR is
    ///         already held, so this only moves it from one ledger to another.
    function sweepSurplusToPool() external nonReentrant {
        uint256 amount = surplusBuffer;
        if (amount == 0) revert ZeroAmount();
        uint256 deposits = totalStabilityDeposits;
        if (deposits < MIN_PAYABLE_POOL) revert StabilityPoolEmpty();
        surplusBuffer = 0;
        _creditFeeToPool(amount, deposits);
    }

    /// @dev Credit collateral to depositors with no accompanying loss. The
    ///      gain half of `_offset`, used for redemption fees: the pool earns
    ///      collateral without P moving, because nothing was consumed.
    function _creditCollateralToPool(uint256 collToAdd) internal {
        uint256 deposits = totalStabilityDeposits;
        if (collToAdd == 0) return;
        if (deposits < MIN_PAYABLE_POOL) {
            protocolCollateral += collToAdd;
            return;
        }
        uint256 numerator = collToAdd * PRECISION + lastCollateralError_Offset;
        uint256 perUnit = numerator / deposits;
        lastCollateralError_Offset = numerator - (perUnit * deposits);

        epochToScaleToSum[currentEpoch][currentScale] += perUnit * P;
        stabilityPoolCollateral += collToAdd;
    }

    /// @notice Move a claimless pool balance somewhere it can be reached.
    /// @dev    THE SETTLEMENT RULE FOR RESIDUE, and the thing that makes a
    ///         complete wind-down possible.
    ///
    ///         Each distribution grows `totalStabilityDeposits` by the whole
    ///         fee while growing depositors' compounded claims by a floored
    ///         share, so a few hundred wei of residue is left behind every
    ///         time. Supply always equals debt, so residue nobody can claim is
    ///         debt the last borrower cannot settle — their position can then
    ///         be neither repaid below MIN_DEBT nor closed, and their
    ///         collateral is locked for ever. The amount of residue is
    ///         irrelevant to that; the lock is total.
    ///
    ///         So residue needs an owner, and the honest one is the protocol,
    ///         but ONLY once nothing in the pool is claimable. That is what
    ///         `stabilityDepositorCount` establishes: it over-counts by
    ///         construction, so zero is proof rather than inference, and this
    ///         can never take a wei from a depositor who still exists.
    ///         `surplusBuffer` is the destination because it is reachable —
    ///         it is paid to depositors when there are any again.
    function absorbPoolResidue() external nonReentrant {
        if (stabilityDepositorCount != 0) revert DepositorsRemain();
        uint256 amount = totalStabilityDeposits;
        if (amount == 0) revert ZeroAmount();
        totalStabilityDeposits = 0;

        // ── THE CARRIED ERROR TERMS GO WITH IT ──────────────────────────────
        // These hold sub-unit remainders expressed against the deposit base
        // they were computed on. Zeroing the balance destroys that base, so
        // the corrections have nothing left to correct and — because the
        // depositor count is zero — nobody left to correct it for. Discarding
        // them with the balance is the only consistent choice.
        //
        // AND THE RESIDUE IS THE SAME VALUE SEEN TWICE, which is the real
        // reason. Each distribution floors what it hands depositors; the
        // shortfall stays in `totalStabilityDeposits` as residue, and its
        // fractional part stays in the offset. Absorbing the residue while
        // keeping the offset therefore credits the same undistributed value a
        // second time.
        //
        // Measured, with these three lines removed
        // (`PoolShrinkTest::test_TraceTheAbsorbTransition`): a claim of
        // 1000000000090749 against a recorded balance of 1000000000050000 —
        // 40,749 wei of credit that does not exist. The over-credit is the
        // carried offset divided by PRECISION, so it is bounded by the OLD
        // deposit base over PRECISION: a remainder stored against a base of
        // ~1e23 and then re-divided by a base of 1e15 is no longer a sub-unit
        // correction. It is small in value and total in effect, because
        // `totalStabilityDeposits -= take` then underflows and the depositor
        // cannot withdraw at all.
        //
        // It is confined to this transition. `PoolShrinkTest` drives the base
        // down a billion to one through ordinary withdrawals, depositors
        // present and nothing absorbed, and claims stay inside the balance —
        // because there the residue is still present to cover the offset.
        lastFeeGainError_Offset = 0;
        lastCollateralError_Offset = 0;
        lastDebtLossError_Offset = 0;

        surplusBuffer += amount;
        emit PoolResidueAbsorbed(amount);
    }

    /// @notice Move redemption fees that accrued while the pool was empty into
    ///         the pool. Permissionless; there is nobody it could favour.
    function sweepProtocolCollateral() external nonReentrant {
        uint256 amount = protocolCollateral;
        if (amount == 0) revert ZeroAmount();
        if (totalStabilityDeposits < MIN_PAYABLE_POOL) revert StabilityPoolEmpty();
        protocolCollateral = 0;
        _creditCollateralToPool(amount);
    }

    /// @dev Bad debt is supply with nothing behind it; the surplus is supply
    ///      this contract owns and that borrower collateral does stand behind.
    ///      Setting one against the other means BURNING the surplus, which is
    ///      what actually removes the unbacked tokens from circulation.
    ///      Netting the two counters and burning nothing leaves the supply
    ///      unchanged and the reconciliation purely notional - which is
    ///      self-consistent only if the surplus was never minted either, and
    ///      that is the shortfall described above.
    function _reconcile() internal {
        uint256 bad = badDebtAccumulated;
        if (bad == 0) return;
        uint256 remaining = bad;

        // The reserve is spent FIRST. It exists for exactly this and nothing
        // else, whereas `surplusBuffer` is money depositors are owed and will
        // be handed on the next sweep — so reaching for the buffer while a
        // reserve is sitting there would charge depositors for a loss the
        // protocol had already set money aside to cover.
        uint256 reserve = lossReserve;
        if (reserve > 0) {
            uint256 applied = reserve < remaining ? reserve : remaining;
            lossReserve = reserve - applied;
            remaining -= applied;
            thaler.burn(applied);
            emit LossReserveApplied(applied);
        }

        uint256 surplus = surplusBuffer;
        if (surplus > 0 && remaining > 0) {
            uint256 applied = surplus < remaining ? surplus : remaining;
            surplusBuffer = surplus - applied;
            remaining -= applied;
            thaler.burn(applied);
            emit SurplusReconciled(applied);
        }

        if (remaining != bad) badDebtAccumulated = remaining;
    }

    function reconcile() external {
        _reconcile();
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  LIQUIDATION
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Start the Dutch-auction clock on a vault that has fallen below
    ///         the liquidation ratio, so the bonus can begin maturing before a
    ///         liquidator arrives.
    function markUndercollateralized(address user) external {
        Vault storage v = vaults[user];
        if (v.debtShares == 0) revert NoDebt();
        if (v.undercollateralizedSince != 0) return;

        (uint256 price,) = _liquidationPriceView();
        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (_ratioAt(v.collateral, debt, price) >= LIQUIDATION_RATIO) revert VaultIsSafe();

        v.undercollateralizedSince = uint64(block.timestamp);
        emit VaultMarkedUndercollateralized(user, block.timestamp);
    }

    /// @notice Stop the auction clock on a vault that is no longer liquidatable.
    ///         Permissionless and idempotent.
    ///
    /// @dev    The counterpart to `markUndercollateralized`, and the close of
    ///         the one recovery path the internal clears did not cover.
    ///
    ///         `_clearAuctionClockIfSafe` runs on deposit, repay, liquidation
    ///         and bad-debt cleanup, which between them cover every recovery a
    ///         BORROWER causes. They do not cover the commonest one of all: a
    ///         vault that recovers because the PRICE rose. Nobody has any
    ///         reason to touch such a vault, so `undercollateralizedSince`
    ///         survived the whole healthy period, and the next dip — however
    ///         brief — paid a fully matured 5% bonus instead of the opening 2%.
    ///
    ///         That is header item 5 reappearing through the one door the
    ///         first fix left open, and because
    ///         `markUndercollateralized` is permissionless it was plantable
    ///         rather than merely accidental: mark every borderline vault
    ///         during a one-block wick, let the clocks mature at no cost, and
    ///         collect the matured bonus on whatever dips next. The borrower
    ///         pays the 3% difference out of collateral.
    ///
    ///         Clearing is permissionless for the same reason marking is: the
    ///         person with the incentive is the borrower, and this gives them
    ///         a defence that costs one transaction and that they have the
    ///         whole healthy period to make. A liquidator may of course re-mark
    ///         the moment the vault is genuinely under again — which is the
    ///         correct behaviour, because that dip's clock should start then.
    function clearAuctionClock(address user) external {
        (uint256 price,) = _liquidationPriceView();
        _clearAuctionClockIfSafe(user, price);
    }

    /// @dev Shared eligibility check and reward curve. Moves no value.
    function _liquidationReward(address user, uint256 repayAmount, uint256 price)
        internal
        returns (uint256 reward)
    {
        Vault storage v = vaults[user];
        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (_ratioAt(v.collateral, debt, price) >= LIQUIDATION_RATIO) revert VaultIsSafe();

        if (v.undercollateralizedSince == 0) v.undercollateralizedSince = uint64(block.timestamp);

        uint256 base = Math.mulDiv(repayAmount, PRECISION, price);
        uint256 elapsed = block.timestamp - uint256(v.undercollateralizedSince);
        if (elapsed > AUCTION_TIME) elapsed = AUCTION_TIME;
        uint256 bonusBps =
            MIN_BONUS_BPS + ((MAX_BONUS_BPS - MIN_BONUS_BPS) * elapsed) / AUCTION_TIME;

        reward = base + (base * bonusBps) / 10_000;
        if (reward > v.collateral) reward = v.collateral;
    }

    /// @dev Enforces the partial-liquidation rules once, for every path: at
    ///      least MIN_LIQUIDATION_BPS of the debt, and never leaving a remainder
    ///      too small to be worth liquidating later.
    function _checkPartial(uint256 repayAmount, uint256 debt) internal pure {
        if (repayAmount == 0 || repayAmount > debt) revert InvalidAmount();
        if (repayAmount == debt) return;
        if (repayAmount * 10_000 < debt * MIN_LIQUIDATION_BPS) revert LiquidationTooSmall();
        // The minimum-debt rule is enforced exactly by `_sharesToRemove`, on
        // the shares that actually remain rather than on this nominal figure.
    }

    /// @dev Applies the debt and collateral reduction and settles what is left.
    /// @dev Takes SHARES, not an amount of THLR. Every caller has already had to
    ///      work out the exact share count — to apply the minimum-debt rule to
    ///      the remainder, or to trim what the Stability Pool can cover — and
    ///      re-deriving it here from a THLR figure divided that share count by
    ///      the interest index a SECOND time. At an index of 1.0 that is
    ///      invisible; once interest has accrued it silently cancels less debt
    ///      than the THLR it burns, and the supply drifts below what borrowers
    ///      owe. It took a settlement invariant and a four-hour warp to see it.
    function _applyLiquidation(
        address user,
        uint256 shares,
        uint256 reward,
        uint256 price,
        address prevHint,
        address nextHint
    ) internal {
        Vault storage v = vaults[user];
        if (shares > v.debtShares) shares = v.debtShares;

        v.debtShares -= shares;
        totalDebtShares -= shares;
        v.collateral -= reward;
        totalCollateral -= reward;

        // A position stripped of all collateral while debt remains can never be
        // liquidated again and can never be redeemed against. Recognise it as
        // bad debt now rather than leaving an unreachable position behind.
        if (v.collateral == 0 && v.debtShares > 0) {
            uint256 bad = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
            totalDebtShares -= v.debtShares;
            v.debtShares = 0;
            badDebtAccumulated += bad;
            emit BadDebtRecorded(user, bad);
        }

        _clearAuctionClockIfSafe(user, price);
        _syncList(user, prevHint, nextHint);
        _reconcile();
    }

    /// @notice Liquidate with THLR you already hold.
    function liquidate(address user, uint256 repayAmount, address prevHint, address nextHint)
        external
        nonReentrant
    {
        if (user == msg.sender) revert SelfLiquidation();
        realizeInterest();

        uint256 debt = debtOf(user);
        if (debt == 0) revert NoDebt();
        _checkPartial(repayAmount, debt);

        (uint256 price, bool isSpot) = _liquidationPrice();
        uint256 reward = _liquidationReward(user, repayAmount, price);

        uint256 shares = _sharesToRemove(vaults[user].debtShares, debt, repayAmount);
        thaler.burnFrom(msg.sender, repayAmount);
        _applyLiquidation(user, shares, reward, price, prevHint, nextHint);

        _sendPLS(msg.sender, reward);
        emit Liquidation(user, repayAmount, msg.sender, reward, isSpot);
    }

    /// @notice Liquidate using the Stability Pool's capital. The caller needs
    ///         nothing but gas.
    /// @dev    This and redemption are the only paths that need no swap, and so
    ///         the only ones whose capacity does not depend on DEX depth. The
    ///         caller takes a flat tip for the gas; the rest of the reward goes
    ///         to depositors, whose capital absorbed the debt.
    /// @dev    WHY THIS TAKES HINTS.
    ///
    ///         A PARTIAL offset leaves the vault in the list at a new position.
    ///         Near the liquidation threshold the bonus ratio is below the
    ///         vault's own ratio, so collateral leaves at a rate that makes the
    ///         remainder SAFER, and the node ascends. `_syncList` starts that
    ///         walk from the node's current neighbours rather than the head, so
    ///         for an ordinary list it is short — but it is still O(distance
    ///         moved), and `MAX_SEARCH_STEPS` is 256.
    ///
    ///         Measured: with 400 vaults packed into a nominal-ratio band
    ///         narrower than the distance one offset moves the target, the
    ///         hintless call reverts `HintRequired` and the Stability Pool
    ///         cannot liquidate that vault at all. `liquidate()` always had
    ///         hints; this path did not, which left the protocol's primary
    ///         liquidation route — the one that needs nothing from the caller
    ///         but gas — as the only one that could be starved by list shape.
    ///         See test/SortedListLiveness.t.sol.
    ///
    ///         Hints stay OPTIONAL in effect: `address(0), address(0)` is a
    ///         valid call and the neighbour fallback still handles any list
    ///         that is not adversarially packed. They are positional rather
    ///         than an overload because every other mutating entry point here
    ///         takes them, and because the overload cost 631 bytes of a
    ///         contract with under a kilobyte of headroom.
    function liquidateFromStabilityPool(address user, address prevHint, address nextHint)
        external
        nonReentrant
    {
        if (user == msg.sender) revert SelfLiquidation();
        realizeInterest();

        Vault storage v = vaults[user];
        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (debt == 0) revert NoDebt();
        uint256 deposits = totalStabilityDeposits;
        if (deposits < MIN_PAYABLE_POOL) revert StabilityPoolEmpty();

        (uint256 price, bool isSpot) = _liquidationPrice();

        uint256 want = debt < deposits ? debt : deposits;

        // Worked in SHARES, and trimmed rather than refused: if the pool can
        // almost but not quite cover the vault, the remainder it leaves has to
        // still be a position somebody will come back and liquidate.
        uint256 offsetShares = want >= debt ? v.debtShares : _sharesForDebtCeil(want);
        if (offsetShares > v.debtShares) offsetShares = v.debtShares;
        {
            uint256 minShares = _minShares();
            uint256 left = v.debtShares - offsetShares;
            if (left != 0 && left < minShares) {
                if (v.debtShares <= minShares) revert StabilityPoolEmpty();
                offsetShares = v.debtShares - minShares;
            }
        }
        // Floored, so the pool never burns more THLR than the debt it cancels.
        uint256 debtToOffset = Math.mulDiv(offsetShares, debtIndex(), PRECISION);
        if (debtToOffset == 0) revert StabilityPoolEmpty();

        uint256 totalReward = _liquidationReward(user, debtToOffset, price);
        uint256 tip =
            (Math.mulDiv(debtToOffset, PRECISION, price) * LIQUIDATION_CALLER_TIP_BPS) / 10_000;
        if (tip > totalReward) tip = totalReward;
        uint256 poolReward = totalReward - tip;

        _applyLiquidation(user, offsetShares, totalReward, price, prevHint, nextHint);
        _offset(debtToOffset, poolReward);

        if (tip > 0) _sendPLS(msg.sender, tip);

        emit LiquidatedFromStabilityPool(user, debtToOffset, poolReward, tip, msg.sender);
        emit Liquidation(user, debtToOffset, msg.sender, totalReward, isSpot);
    }

    // ── Bad debt ─────────────────────────────────────────────────────────────

    /// @notice Voluntarily unwind a vault whose collateral is worth less than
    ///         its debt. Collateral comes out strictly pro-rata with no bonus,
    ///         so this is never a profit opportunity — it is a cleanup action
    ///         for someone who wants the position gone.
    function clearBadDebt(address user, uint256 repayAmount) external nonReentrant {
        realizeInterest();

        Vault storage v = vaults[user];
        uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
        if (debt == 0 || v.collateral == 0) revert NoDebt();
        if (repayAmount == 0 || repayAmount > debt) revert InvalidAmount();

        (uint256 price,) = _liquidationPriceView();
        if (Math.mulDiv(v.collateral, price, PRECISION) >= debt) revert NotUnderwater();

        // A partial clear must leave a position worth acting on. Without this
        // a caller could grind a vault down to a fraction of a THLR: too small
        // for anyone to bother liquidating, parked in the ordering for ever,
        // and enough to make the redemption walk's own arithmetic underflow
        // when it reached it. Checked on the shares that remain, so rounding
        // cannot sneak a position to one wei under the minimum.
        uint256 collateralOut = Math.mulDiv(v.collateral, repayAmount, debt);
        uint256 shares = _sharesToRemove(v.debtShares, debt, repayAmount);

        thaler.burnFrom(msg.sender, repayAmount);

        v.debtShares -= shares;
        v.collateral -= collateralOut;
        totalDebtShares -= shares;
        totalCollateral -= collateralOut;

        if (v.debtShares == 0 && v.collateral > 0) {
            uint256 left = v.collateral;
            v.collateral = 0;
            totalCollateral -= left;
            collateralSurplus[user] += left;
            totalCollateralSurplus += left;
        }
        if (v.collateral == 0 && v.debtShares > 0) {
            uint256 bad = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);
            totalDebtShares -= v.debtShares;
            v.debtShares = 0;
            badDebtAccumulated += bad;
            emit BadDebtRecorded(user, bad);
        }
        if (v.debtShares == 0) v.undercollateralizedSince = 0;
        if (sortedVaults.contains(user) && (v.debtShares == 0 || v.collateral == 0)) {
            sortedVaults.remove(user);
        }

        _reconcile();
        _sendPLS(msg.sender, collateralOut);
        emit BadDebtCleared(user, collateralOut, repayAmount, msg.sender);
    }

    /// @notice Burn THLR to cancel recorded bad debt, restoring the backing of
    ///         the remaining supply.
    function settleDebt(uint256 amount) external nonReentrant {
        if (amount == 0 || amount > badDebtAccumulated) revert InvalidAmount();
        thaler.burnFrom(msg.sender, amount);
        badDebtAccumulated -= amount;
        emit DebtSettled(amount, msg.sender);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  REDEMPTION
    //
    //  Hand in THLR, take collateral out of the riskiest vaults at face value.
    //  This is what makes THLR worth a dollar without reference to any pool:
    //  below par, anyone can buy THLR cheaply and redeem it for a dollar of
    //  collateral, and that trade exists at any size the system has debt.
    //
    //  Borrowers nearest the liquidation line are redeemed against first, which
    //  is both the right incentive — stay well collateralised and you are never
    //  touched — and the right risk outcome, since redemption makes a vault
    //  SAFER: equal value of debt and collateral leave, so a vault above 100%
    //  ends with a higher ratio than it started.
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Base rate after linear decay since it was last bumped.
    function decayedBaseRateBps() public view returns (uint256) {
        uint256 elapsed = block.timestamp - lastBaseRateUpdate;
        if (elapsed >= REDEMPTION_DECAY_WINDOW) return 0;
        return (baseRateBps * (REDEMPTION_DECAY_WINDOW - elapsed)) / REDEMPTION_DECAY_WINDOW;
    }

    /// @notice What a redemption costs right now, in basis points of the
    ///         collateral drawn.
    function redemptionFeeBps() public view returns (uint256) {
        uint256 f = decayedBaseRateBps() + REDEMPTION_FEE_FLOOR_BPS;
        return f > MAX_REDEMPTION_FEE_BPS ? MAX_REDEMPTION_FEE_BPS : f;
    }

    /// @notice Redeem THLR for collateral from the riskiest vaults.
    /// @param  thlrAmount     how much THLR to redeem at most
    /// @param  maxIterations  cap on vaults visited, so the caller bounds gas
    /// @param  maxFeeBps      the worst fee the caller will accept, so a rate
    ///                        bumped by somebody else's redemption in the same
    ///                        block cannot surprise them
    /// @param  prevHint       re-insert hint for the ONE vault that may end up
    /// @param  nextHint       partially redeemed. Compute it off-chain with
    ///                        `ThalerSortedVaults.findInsertPosition`.
    ///
    /// @dev    At most one vault is ever partially redeemed, and it is always
    ///         the last one visited: a cancellation that would leave a vault
    ///         under MIN_DEBT ENDS the walk rather than being trimmed to fit.
    ///
    ///         An earlier version trimmed instead, so a single walk could leave
    ///         several vaults partially redeemed. Each of those needed
    ///         re-inserting, a redemption moves a vault a long way toward the
    ///         safe end, and the list's fallback search is bounded — so with a
    ///         few hundred borrowers the re-insert demanded a hint that the
    ///         function had no parameter to accept, and the whole redemption
    ///         reverted with no way for the caller to succeed. The peg's floor
    ///         failing precisely as the protocol grows is the worst possible
    ///         place for that, so the walk now guarantees a single partial and
    ///         takes a hint for it.
    function redeem(
        uint256 thlrAmount,
        uint256 maxIterations,
        uint256 maxFeeBps,
        address prevHint,
        address nextHint
    ) external nonReentrant {
        if (thlrAmount == 0) revert ZeroAmount();
        // Redemption must keep working when the system is under stress — that
        // is the whole point of it — so it is gated only on the oracle being
        // alive at all, never on `isUXSafe()`.
        if (isOracleDead()) revert OracleDead();

        uint256 feeBps = redemptionFeeBps();
        if (feeBps > maxFeeBps) revert ExcessiveRedemptionFee();

        realizeInterest();
        uint256 price = _safeMintPrice();
        if (price == 0) revert PriceUnavailable();

        uint256 remaining = thlrAmount;
        uint256 drawn;
        uint256 iterations;
        address current = sortedVaults.getLast();

        while (remaining > 0 && current != address(0) && iterations < maxIterations) {
            address nextTarget = sortedVaults.getPrev(current);
            iterations++;

            Vault storage v = vaults[current];
            uint256 debt = Math.mulDiv(v.debtShares, debtIndex(), PRECISION);

            // Below the liquidation line this is a liquidator's job. Redeeming
            // at face value here would hand the redeemer collateral that the
            // auction bonus is supposed to pay for, and would let a redeemer
            // front-run every liquidation in the system.
            if (debt == 0 || _ratioAt(v.collateral, debt, price) < LIQUIDATION_RATIO) {
                current = nextTarget;
                continue;
            }

            uint256 cancel = remaining < debt ? remaining : debt;
            uint256 shares = cancel >= debt ? v.debtShares : _sharesForDebtCeil(cancel);
            if (shares > v.debtShares) shares = v.debtShares;

            // Trim to leave exactly the minimum, then STOP. Trimming without
            // stopping was the bug: it left this vault partially redeemed and
            // carried on to the next with THLR still in hand, so one walk could
            // produce several partials — each needing a re-insert the caller
            // had no way to hint. Trimming and stopping gives a useful partial
            // fill and still guarantees exactly one vault to describe.
            //
            // Worked in shares, so the remainder is genuinely at or above the
            // minimum rather than a wei under it.
            bool lastOfTheWalk = false;
            {
                uint256 minShares = _minShares();
                uint256 left = v.debtShares - shares;
                if (left != 0 && left < minShares) {
                    if (v.debtShares <= minShares) {
                        current = nextTarget;
                        continue;
                    }
                    shares = v.debtShares - minShares;
                    // Floored, so the redeemer never burns more THLR than the
                    // debt their redemption actually cancels.
                    cancel = Math.mulDiv(shares, debtIndex(), PRECISION);
                    if (cancel == 0) {
                        current = nextTarget;
                        continue;
                    }
                    lastOfTheWalk = true;
                }
            }

            uint256 collDrawn = Math.mulDiv(cancel, PRECISION, price);
            if (collDrawn > v.collateral) collDrawn = v.collateral;

            v.debtShares -= shares;
            totalDebtShares -= shares;
            v.collateral -= collDrawn;
            totalCollateral -= collDrawn;

            bool closed = v.debtShares == 0;
            if (closed) {
                uint256 left = v.collateral;
                if (left > 0) {
                    v.collateral = 0;
                    totalCollateral -= left;
                    collateralSurplus[current] += left;
                    totalCollateralSurplus += left;
                }
                v.undercollateralizedSince = 0;
                if (sortedVaults.contains(current)) sortedVaults.remove(current);
            } else {
                // The one partial of the walk, by construction.
                _syncList(current, prevHint, nextHint);
            }

            remaining -= cancel;
            drawn += collDrawn;
            emit VaultRedeemedAgainst(current, cancel, collDrawn, closed);

            if (lastOfTheWalk) break;
            current = nextTarget;
        }

        uint256 redeemed = thlrAmount - remaining;
        if (redeemed == 0) revert NothingRedeemed();

        // Measured before the burn: redeeming a tenth of the supply should
        // register as a tenth, not as a ninth of what is left afterwards.
        _bumpBaseRate(redeemed, thaler.totalSupply());
        thaler.burnFrom(msg.sender, redeemed);

        uint256 fee = (drawn * feeBps) / 10_000;
        uint256 payout = drawn - fee;

        _creditCollateralToPool(fee);

        if (payout > 0) _sendPLS(msg.sender, payout);
        emit Redemption(msg.sender, redeemed, payout, fee, baseRateBps);
    }

    /// @dev A burst of redemptions makes the next one dearer; the rate then
    ///      relaxes to nothing over REDEMPTION_DECAY_WINDOW. Measured against
    ///      THLR supply, so the same absolute redemption matters less as the
    ///      system grows — which is what lets one parameter serve a ten-dollar
    ///      system and a billion-dollar one.
    function _bumpBaseRate(uint256 redeemed, uint256 supply) internal {
        uint256 decayed = decayedBaseRateBps();
        uint256 bump;
        if (supply > 0) {
            bump = (redeemed * 10_000) / supply / REDEMPTION_BETA;
        } else {
            bump = MAX_REDEMPTION_FEE_BPS;
        }
        uint256 newRate = decayed + bump;
        if (newRate > MAX_REDEMPTION_FEE_BPS) newRate = MAX_REDEMPTION_FEE_BPS;
        baseRateBps = newRate;
        lastBaseRateUpdate = block.timestamp;
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  VIEWS
    // ═══════════════════════════════════════════════════════════════════════
}
