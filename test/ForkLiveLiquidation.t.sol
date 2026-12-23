// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console } from "forge-std/Test.sol";
import { Thaler } from "../src/Thaler.sol";
import { ThalerOracle } from "../src/ThalerOracle.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerLens } from "../src/ThalerLens.sol";

interface IPair {
    function sync() external;
    function token0() external view returns (address);
}

/**
 * LIQUIDATION, REHEARSED — against the contracts actually deployed on
 * PulseChain, not against a fresh deployment and not against mocks.
 *
 * WHY THIS FILE EXISTS. The front end gained a liquidate button that had never
 * been fired, and the claim made about it was that liquidation "cannot be
 * staged" because the live vault sits at ~151% and the threshold is 110%, so a
 * ~27% fall in PLS would be needed. That conflated two different limits: a
 * NATURALLY OCCURRING mainnet liquidation cannot be staged, but an isolated
 * fork with controlled market conditions can produce one exactly. It is the
 * fork that was missing, not the possibility.
 *
 * What is different from test/ForkPulseChain.t.sol: that file deploys FRESH
 * contracts against the real pools. This one attaches to the LIVE addresses,
 * so it exercises the deployed bytecode, the real sorted list, and the real
 * borrower position, including whatever interest it has accrued.
 *
 * The price is moved by adding WPLS to each pool's reserves and syncing, in
 * stages, poking between stages -- because the oracle steps at most
 * STEP_SIZE_DOWN_BPS (3%) per STEP_PERIOD (30 min) and clamps spot to within
 * MAX_SPOT_DEVIATION_BPS of the committed price. A single large shove would be
 * absorbed, which is the oracle working as designed.
 *
 * Run:
 *   forge test --match-path test/ForkLiveLiquidation.t.sol \
 *     --fork-url https://rpc.pulsechain.com -vv
 */
contract ForkLiveLiquidationTest is Test {
    // The live deployment.
    address constant THLR   = 0x42120CaeAeB97FF51A43d9d94f907b2305D18985;
    address constant ORACLE = 0x2d90F379CF56897E8CA2E4e67A4F5c872F03610a;
    address constant VAULT  = 0xdb6F36dA27483D9DC572c7B4904456b482ae200f;
    address constant LENS   = 0xF4fa1E2394Ad6bd3a1669067001839b096235355;

    address constant WPLS = 0xA1077a294dDE1B09bB078844df40758a5D0f9a27;
    address constant PAIR_DAI_V1  = 0xE56043671df55dE5CDf8459710433C10324DE0aE;
    address constant PAIR_DAI_V2  = 0x146E1f1e060e5b5016Db0D118D2C5a11A240ae32;
    address constant PAIR_USDC_V1 = 0x6753560538ECa67617A9Ce605178F788bE7E524E;
    address constant PAIR_USDC_V2 = 0x8eBe62D5e9D26b637673d91f56900233d6A4910d;
    address constant PAIR_USDT_V1 = 0x322Df7921F28F1146Cdf62aFdaC0D6bC0Ab80711;

    address constant ZERO = address(0);

    Thaler      internal thlr   = Thaler(THLR);
    ThalerOracle internal oracle = ThalerOracle(ORACLE);
    ThalerVault internal vault  = ThalerVault(payable(VAULT));
    ThalerLens  internal lens   = ThalerLens(LENS);

    address internal alice = makeAddr("alice-liquidator");

    modifier onlyFork() {
        if (block.chainid != 369) {
            console.log("SKIPPED: not forked. Pass --fork-url for the live-deployment tests.");
            return;
        }
        _;
    }

    function _pairs() internal pure returns (address[5] memory) {
        return [PAIR_DAI_V1, PAIR_DAI_V2, PAIR_USDC_V1, PAIR_USDC_V2, PAIR_USDT_V1];
    }

    /// Add `bps` more WPLS to every pool and restamp. More WPLS per stable is
    /// a CHEAPER PLS, which is the direction a liquidation needs.
    function _shovePriceDown(uint256 bps) internal {
        address[5] memory ps = _pairs();
        for (uint256 i; i < 5; i++) {
            uint256 bal = IERC20(WPLS).balanceOf(ps[i]);
            if (bal == 0) continue;
            deal(WPLS, ps[i], bal + (bal * bps) / 10_000);
            IPair(ps[i]).sync();
        }
    }

    function _advance(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + secs / 10);
        address[5] memory ps = _pairs();
        for (uint256 i; i < 5; i++) IPair(ps[i]).sync();
    }

    function _pokeIfAllowed() internal {
        if (oracle.canPoke()) {
            try oracle.poke() {} catch {}
        }
    }

    /// The live borrower, read off the real sorted list rather than hardcoded,
    /// so this keeps testing something once other people have vaults.
    function _target() internal view returns (address) {
        address[] memory r = lens.riskiestVaults(1);
        return r.length > 0 ? r[0] : ZERO;
    }

    /// Walk the price down until the riskiest live vault is liquidatable.
    /// Returns false if it could not be reached, so a test can say so plainly
    /// rather than assert on a condition it never created.
    function _crashUntilLiquidatable(address who) internal returns (bool) {
        for (uint256 i; i < 60; i++) {
            _shovePriceDown(400);        // ~4% more WPLS in the pools each round
            _advance(31 minutes);        // one full STEP_PERIOD
            _pokeIfAllowed();
            (bool can,,) = lens.isLiquidatable(who);
            if (can) {
                console.log("liquidatable after rounds:", i + 1);
                return true;
            }
        }
        return false;
    }

    // ── 1. A liquidation, start to finish, on the deployed contracts ────────

    function test_LiveVaultCanBeLiquidatedOnceThePriceFalls() public onlyFork {
        address who = _target();
        if (who == ZERO) { console.log("SKIPPED: no borrower on the live list."); return; }

        (bool canBefore, uint256 ratioBefore,) = lens.isLiquidatable(who);
        assertFalse(canBefore, "precondition: the live vault should start safe");
        console.log("target ratio at fork:", ratioBefore);

        // The liquidator borrows BEFORE the crash, which is also the only
        // realistic order: nobody can open a fresh position mid-collapse.
        // Deposited far above the floor so alice does not become a liquidation
        // candidate herself while she is busy being the liquidator.
        vm.deal(alice, 50_000_000 ether);
        vm.startPrank(alice);
        vault.depositPLS{ value: 40_000_000 ether }(ZERO, ZERO);
        vault.mint(50e18, ZERO, ZERO);
        // liquidate() ends in thaler.burnFrom(msg.sender, ...), so the vault
        // needs an allowance. The page does this through ensureAllowance();
        // leaving it out here cost a run and is the same mistake a user would
        // hit if that call were ever dropped from the handler.
        thlr.approve(VAULT, type(uint256).max);
        vm.stopPrank();
        assertGe(thlr.balanceOf(alice), 50e18, "liquidator should hold THLR");

        if (!_crashUntilLiquidatable(who)) {
            console.log("SKIPPED: could not drive the oracle low enough in 60 rounds.");
            return;
        }

        (bool can, uint256 ratio, bool isSpot) = lens.isLiquidatable(who);
        assertTrue(can, "the target must be liquidatable before we liquidate it");
        console.log("ratio now:", ratio, "spot?", isSpot);
        assertLt(ratio, 110, "a liquidatable vault is under 110%");

        uint256 debt = vault.debtOf(who);
        uint256 plsBefore  = alice.balance;
        uint256 thlrBefore = thlr.balanceOf(alice);

        // EXACTLY THE ARGUMENTS THE PAGE BUILDS. This is where the fork earned
        // its keep: the page used to add `debt / 1000 + 1e12` here as a buffer
        // "for interest between quote and mine", copied from the redemption
        // path where a larger figure is merely a LIMIT. _checkPartial rejects
        // `repayAmount > debt` outright, so the liquidate button could never
        // have succeeded even once. The handler suite passed throughout,
        // because it recorded the argument without enforcing the rule.
        uint256 amount = debt;
        vm.prank(alice);
        vault.liquidate(who, amount, ZERO, ZERO);

        assertEq(vault.debtOf(who), 0, "the liquidated vault should carry no debt");
        assertGt(alice.balance, plsBefore, "the liquidator must be paid in PLS");
        assertLt(thlr.balanceOf(alice), thlrBefore, "and must have burned THLR for it");

        console.log("THLR burned:", thlrBefore - thlr.balanceOf(alice));
        console.log("PLS   paid :", alice.balance - plsBefore);
    }

    // ── 2. The surplus the new button exists to recover ─────────────────────

    function _collateralOf(address who) internal view returns (uint256 c) {
        (c,,,) = vault.vaults(who);
    }

    function test_LiquidationLeavesNoSurplusToClaim() public onlyFork {
        address who = _target();
        if (who == ZERO) { console.log("SKIPPED: no borrower on the live list."); return; }

        vm.deal(alice, 50_000_000 ether);
        vm.startPrank(alice);
        vault.depositPLS{ value: 40_000_000 ether }(ZERO, ZERO);
        vault.mint(50e18, ZERO, ZERO);
        thlr.approve(VAULT, type(uint256).max);
        vm.stopPrank();

        if (!_crashUntilLiquidatable(who)) { console.log("SKIPPED: price would not fall far enough."); return; }

        uint256 debt = vault.debtOf(who);
        uint256 collateralBefore = _collateralOf(who);
        vm.prank(alice);
        vault.liquidate(who, debt, ZERO, ZERO);

        // LIQUIDATION CREDITS NOTHING HERE, AND THE CARD SAID OTHERWISE.
        // _applyLiquidation subtracts only the liquidator's reward; it has no
        // collateralSurplus branch at all. A liquidated vault keeps whatever
        // collateral is left, with its debt cleared, and the owner withdraws
        // it the ordinary way. Only the redemption walk and clearBadDebt
        // credit collateralSurplus. The first draft of the surplus card
        // claimed "a redemption or a full liquidation" and was half wrong.
        assertEq(vault.collateralSurplus(who), 0, "liquidation must not credit a surplus");
        assertEq(vault.debtOf(who), 0, "but it does clear the debt");
        uint256 leftInVault = _collateralOf(who);
        assertLt(leftInVault, collateralBefore, "the liquidator was paid out of it");
        console.log("collateral left IN the vault, debt-free:", leftInVault);

        // Nothing to claim, and the contract says so rather than paying zero.
        vm.prank(who);
        vm.expectRevert();
        vault.claimCollateralSurplus();
    }

    // ── 3. What the remaining oracle power actually is ──────────────────────

    /// @dev THE DISCLOSURE CARD MAKES A CLAIM, SO THE CLAIM GETS A TEST.
    ///      An early draft of the card said repointing the oracle "would
    ///      change the price every ratio is judged against". That is wrong:
    ///      ThalerVault holds `IThalerOracle public immutable oracle`, so the
    ///      vault's price SOURCE cannot be swapped by anyone. What the
    ///      deployer can still repoint is the ORACLE's pointer back at a
    ///      vault, which only governs who may call getPriceWithTimestamp --
    ///      and _safeMintPrice() wraps that call in try/catch and falls back
    ///      to the permissionless peekPriceView(). So the power degrades the
    ///      oracle's advance-on-use path; it does not hand anyone a price.
    function test_RepointingTheOracleDoesNotHandAnyoneThePrice() public onlyFork {
        address deployer = vault.deployer();
        address decoy = makeAddr("decoy-vault");

        vm.prank(deployer);
        oracle.proposeVault(decoy);
        vm.warp(block.timestamp + 7 days + 1);

        // READ THE PRICE AFTER THE WARP, NOT BEFORE IT. The first version of
        // this test sampled before proposing and failed by 8e9 -- not because
        // the relink moved anything, but because seven days had passed and
        // the oracle had done its job. Comparing across the warp measured the
        // warp. The relink has to be isolated to be tested.
        (uint256 priceBefore,) = oracle.peekPriceView();
        assertGt(priceBefore, 0, "precondition: the live oracle has a price");

        oracle.executeVaultChange();          // permissionless by design
        assertEq(oracle.vault(), decoy, "precondition: the relink landed");

        (uint256 priceAfter,) = oracle.peekPriceView();
        assertEq(priceAfter, priceBefore, "the relink itself cannot move the oracle's price");

        // And the vault still functions: borrowing goes through the fallback.
        _advance(1);
        _pokeIfAllowed();
        vm.deal(alice, 10_000_000 ether);
        vm.startPrank(alice);
        vault.depositPLS{ value: 5_000_000 ether }(ZERO, ZERO);
        vault.mint(10e18, ZERO, ZERO);
        vm.stopPrank();
        assertGe(thlr.balanceOf(alice), 10e18, "the vault still prices and still lends after a relink");
    }

    /// @dev And the other half of the card: the TOKEN's pointer is permanent,
    ///      although isSealed() reports false. Thaler overrides
    ///      _allowsTimelockedRelink() to false and _relinkIsFree() to
    ///      !everMinted, so once a single THLR exists there is no route at all.
    function test_TheTokenPointerIsPermanentDespiteTheSealFlagBeingFalse() public onlyFork {
        assertTrue(thlr.everMinted(), "precondition: THLR has been minted");
        assertFalse(thlr.isSealed(), "precondition: the seal flag is still false");

        address deployer = vault.deployer();
        vm.prank(deployer);
        vm.expectRevert();                    // RelinkNotFree()
        thlr.proposeVault(makeAddr("decoy"));

        assertEq(thlr.vault(), VAULT, "the token still points at the live vault");
    }
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
}
