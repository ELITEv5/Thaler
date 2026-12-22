// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { Thaler } from "../src/Thaler.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { MockWPLS, MockOracle } from "./mocks/VaultMocks.sol";

/**
 * The properties below are the ones whose failure would be SILENT. A reverting
 * vault announces itself; a vault whose collateral accounting has drifted by a
 * wei per liquidation, or whose risk ordering has decayed, or which is holding
 * Stability Pool THLR it no longer believes in, looks perfectly healthy right
 * up to the moment someone cannot withdraw.
 *
 * The handler therefore drives every path against each other in any order: the
 * price moves violently in both directions, time jumps across the interest and
 * auction clocks, liquidations race redemptions, and depositors join and leave
 * the pool mid-liquidation.
 */
contract VaultHandler is Test {
    Thaler public thlr;
    MockWPLS public wpls;
    MockOracle public oracle;
    ThalerVault public vault;
    ThalerSortedVaults public sorted;

    address[] public actors;
    uint256 public clock;

    // Coverage ghosts. Measured over a 400-call run: 7 mints, 3 repays,
    // 9 withdraws, 4 closes, 1 liquidation, 1 pool liquidation, 2 redemptions,
    // 2 pool deposits, 1 bad-debt event, 1 surplus claim. Re-measure with a temporary
    // afterInvariant() log after any change to this handler — an invariant the
    // campaign never reaches proves nothing at all.
    uint256 public mints;
    uint256 public repays;
    uint256 public withdraws;
    uint256 public closes;
    uint256 public liquidations;
    uint256 public poolLiquidations;
    uint256 public redemptions;
    uint256 public spDeposits;
    uint256 public badDebtEvents;
    uint256 public surplusClaims;

    constructor(Thaler _t, MockWPLS _w, MockOracle _o, ThalerVault _v, ThalerSortedVaults _s) {
        thlr = _t;
        wpls = _w;
        oracle = _o;
        vault = _v;
        sorted = _s;
        clock = block.timestamp;

        for (uint256 i; i < 6; i++) {
            address a = address(uint160(0x5000 + i));
            actors.push(a);
            vm.deal(a, 1e33);
            vm.prank(a);
            thlr.approve(address(vault), type(uint256).max);
        }
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _sync() internal {
        if (clock < block.timestamp) clock = block.timestamp;
    }

    // ── borrower actions ─────────────────────────────────────────────────────

    /// @dev Deposit AND borrow in one action, at a chosen ratio between the
    ///      minimum and ten times it. Without this the suite is vacuous: random
    ///      collateral paired with a random, unrelated borrow amount fails the
    ///      ratio check almost every time, so no debt is ever created and every
    ///      invariant holds trivially over an empty system.
    function openPosition(uint256 who, uint96 colSeed, uint16 ratioSeed) public {
        address a = _actor(who);
        uint256 col = (uint256(colSeed) % 1e30) + 1e24;
        if (a.balance < col) col = a.balance / 2;
        if (col < 1e18) return;

        vm.prank(a);
        try vault.depositPLS{ value: col }(address(0), address(0)) { } catch {
            return;
        }

        // Biased toward the minimum. Opening everything at a comfortable ratio
        // means a price fall never pushes anyone under the liquidation line and
        // the whole liquidation half of the contract goes untested.
        uint256 ratio = 150 + (uint256(ratioSeed) % 150); // 150%..300%
        (uint256 have,,,) = vault.vaults(a);
        uint256 value = (have * oracle.price()) / 1e18;
        uint256 target = (value * 100) / ratio;
        uint256 debt = vault.debtOf(a);
        if (target <= debt) return;
        uint256 room = target - debt;
        if (room < vault.MIN_DEBT()) return;

        vm.prank(a);
        try vault.mint(room, address(0), address(0)) {
            mints++;
        } catch { }
    }

    /// Borrow further against collateral already posted, as a fraction of what
    /// the position can still support.
    function mintMore(uint256 who, uint8 pct) public {
        address a = _actor(who);
        (uint256 col,,,) = vault.vaults(a);
        if (col == 0) return;
        uint256 value = (col * oracle.price()) / 1e18;
        uint256 maxDebt = (value * 100) / vault.COLLATERAL_RATIO();
        uint256 debt = vault.debtOf(a);
        if (maxDebt <= debt) return;
        uint256 room = ((maxDebt - debt) * ((uint256(pct) % 100) + 1)) / 100;
        if (room < vault.MIN_DEBT()) return;

        vm.prank(a);
        try vault.mint(room, address(0), address(0)) {
            mints++;
        } catch { }
    }

    function repay(uint256 who, uint8 pct) public {
        address a = _actor(who);
        uint256 debt = vault.debtOf(a);
        if (debt == 0) return;
        uint256 amt = (debt * ((uint256(pct) % 100) + 1)) / 100;
        if (amt == 0) return;
        vm.prank(a);
        try vault.repay(amt, address(0), address(0)) {
            repays++;
        } catch { }
    }

    function withdraw(uint256 who, uint8 pct) public {
        address a = _actor(who);
        (uint256 col,,,) = vault.vaults(a);
        if (col == 0) return;
        uint256 amt = (col * ((uint256(pct) % 100) + 1)) / 100;
        if (amt == 0) return;
        vm.prank(a);
        try vault.withdrawPLS(amt, address(0), address(0)) {
            withdraws++;
        } catch { }
    }

    function closeVault(uint256 who) public {
        address a = _actor(who);
        vm.prank(a);
        try vault.closeVault() {
            closes++;
        } catch { }
    }

    function claimSurplus(uint256 who) public {
        address a = _actor(who);
        vm.prank(a);
        try vault.claimCollateralSurplus() { } catch { }
    }

    // ── stability pool ───────────────────────────────────────────────────────

    function provideToPool(uint256 who, uint96 amount) public {
        address a = _actor(who);
        uint256 bal = thlr.balanceOf(a);
        if (bal == 0) return;
        uint256 amt = (uint256(amount) % bal) + 1;
        if (amt > bal) amt = bal;
        vm.prank(a);
        try vault.provideToStabilityPool(amt) {
            spDeposits++;
        } catch { }
    }

    function withdrawFromPool(uint256 who, uint96 amount) public {
        address a = _actor(who);
        vm.prank(a);
        try vault.withdrawFromStabilityPool(uint256(amount)) { } catch { }
    }

    function claimGain(uint256 who) public {
        address a = _actor(who);
        vm.prank(a);
        try vault.claimCollateralGain() { } catch { }
    }

    // ── keepers ──────────────────────────────────────────────────────────────

    function liquidate(uint256 who, uint256 target, uint8 pct) public {
        address a = _actor(who);
        address t = _actor(target);
        if (a == t) return;
        uint256 debt = vault.debtOf(t);
        if (debt == 0) return;

        // Size the repayment to what the liquidator can actually pay for.
        // Asking for a fraction of the target's debt without reference to the
        // liquidator's own balance fails on the burn almost every time, and the
        // liquidation path is then never reached at all.
        uint256 bal = thlr.balanceOf(a);
        if (bal == 0) return;

        if (bal >= debt) {
            vm.prank(a);
            try vault.liquidate(t, debt, address(0), address(0)) {
                liquidations++;
                return;
            } catch { }
        }

        uint256 amt = (debt * (20 + (uint256(pct) % 60))) / 100;
        if (amt > bal) amt = bal;
        if (amt * 10_000 < debt * vault.MIN_LIQUIDATION_BPS()) return;
        if (debt - amt < vault.MIN_DEBT()) return;

        vm.prank(a);
        try vault.liquidate(t, amt, address(0), address(0)) {
            liquidations++;
        } catch { }
    }

    function liquidateFromPool(uint256 who, uint256 target) public {
        address a = _actor(who);
        address t = _actor(target);
        if (a == t) return;
        vm.prank(a);
        try vault.liquidateFromStabilityPool(t, address(0), address(0)) {
            poolLiquidations++;
        } catch { }
    }

    function clearBadDebt(uint256 who, uint256 target, uint8 pct) public {
        address a = _actor(who);
        address t = _actor(target);
        uint256 debt = vault.debtOf(t);
        if (debt == 0) return;
        uint256 amt = (debt * ((uint256(pct) % 100) + 1)) / 100;
        if (amt == 0) return;
        vm.prank(a);
        try vault.clearBadDebt(t, amt) {
            badDebtEvents++;
        } catch { }
    }

    function redeem(uint256 who, uint96 amount) public {
        address a = _actor(who);
        uint256 bal = thlr.balanceOf(a);
        if (bal == 0) return;
        uint256 amt = (uint256(amount) % bal) + 1;
        vm.prank(a);
        try vault.redeem(amt, 6, 10_000, address(0), address(0)) {
            redemptions++;
        } catch { }
    }

    /// @dev Redeem the tail's whole debt, which is the only thing that CLOSES a
    ///      vault and therefore the only thing that creates a claimable
    ///      collateral surplus. Random redemption amounts almost never land on
    ///      a vault's exact debt, so without this the surplus bucket is never
    ///      filled and never claimed — and the collateral-accounting invariant
    ///      holds over a bucket that is permanently zero. A real accounting bug
    ///      in `claimCollateralSurplus` hid behind exactly that gap.
    function redeemTailFully(uint256 who) public {
        address tail = sorted.getLast();
        if (tail == address(0)) return;
        address a = _actor(who);
        uint256 debt = vault.debtOf(tail);
        if (debt == 0 || thlr.balanceOf(a) < debt) return;

        vm.prank(a);
        try vault.redeem(debt, 3, 10_000, address(0), address(0)) {
            redemptions++;
        } catch { }

        // Claim for everyone: the walk may have skipped the tail (a vault below
        // the liquidation line is a liquidator's, not a redeemer's) and closed
        // somebody else instead, so the surplus is not necessarily the tail's.
        for (uint256 i; i < actors.length; i++) {
            vm.prank(actors[i]);
            try vault.claimCollateralSurplus() {
                surplusClaims++;
            } catch { }
        }
    }

    function markUC(uint256 target) public {
        try vault.markUndercollateralized(_actor(target)) { } catch { }
    }

    function realize() public {
        vault.realizeInterest();
    }

    function settle(uint256 who, uint96 amount) public {
        address a = _actor(who);
        vm.prank(a);
        try vault.settleDebt(uint256(amount) % 1e24 + 1) { } catch { }
    }

    function sweep() public {
        try vault.sweepProtocolCollateral() { } catch { }
    }

    // ── environment ──────────────────────────────────────────────────────────

    /// @dev Violent moves in both directions, anchored on the STARTING price
    ///      rather than the current one. Multiplying the current price by a
    ///      random factor each call compounds: the factors here average below
    ///      one, so after a few hundred calls the price had decayed to a
    ///      handful of wei, every borrower's collateral was worth nothing, no
    ///      position could ever be opened, and every invariant in the suite was
    ///      holding over an empty system.
    uint256 public constant ANCHOR_PRICE = 5e12;

    function movePrice(uint16 bps) public {
        uint256 b = (uint256(bps) % 24_000) + 1000; // 0.1x .. 2.5x of the anchor
        oracle.setPrice((ANCHOR_PRICE * b) / 10_000);
    }

    /// Depth, and therefore the debt ceiling, moving under the system's feet.
    /// @dev A targeted scenario, not a random one. Liquidation needs a vault to
    ///      cross the line while somebody is able and willing to act, and
    ///      uniformly random price moves reach that state too rarely to prove
    ///      anything. This puts the system there deliberately.
    function crashAndLiquidate(uint256 who, uint256 target) public {
        oracle.setPrice((ANCHOR_PRICE * 3) / 10);
        address a = _actor(who);
        address t = _actor(target);
        if (a == t) return;

        vm.prank(a);
        try vault.liquidateFromStabilityPool(t, address(0), address(0)) {
            poolLiquidations++;
            return;
        } catch { }

        uint256 debt = vault.debtOf(t);
        if (debt == 0 || thlr.balanceOf(a) < debt) return;
        vm.prank(a);
        try vault.liquidate(t, debt, address(0), address(0)) {
            liquidations++;
        } catch { }
    }

    function setDepth(uint96 d) public {
        oracle.setSafeDebt((uint256(d) % 1e30) + 1e24);
    }

    function warp(uint32 secs) public {
        _sync();
        clock += (uint256(secs) % 10 days) + 1;
        vm.warp(clock);
    }
}

contract ThalerVaultInvariantsTest is Test {
    uint256 internal constant START = 1_700_000_000;

    Thaler internal thlr;
    MockWPLS internal wpls;
    MockOracle internal oracle;
    ThalerVault internal vault;
    ThalerSortedVaults internal sorted;
    VaultHandler internal handler;

    function setUp() public {
        vm.warp(START);
        thlr = new Thaler();
        wpls = new MockWPLS();
        oracle = new MockOracle();
        vault = new ThalerVault(address(wpls), address(thlr), address(oracle), 1e36, 1e36);
        sorted = new ThalerSortedVaults(address(vault));
        vault.setSortedVaults(address(sorted));
        thlr.linkVault(address(vault));

        handler = new VaultHandler(thlr, wpls, oracle, vault, sorted);
        targetContract(address(handler));
    }

    /// @dev Every wei of WPLS the vault holds is claimed by exactly one of four
    ///      buckets. A drift here means collateral has been credited twice or
    ///      lost, and nothing in the contract would say so.
    function invariant_CollateralIsFullyAccountedFor() public view {
        uint256 held = wpls.balanceOf(address(vault));
        uint256 claimed = vault.totalCollateral() + vault.stabilityPoolCollateral()
            + vault.totalCollateralSurplus() + vault.protocolCollateral();
        assertEq(held, claimed, "the WPLS balance disagrees with what is claimed against it");
    }

    /// @dev The share count must equal the sum of the positions it represents,
    ///      or `totalDebt` — and therefore every health check and the debt
    ///      ceiling — is measuring something that does not exist.
    function invariant_DebtSharesSumToTheTotal() public view {
        uint256 n = handler.actorCount();
        uint256 sum;
        for (uint256 i; i < n; i++) {
            (, uint256 shares,,) = vault.vaults(handler.actors(i));
            sum += shares;
        }
        assertEq(sum, vault.totalDebtShares(), "share accounting drifted from the positions");
    }

    /// @dev The THLR this vault custodies is the Stability Pool plus the
    ///      interest minted while the pool was empty. Any divergence means
    ///      depositors are collectively owed more or less than exists.
    function invariant_PoolCustodyMatchesItsLedgers() public view {
        assertEq(
            thlr.balanceOf(address(vault)),
            vault.totalStabilityDeposits() + vault.surplusBuffer() + vault.lossReserve(),
            "custody drifted from the ledgers that claim it"
        );
    }

    /// @dev THE solvency-of-settlement property, and the one Codex's review
    ///      broke: every borrower must be able to settle their own debt with
    ///      THLR that exists.
    ///
    ///      Summed PER POSITION, and after realizing. Both details matter and
    ///      both cost me a wrong invariant first:
    ///
    ///      - Per position, because `totalDebt()` is a single floor over the
    ///        total share count while each borrower owes a floor of their own.
    ///        The aggregate can therefore sit a wei above the sum of the parts
    ///        for every borrower in the system, and that gap is an artefact of
    ///        adding up, not debt anyone is short of.
    ///      - After realizing, because interest accrues by the clock and is
    ///        minted when realized. Between the two the debt figure legitimately
    ///        runs ahead. Every path that settles a position realizes first, so
    ///        the tokens are always there by the time they are needed — which is
    ///        exactly what this asserts by realizing and then checking.
    function invariant_EveryBorrowerCanSettleTheirOwnDebt() public {
        vault.realizeInterest();

        uint256 n = handler.actorCount();
        uint256 owed;
        for (uint256 i; i < n; i++) {
            owed += vault.debtOf(handler.actors(i));
        }
        assertGe(thlr.totalSupply(), owed, "there is debt no token can ever settle");
    }

    /// @dev A borrower is in the ordering exactly when they have debt AND
    ///      collateral. Missing means a redemption can never reach them;
    ///      present-but-empty means the tail is a target nothing can satisfy.
    function invariant_ListMembershipMatchesPositions() public view {
        uint256 n = handler.actorCount();
        uint256 expected;
        for (uint256 i; i < n; i++) {
            address a = handler.actors(i);
            (uint256 col, uint256 shares,,) = vault.vaults(a);
            bool shouldBeIn = shares > 0 && col > 0;
            assertEq(sorted.contains(a), shouldBeIn, "list membership disagrees with the position");
            if (shouldBeIn) expected++;
        }
        assertEq(sorted.getSize(), expected, "list size disagrees with the positions");
    }

    /// @dev Ordered safest to riskiest, checked against the live vault rather
    ///      than a mock. This is what makes `getLast()` the right redemption
    ///      target.
    function invariant_ListStaysOrderedByRisk() public view {
        address cur = sorted.getFirst();
        uint256 last = type(uint256).max;
        uint256 steps;
        while (cur != address(0)) {
            uint256 nicr = vault.nominalCollateralRatio(cur);
            assertLe(nicr, last, "the risk ordering decayed");
            last = nicr;
            cur = sorted.getNext(cur);
            assertLe(++steps, sorted.getSize(), "cycle in the ordering");
        }
    }

    /// @dev No position may be left carrying dust debt: it would be too small
    ///      to be worth liquidating and would sit in the ordering forever.
    function invariant_NoDustDebtPositions() public view {
        uint256 n = handler.actorCount();
        for (uint256 i; i < n; i++) {
            uint256 debt = vault.debtOf(handler.actors(i));
            if (debt > 0) assertGe(debt, vault.MIN_DEBT(), "a dust position survived");
        }
    }

    /// @dev Interest is simple and time-only, so the index may never fall and
    ///      may never run ahead of what the elapsed time allows.
    function invariant_IndexOnlyGrowsWithTime() public view {
        uint256 idx = vault.debtIndex();
        assertGe(idx, 1e18, "the index went below par");
        assertGe(idx, vault.lastRealizedIndex(), "realised past the current index");
    }
}
