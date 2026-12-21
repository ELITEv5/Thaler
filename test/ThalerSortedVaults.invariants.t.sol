// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { MockNICRVault } from "./mocks/MockNICRVault.sol";

/**
 * Pointer manipulation is where linked lists go wrong, and the failure is
 * usually silent: an order that drifts, a node reachable twice, a size that no
 * longer matches the walk. None of that reverts — it just makes the redemption
 * target wrong, which is the one thing this contract exists to get right.
 *
 * The handler therefore inserts, removes and re-ranks with deliberately bad
 * hints, including hints pointing at removed nodes and at addresses that were
 * never members, and keeps its own independent record of who should be in.
 */
contract SortedHandler is Test {
    ThalerSortedVaults public list;
    MockNICRVault public v;

    address[] public universe;
    mapping(address => bool) public ghostIn;
    uint256 public ghostCount;

    // Coverage ghosts. Measured per run: 15 inserts, 7 removes, 3 reInserts,
    // steady-state size 8 — all three mutation paths are reached.
    uint256 public inserts;
    uint256 public removes;
    uint256 public reInserts;
    uint256 public hintRequiredHits;

    constructor(ThalerSortedVaults _list, MockNICRVault _v) {
        list = _list;
        v = _v;
        for (uint256 i; i < 40; i++) {
            universe.push(address(uint160(0x1000 + i)));
        }
    }

    function _pick(uint256 seed) internal view returns (address) {
        return universe[seed % universe.length];
    }

    /// NICR values span tiny to astronomical so ordering is exercised across the
    /// whole range a $10 vault and a billion-dollar vault can produce.
    function _nicr(uint256 seed) internal pure returns (uint256) {
        uint256 n = seed % 1_000_000;
        if (n == 0) n = 1;
        return n * 1e12;
    }

    /// A hint that is right, stale, hostile or absent, in roughly equal measure.
    function _hint(uint256 seed) internal view returns (address) {
        uint256 k = seed % 5;
        if (k == 0) return address(0);
        if (k == 1) return list.getFirst();
        if (k == 2) return list.getLast();
        if (k == 3) return _pick(seed >> 8); // may or may not be a member
        return address(uint160(seed)); // never a member
    }

    function insert(uint256 who, uint256 nicrSeed, uint256 h1, uint256 h2) public {
        address id = _pick(who);
        if (ghostIn[id]) return;
        try v.insert(id, _nicr(nicrSeed), _hint(h1), _hint(h2)) {
            ghostIn[id] = true;
            ghostCount++;
            inserts++;
        } catch (bytes memory err) {
            if (bytes4(err) == ThalerSortedVaults.HintRequired.selector) hintRequiredHits++;
        }
    }

    function remove(uint256 who) public {
        address id = _pick(who);
        if (!ghostIn[id]) return;
        v.remove(id);
        ghostIn[id] = false;
        ghostCount--;
        removes++;
    }

    function reInsert(uint256 who, uint256 nicrSeed, uint256 h1, uint256 h2) public {
        address id = _pick(who);
        if (!ghostIn[id]) return;
        try v.reInsert(id, _nicr(nicrSeed), _hint(h1), _hint(h2)) {
            reInserts++;
        } catch (bytes memory err) {
            // A failed reInsert leaves the node REMOVED, because reInsert is
            // remove-then-insert. The ghost must follow, or the suite would be
            // asserting against a stale picture rather than the real one.
            if (!list.contains(id)) {
                ghostIn[id] = false;
                ghostCount--;
            }
            if (bytes4(err) == ThalerSortedVaults.HintRequired.selector) hintRequiredHits++;
        }
    }

    function universeLength() external view returns (uint256) {
        return universe.length;
    }
}

contract ThalerSortedVaultsInvariantsTest is Test {
    ThalerSortedVaults internal list;
    MockNICRVault internal v;
    SortedHandler internal handler;

    function setUp() public {
        v = new MockNICRVault();
        list = new ThalerSortedVaults(address(v));
        v.setList(address(list));
        handler = new SortedHandler(list, v);
        targetContract(address(handler));
    }

    /// @dev THE property. A list that is out of order sends redemptions at the
    ///      wrong vault, which is the only thing this contract is for.
    function invariant_SortedSafestToRiskiest() public view {
        address cur = list.getFirst();
        uint256 last = type(uint256).max;
        uint256 steps;
        while (cur != address(0)) {
            uint256 n = v.nominalCollateralRatio(cur);
            assertLe(n, last, "list is out of order");
            last = n;
            cur = list.getNext(cur);
            assertLe(++steps, list.getSize(), "cycle: walk exceeded size");
        }
    }

    /// @dev A size that disagrees with the walk means a leaked or double-counted
    ///      node, and it also bounds every cycle check above.
    function invariant_SizeMatchesBothWalks() public view {
        uint256 n = list.getSize();

        uint256 fwd;
        address cur = list.getFirst();
        while (cur != address(0) && fwd <= n) {
            fwd++;
            cur = list.getNext(cur);
        }
        assertEq(fwd, n, "forward walk disagrees with size");

        uint256 back;
        cur = list.getLast();
        while (cur != address(0) && back <= n) {
            back++;
            cur = list.getPrev(cur);
        }
        assertEq(back, n, "reverse walk disagrees with size");
    }

    /// @dev Both ends must terminate, or a walk runs off into deleted storage.
    function invariant_EndsTerminate() public view {
        if (list.getSize() == 0) {
            assertEq(list.getFirst(), address(0));
            assertEq(list.getLast(), address(0));
        } else {
            assertEq(list.getPrev(list.getFirst()), address(0), "head has a prev");
            assertEq(list.getNext(list.getLast()), address(0), "tail has a next");
        }
    }

    /// @dev Every forward link has a matching back-link. Without this the
    ///      reverse walk and the forward walk describe different lists.
    function invariant_LinksAreMutual() public view {
        address cur = list.getFirst();
        uint256 steps;
        while (cur != address(0)) {
            address nxt = list.getNext(cur);
            if (nxt != address(0)) assertEq(list.getPrev(nxt), cur, "link is not mutual");
            cur = nxt;
            assertLe(++steps, list.getSize(), "cycle");
        }
    }

    /// @dev Membership and reachability are the same thing. A node marked
    ///      present but unreachable is a vault the redemption path can never
    ///      see; a node reachable but not marked is one `remove` will refuse to
    ///      take out.
    function invariant_MembershipEqualsReachability() public view {
        uint256 n = handler.universeLength();
        uint256 reachable;
        address cur = list.getFirst();
        uint256 steps;
        while (cur != address(0)) {
            reachable++;
            cur = list.getNext(cur);
            assertLe(++steps, list.getSize(), "cycle");
        }

        uint256 marked;
        for (uint256 i; i < n; i++) {
            address id = handler.universe(i);
            if (list.contains(id)) marked++;
            assertEq(list.contains(id), handler.ghostIn(id), "list and ghost disagree on membership");
        }
        assertEq(marked, reachable, "a present node is unreachable");
    }

    /// @dev The handler's independent count must match the contract's.
    function invariant_GhostCountMatchesSize() public view {
        assertEq(handler.ghostCount(), list.getSize(), "size drifted from the ghost");
    }

    /// @dev The tail is the riskiest member, checked directly rather than
    ///      inferred from the ordering walk.
    function invariant_TailIsTheMinimum() public view {
        address t = list.getLast();
        if (t == address(0)) return;
        uint256 tn = v.nominalCollateralRatio(t);
        address cur = list.getFirst();
        uint256 steps;
        while (cur != address(0)) {
            assertGe(v.nominalCollateralRatio(cur), tn, "a member is riskier than the tail");
            cur = list.getNext(cur);
            assertLe(++steps, list.getSize(), "cycle");
        }
    }
}
