// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { MockNICRVault } from "./mocks/MockNICRVault.sol";

contract ThalerSortedVaultsTest is Test {
    ThalerSortedVaults internal list;
    MockNICRVault internal v;

    address internal constant A = address(0xA1);
    address internal constant B = address(0xB2);
    address internal constant C = address(0xC3);
    address internal constant D = address(0xD4);

    function setUp() public {
        v = new MockNICRVault();
        list = new ThalerSortedVaults(address(v));
        v.setList(address(list));
    }

    // ── structural checker, run after every mutating test ────────────────────

    /// Walks the list from both ends and proves: sorted safest→riskiest, size
    /// is accurate, the ends terminate, the back-links mirror the forward links,
    /// and nothing is reachable twice.
    function _assertWellFormed() internal view {
        uint256 n = list.getSize();
        if (n == 0) {
            assertEq(list.getFirst(), address(0), "empty list has a head");
            assertEq(list.getLast(), address(0), "empty list has a tail");
            return;
        }

        assertEq(list.getPrev(list.getFirst()), address(0), "head has a prev");
        assertEq(list.getNext(list.getLast()), address(0), "tail has a next");

        address cur = list.getFirst();
        uint256 seen;
        uint256 lastNICR = type(uint256).max;
        while (cur != address(0)) {
            assertTrue(list.contains(cur), "reachable node not marked present");
            uint256 cn = v.nominalCollateralRatio(cur);
            assertLe(cn, lastNICR, "list is out of order");
            lastNICR = cn;

            address nxt = list.getNext(cur);
            if (nxt != address(0)) {
                assertEq(list.getPrev(nxt), cur, "back-link does not mirror");
            }
            seen++;
            assertLe(seen, n, "walk exceeded size: the list has a cycle");
            cur = nxt;
        }
        assertEq(seen, n, "size disagrees with the walk");

        // And the same walk backwards must see the same count.
        cur = list.getLast();
        uint256 seenBack;
        while (cur != address(0)) {
            seenBack++;
            assertLe(seenBack, n, "reverse walk exceeded size");
            cur = list.getPrev(cur);
        }
        assertEq(seenBack, n, "reverse walk disagrees with size");
    }

    // ── basics ───────────────────────────────────────────────────────────────

    function test_StartsEmpty() public view {
        assertTrue(list.isEmpty());
        assertEq(list.getSize(), 0);
        assertEq(list.getFirst(), address(0));
        assertEq(list.getLast(), address(0));
    }

    function test_InsertIntoEmpty() public {
        v.insert(A, 200e18, address(0), address(0));
        assertEq(list.getFirst(), A);
        assertEq(list.getLast(), A);
        assertEq(list.getSize(), 1);
        _assertWellFormed();
    }

    function test_OrdersSafestFirstRiskiestLast() public {
        v.insert(B, 150e18, address(0), address(0));
        v.insert(A, 300e18, address(0), address(0));
        v.insert(C, 111e18, address(0), address(0));

        assertEq(list.getFirst(), A, "safest must be first");
        assertEq(list.getLast(), C, "riskiest must be last");
        assertEq(list.getNext(A), B);
        assertEq(list.getNext(B), C);
        _assertWellFormed();
    }

    /// The whole point of the list: the riskiest vault, for redemption.
    function test_GetLastIsAlwaysTheRiskiest() public {
        v.insert(A, 300e18, address(0), address(0));
        v.insert(B, 150e18, address(0), address(0));
        assertEq(list.getLast(), B);

        v.insert(C, 120e18, address(0), address(0));
        assertEq(list.getLast(), C);

        v.insert(D, 400e18, address(0), address(0)); // safest: must not displace
        assertEq(list.getLast(), C);
        assertEq(list.getFirst(), D);
        _assertWellFormed();
    }

    // ── hints ────────────────────────────────────────────────────────────────

    function test_GoodHintPlacesCorrectly() public {
        v.insert(A, 300e18, address(0), address(0));
        v.insert(C, 100e18, address(0), address(0));
        // B belongs between A and C and says so.
        v.insert(B, 200e18, A, C);
        assertEq(list.getNext(A), B);
        assertEq(list.getNext(B), C);
        _assertWellFormed();
    }

    /// A hint is an optimisation, never a trusted input.
    function test_WrongHintStillPlacesCorrectly() public {
        v.insert(A, 300e18, address(0), address(0));
        v.insert(C, 100e18, address(0), address(0));
        // Deliberately inverted hints.
        v.insert(B, 200e18, C, A);
        assertEq(list.getNext(A), B, "a bad hint must not corrupt the order");
        assertEq(list.getNext(B), C);
        _assertWellFormed();
    }

    function test_HintToNonMemberIsIgnored() public {
        v.insert(A, 300e18, address(0), address(0));
        v.insert(C, 100e18, address(0), address(0));
        v.insert(B, 200e18, address(0xDEAD), address(0xBEEF));
        assertEq(list.getNext(A), B);
        _assertWellFormed();
    }

    function test_StaleHintToRemovedNodeIsIgnored() public {
        v.insert(A, 300e18, address(0), address(0));
        v.insert(B, 200e18, address(0), address(0));
        v.insert(C, 100e18, address(0), address(0));
        v.remove(B);
        // D points at B, which no longer exists.
        v.insert(D, 150e18, B, B);
        assertEq(list.getNext(A), D);
        assertEq(list.getNext(D), C);
        _assertWellFormed();
    }

    // ── removal ──────────────────────────────────────────────────────────────

    function test_RemoveHeadMiddleTail() public {
        v.insert(A, 400e18, address(0), address(0));
        v.insert(B, 300e18, address(0), address(0));
        v.insert(C, 200e18, address(0), address(0));
        v.insert(D, 100e18, address(0), address(0));

        v.remove(A); // head
        assertEq(list.getFirst(), B);
        _assertWellFormed();

        v.remove(C); // middle
        assertEq(list.getNext(B), D);
        _assertWellFormed();

        v.remove(D); // tail
        assertEq(list.getLast(), B);
        _assertWellFormed();

        v.remove(B); // last one standing
        assertTrue(list.isEmpty());
        _assertWellFormed();
    }

    function test_RemoveThenReinsertSameAddress() public {
        v.insert(A, 200e18, address(0), address(0));
        v.remove(A);
        assertFalse(list.contains(A));
        v.insert(A, 150e18, address(0), address(0));
        assertTrue(list.contains(A));
        assertEq(list.getSize(), 1);
        _assertWellFormed();
    }

    // ── reInsert ─────────────────────────────────────────────────────────────

    function test_ReInsertMovesToNewRank() public {
        v.insert(A, 400e18, address(0), address(0));
        v.insert(B, 300e18, address(0), address(0));
        v.insert(C, 200e18, address(0), address(0));

        // B borrows more and becomes the riskiest.
        v.reInsert(B, 100e18, address(0), address(0));
        assertEq(list.getLast(), B);
        assertEq(list.getNext(A), C);
        assertEq(list.getSize(), 3, "reInsert must not change size");
        _assertWellFormed();

        // B repays and becomes the safest.
        v.reInsert(B, 900e18, address(0), address(0));
        assertEq(list.getFirst(), B);
        _assertWellFormed();
    }

    // ── guards ───────────────────────────────────────────────────────────────

    function test_OnlyVaultMayMutate() public {
        vm.expectRevert(ThalerSortedVaults.NotVault.selector);
        list.insert(A, address(0), address(0));
    }

    function test_OnlyVaultMayRemove() public {
        v.insert(A, 200e18, address(0), address(0));
        vm.expectRevert(ThalerSortedVaults.NotVault.selector);
        list.remove(A);
    }

    function test_DuplicateInsertReverts() public {
        v.insert(A, 200e18, address(0), address(0));
        vm.expectRevert(ThalerSortedVaults.AlreadyPresent.selector);
        v.insert(A, 300e18, address(0), address(0));
    }

    /// Silent no-ops are how a vault loses track of a borrower.
    function test_RemovingAbsentReverts() public {
        vm.expectRevert(ThalerSortedVaults.NotPresent.selector);
        v.remove(A);
    }

    function test_ReInsertAbsentReverts() public {
        vm.expectRevert(ThalerSortedVaults.NotPresent.selector);
        v.reInsert(A, 100e18, address(0), address(0));
    }

    /// Debt with no collateral has no defined rank and would otherwise become a
    /// permanent redemption target at the tail.
    function test_ZeroNICRReverts() public {
        vm.expectRevert(ThalerSortedVaults.ZeroNICR.selector);
        v.insert(A, 0, address(0), address(0));
    }

    function test_ZeroAddressReverts() public {
        vm.expectRevert(ThalerSortedVaults.ZeroAddress.selector);
        v.insert(address(0), 100e18, address(0), address(0));
    }

    function test_ConstructorRejectsZeroVault() public {
        vm.expectRevert(ThalerSortedVaults.ZeroAddress.selector);
        new ThalerSortedVaults(address(0));
    }

    // ── equal ranks ──────────────────────────────────────────────────────────

    function test_EqualNICRsAllCoexist() public {
        v.insert(A, 200e18, address(0), address(0));
        v.insert(B, 200e18, address(0), address(0));
        v.insert(C, 200e18, address(0), address(0));
        assertEq(list.getSize(), 3);
        _assertWellFormed();
    }

    // ── scale ────────────────────────────────────────────────────────────────

    /// $10 vaults and billion-dollar vaults sort against each other correctly:
    /// NICR is collateral per unit of debt, so position size does not enter it.
    function test_TinyAndHugePositionsRankByRatioNotSize() public {
        // A tiny vault that is very safe.
        v.insert(A, 900e18, address(0), address(0));
        // An enormous vault that is barely safe.
        v.insert(B, 111e18, address(0), address(0));
        assertEq(list.getFirst(), A);
        assertEq(list.getLast(), B, "the risky whale must be the redemption target");
        _assertWellFormed();
    }

    function test_ExtremeNICRValuesDoNotBreakOrdering() public {
        v.insert(A, type(uint256).max, address(0), address(0));
        v.insert(B, 1, address(0), address(0));
        v.insert(C, type(uint128).max, address(0), address(0));
        assertEq(list.getFirst(), A);
        assertEq(list.getLast(), B);
        _assertWellFormed();
    }

    // ── bounded search ───────────────────────────────────────────────────────

    /// An unbounded descent through a large list is a gas-limit DoS. Past the
    /// bound the list demands a hint instead of burning gas.
    function test_LongListWithoutHintDemandsAHint() public {
        uint256 n = list.MAX_SEARCH_STEPS() + 10;
        for (uint256 i; i < n; i++) {
            // Descending NICR, so each lands at the tail: insert with a tail hint.
            address id = address(uint160(1000 + i));
            v.insert(id, (n - i) * 1e18, list.getLast(), address(0));
        }
        assertEq(list.getSize(), n);
        _assertWellFormed();

        // Riskiest of all, with no hint: the descent from the head runs past
        // the bound.
        vm.expectRevert(ThalerSortedVaults.HintRequired.selector);
        v.insert(A, 1, address(0), address(0));

        // With the tail as a hint it is O(1).
        v.insert(A, 1, list.getLast(), address(0));
        assertEq(list.getLast(), A);
        _assertWellFormed();
    }

    /// findInsertPosition is how a caller computes the hint off-chain.
    function test_FindInsertPositionAgreesWithWhereItLands() public {
        v.insert(A, 400e18, address(0), address(0));
        v.insert(B, 200e18, address(0), address(0));
        (address p, address nx) = list.findInsertPosition(300e18, address(0), address(0));
        assertEq(p, A);
        assertEq(nx, B);
        v.insert(C, 300e18, p, nx);
        assertEq(list.getNext(A), C);
        _assertWellFormed();
    }
}
