// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Script, console } from "forge-std/Script.sol";
import { Thaler } from "../src/Thaler.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { ThalerLens } from "../src/ThalerLens.sol";

/**
 * Deploy the Thaler protocol to PulseChain.
 *
 *   forge script script/DeployThaler.s.sol:DeployThaler \
 *     --rpc-url https://pulsechain-rpc.publicnode.com \
 *     --broadcast
 *
 * ── DO NOT PASS --verify ──────────────────────────────────────────────────
 *
 * It fails, and the failure is in forge, not here. Forge 1.7.1 re-encodes
 * this script's constructor arguments and drops a leading zero byte, handing
 * the verifier 223 bytes where `cast abi-encode` produces 224:
 *
 *   ERROR forge_script::transaction: Failed to decode constructor arguments
 *   Error: ABI decoding failed: buffer overrun while deserializing
 *
 * The deployment itself is unaffected — the simulation produces correct
 * values. Deploy without the flag, then verify each contract separately with
 * explicit arguments:
 *
 *   forge verify-contract <address> src/ThalerOracle.sol:ThalerOracle \
 *     --verifier blockscout \
 *     --verifier-url https://api.scan.pulsechain.com/api \
 *     --constructor-args $(cast abi-encode "constructor(...)" ...)
 *
 * ── ORDER, AND WHY IT IS THIS ORDER ───────────────────────────────────────
 *
 * The token and the oracle each need the vault's address, and the vault needs
 * both of theirs, so something has to come second. The token and oracle take
 * the vault by a LATER call (`linkVault`) rather than in their constructors,
 * and that call is free while no supply exists and no price has been served.
 * The sorted list needs the vault's address in its constructor and the vault
 * accepts it afterwards, exactly once.
 *
 * ── TWO WINDOWS, NOT ONE ──────────────────────────────────────────────────
 *
 * They are different lengths, they govern different powers, and the console
 * output below prints both. Do not read one as the other.
 *
 *   ceilingWindowEnds  ThalerVault.CEILING_WINDOW, 365 days from THIS deploy.
 *                      How long the deploying key may adjust `debtCeiling`,
 *                      up to the hard maximum fixed here at construction.
 *                      Raising waits seven days from proposal; lowering is
 *                      immediate. BOTH end together at `ceilingFrozen()` —
 *                      whatever the ceiling holds when this expires is frozen
 *                      for ever, in both directions.
 *
 *   bootstrapEnds      VaultLinked.BOOTSTRAP_WINDOW, 90 days from the FIRST
 *                      LINK — so from the `linkVault` calls below, not from
 *                      the constructors. How long the key may repoint the
 *                      token's and oracle's vault pointer. Shorter on
 *                      purpose: repointing a price feed is a sharper power
 *                      than widening a limit.
 *
 * Both expire on their own; no action is needed to end either. Neither is an
 * admin key over supply.
 *
 * Repointing the vault is NARROWER than its window suggests, and the script's
 * ordering is the only chance to get it right. The ORACLE's pointer can be
 * moved freely until it has served its first price, and under a seven-day
 * timelock after that. The TOKEN's cannot be moved at all once the first THLR
 * is minted — not timelocked, forbidden — because repointing it would revoke
 * the old vault's permission to burn, and burning is how a borrower repays.
 * So the vault that controls THLR is permanent from the first mint.
 *
 * It is never an admin key over supply: it cannot mint, cannot burn, cannot
 * pause and cannot touch a position. Judge the vault BEFORE anyone borrows,
 * then `seal()` both — or simply let the clock do it.
 */
contract DeployThaler is Script {
    // PulseChain addresses. Pool selection and the measurements behind it are
    // documented in ThalerOracle's header.
    address constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;
    address constant PAIR_DAI_V1 = 0xE56043671df55dE5CDf8459710433C10324DE0aE;
    address constant PAIR_DAI_V2 = 0x146E1f1e060e5b5016Db0D118D2C5a11A240ae32;
    address constant PAIR_USDC_V1 = 0x6753560538ECa67617A9Ce605178F788bE7E524E;
    address constant PAIR_USDC_V2 = 0x8eBe62D5e9D26b637673d91f56900233d6A4910d;
    address constant PAIR_USDT_V1 = 0x322Df7921F28F1146Cdf62aFdaC0D6bC0Ab80711;

    /// Where the hard ceiling STARTS. Deliberately small: the first weeks are a
    /// test with real money, not a launch.
    ///
    /// IT IS NOT A BOUND ON WHAT CAN BE LOST, and an earlier version of this
    /// comment said it was. The ceiling caps THLR CREATION. `depositPLS` and
    /// `depositWPLS` check only MIN_ACTION_AMOUNT, and Stability Pool deposits
    /// are not capped at all, so the collateral and deposits exposed at any
    /// ceiling are unbounded. Sizing launch risk from this number sizes the
    /// wrong thing.
    ///
    /// Raise it deliberately, with production data, inside the ceiling window.
    uint256 constant INITIAL_DEBT_CEILING = 50_000e18;

    /// The PERMANENT bound on how far that ceiling can ever be raised. Nothing
    /// reaches past this — not the deployer, not a timelock, not a stolen key.
    /// Set high enough that the oracle's depth-derived cap, which tracks real
    /// liquidity, is the long-run constraint rather than this.
    ///
    /// IT IS NOT A RISK PARAMETER. IT IS A KEY-CONTAINMENT PARAMETER, and the
    /// difference decides what number belongs here.
    ///
    /// It does not appear in `effectiveDebtCeiling()`, which is
    /// min(oracle.maxSafeDebt(), debtCeiling). It bounds only how high
    /// `debtCeiling` can be RAISED. Against measured PulseX depth the oracle's
    /// cap is around 4.4M, so even a `debtCeiling` at this maximum would leave
    /// the depth cap binding more than twenty times lower. Raising this number
    /// therefore loosens nothing today, and lowering it would not tighten
    /// anything either.
    ///
    /// What it does bound is a COMPROMISED DEPLOYER KEY during the 365-day
    /// ceiling window, in a future where PulseX depth has grown enough that
    /// `maxSafeDebt` no longer binds. That is the only scenario in which this
    /// constant ever does any work, and it is the reason not to set it to
    /// type(uint256).max, which the constructor would accept.
    ///
    /// Liquity V1 has NO ceiling of any kind: a 110% minimum collateral ratio
    /// and Recovery Mode below a 150% TCR are its entire answer to "how much
    /// can be minted". Thaler could copy that, and the reason not to is that
    /// Liquity can omit a ceiling because NOBODY EXISTS WHO COULD RAISE ONE —
    /// it has no governance and no admin key. This has a deployer key for a
    /// year. The ceiling exists because the key exists.
    ///
    /// So the Liquity-shaped end state is not a larger number here. It is
    /// `seal()` and `sealDebtCeiling()`, after which there is no key, this
    /// constant stops mattering, and the comparison becomes apt: collateral
    /// ratio and system health doing the work, exactly as Liquity does it.
    ///
    /// Confirmed deliberately before deployment, not inherited.
    uint256 constant MAX_DEBT_CEILING = 100_000_000e18;

    /// @notice Multiples of observed pool depth permitted as debt. NOT a growth
    ///         limit: `maxSafeDebt()` multiplies this by the live rolling
    ///         minimum of real PulseX stable depth, so capacity rises on its own
    ///         as that depth rises. What it bounds is the RATIO, which is what
    ///         stops the spot-divergence arm paying for itself - see the long
    ///         note in ThalerOracle. Immutable once deployed, bounded above by
    ///         ThalerOracle.MAX_CAPACITY_MULTIPLIER (100).
    ///
    ///         5 against today's measured ~$888k of qualifying depth is a $4.44M
    ///         cap, far above this deployment's 50,000 THLR ceiling, so it does
    ///         not bind here. Revisit it deliberately for a launch meant to last.
    uint256 constant SAFE_CAPACITY_MULTIPLIER = 5;

    function run()
        external
        returns (
            Thaler thaler,
            ThalerOracle oracle,
            ThalerVault vault,
            ThalerSortedVaults sorted,
            ThalerLens lens
        )
    {
        vm.startBroadcast();

        thaler = new Thaler();
        oracle = new ThalerOracle(
            PAIR_DAI_V1,
            PAIR_DAI_V2,
            PAIR_USDC_V1,
            PAIR_USDC_V2,
            PAIR_USDT_V1,
            WPLS,
            SAFE_CAPACITY_MULTIPLIER
        );
        vault = new ThalerVault(
            WPLS, address(thaler), address(oracle), INITIAL_DEBT_CEILING, MAX_DEBT_CEILING
        );

        sorted = new ThalerSortedVaults(address(vault));
        vault.setSortedVaults(address(sorted));

        thaler.linkVault(address(vault));
        oracle.linkVault(address(vault));

        lens = new ThalerLens(address(vault));

        vm.stopBroadcast();

        console.log("Thaler (THLR)   :", address(thaler));
        console.log("ThalerOracle    :", address(oracle));
        console.log("ThalerVault     :", address(vault));
        console.log("SortedVaults    :", address(sorted));
        console.log("ThalerLens      :", address(lens));
        console.log("");
        console.log("deployer        :", thaler.deployer());
        console.log("oracle price    :", oracle.lastPrice());
        console.log("");
        console.log("RELINK WINDOW (token + oracle vault pointer), 90 days:");
        console.log("  token  until  :", thaler.bootstrapEnds());
        console.log("  oracle until  :", oracle.bootstrapEnds());
        console.log("  and the TOKEN's pointer is permanent from the first mint regardless.");
        console.log("");
        console.log("CEILING WINDOW (debtCeiling adjustment), 365 days:");
        console.log("  adjust until  :", vault.ceilingWindowEnds());
        console.log("  starts at     :", vault.debtCeiling());
        console.log("  effective now :", vault.effectiveDebtCeiling());
        console.log("  hard max      :", vault.MAX_DEBT_CEILING());
        console.log("  raising AND lowering both end at that timestamp.");
        console.log("  the ceiling caps THLR CREATION. Collateral and Stability Pool");
        console.log("  deposits are UNCAPPED, so it is not a bound on what is at risk.");
        console.log("");
        console.log("POKING: permissionless, 30-minute cooldown, and NO keeper ships with");
        console.log("  this. That is deliberate. A sparse caller is not a broken one:");
        console.log("  a call applies up to MAX_CATCHUP_STEPS MATURED step periods at once,");
        console.log("  and advances lastStepTime only by what it used - so unconsumed");
        console.log("  periods are still owed and the next call takes them. Sparse calling");
        console.log("  DEFERS movement, it does not destroy it. Note: at the moment a");
        console.log("  confirmation ripens exactly ONE period has matured, not twelve.");
        console.log("  Minting and collateral withdrawal advance the oracle too, and a");
        console.log("  liquidator is paid to walk the staircase down to their position.");
        console.log("  SO: put poke() in the UI, show the price age next to it, and let the");
        console.log("  people who need a fresh price produce one. If that proves not to be");
        console.log("  enough, pay for pokes from a SEPARATE contract - poke() needs no");
        console.log("  rights here, so an incentive wrapper can never risk this price.");
        console.log("THEN: judge the vault in production, then seal() the token and oracle.");
    }
}
