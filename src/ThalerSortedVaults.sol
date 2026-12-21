// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

/**
 * ╔══════════════════════════════════════════════════════════════════════════╗
 * ║  THALER SORTED VAULTS — borrowers ordered by risk                       ║
 * ╚══════════════════════════════════════════════════════════════════════════╝
 *
 * A doubly-linked list of every vault that carries debt, ordered by nominal
 * collateral ratio (NICR = collateral per unit of debt) from safest to riskiest.
 * `getLast()` is the riskiest vault in the system.
 *
 * ── WHY ORDERING BY NICR IS STABLE ────────────────────────────────────────
 *
 * The real collateral ratio is collateral × price / debt. Price is the same for
 * every vault, so it cancels out of any COMPARISON between two vaults: ordering
 * by collateral/debt is identical to ordering by collateral ratio, and a price
 * move re-ranks nobody. The list therefore only needs touching when a vault's
 * own collateral or debt changes — not on every tick of the oracle.
 *
 * That property is load-bearing and it is why Thaler accrues interest through a
 * single global index rather than per-vault. Under per-vault lazy accrual two
 * vaults with identical collateral and identical debt rank differently purely
 * because one was touched more recently, and the list silently decays into the
 * wrong order. With a global index every vault's debt grows in lockstep, the
 * index cancels out of the comparison exactly as price does, and the ordering
 * stays exact forever. This contract stores NICR computed from DEBT SHARES, not
 * from nominal debt, for that reason.
 *
 * ── WHY IT IS A SEPARATE CONTRACT ─────────────────────────────────────────
 *
 * Its own address, its own storage, one writer. Pointer manipulation is where
 * linked lists go wrong, so it is kept where it can be tested on its own and
 * where its invariants — sorted, acyclic, size-accurate, every member present
 * exactly once — are statements about one small contract rather than about a
 * thousand-line vault.
 *
 * ── HINTS ─────────────────────────────────────────────────────────────────
 *
 * Insertion is O(1) when the caller supplies neighbours that bracket the new
 * NICR, and the list falls back to a bounded search when they do not. The
 * search is bounded rather than unbounded on purpose: an unbounded descent
 * through a list with a million members is a gas-limit denial of service, and
 * the only honest way to scale to that size is to require the caller to do the
 * lookup off-chain. `findInsertPosition` is the view that computes it.
 */
contract ThalerSortedVaults {
    /// @notice The one contract allowed to mutate the list.
    address public immutable vault;

    /// @notice Most steps a fallback search may take before demanding a hint.
    ///         Keeps every insertion inside a predictable gas bound however
    ///         large the list grows.
    uint256 public constant MAX_SEARCH_STEPS = 256;

    struct Node {
        address next; // toward the riskiest (lower NICR)
        address prev; // toward the safest (higher NICR)
        bool exists;
    }

    mapping(address => Node) public nodes;
    address public head; // safest
    address public tail; // riskiest
    uint256 public size;

    error NotVault();
    error ZeroAddress();
    error AlreadyPresent();
    error NotPresent();
    error ZeroNICR();
    error HintRequired();

    event NodeInserted(address indexed id, uint256 nicr);
    event NodeRemoved(address indexed id);

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault();
        _;
    }

    constructor(address _vault) {
        if (_vault == address(0)) revert ZeroAddress();
        vault = _vault;
    }

    // ── Reads ────────────────────────────────────────────────────────────────

    function contains(address id) external view returns (bool) {
        return nodes[id].exists;
    }

    function isEmpty() external view returns (bool) {
        return size == 0;
    }

    function getSize() external view returns (uint256) {
        return size;
    }

    function getFirst() external view returns (address) {
        return head;
    }

    function getLast() external view returns (address) {
        return tail;
    }

    function getNext(address id) external view returns (address) {
        return nodes[id].next;
    }

    function getPrev(address id) external view returns (address) {
        return nodes[id].prev;
    }

    // ── Mutations ────────────────────────────────────────────────────────────

    /// @notice Insert `id` at the position its CURRENT NICR sorts to.
    /// @dev    The NICR is read back from the vault rather than passed in. A
    ///         passed-in value is a second source of truth, and a list sorted by
    ///         a number that no longer matches the position it describes is
    ///         worse than no list. The vault must therefore finish writing the
    ///         position before calling.
    /// @param  prevHint a member expected to sit immediately safer than `id`
    /// @param  nextHint a member expected to sit immediately riskier than `id`
    function insert(address id, address prevHint, address nextHint) external onlyVault {
        _insert(id, prevHint, nextHint);
    }

    /// @notice Remove `id` from the list. Reverts if absent, so the vault can
    ///         never silently lose track of a borrower.
    function remove(address id) external onlyVault {
        _remove(id);
    }

    /// @notice Move `id` to the position its new `nicr` sorts to.
    function reInsert(address id, address prevHint, address nextHint) external onlyVault {
        if (!nodes[id].exists) revert NotPresent();
        _remove(id);
        _insert(id, prevHint, nextHint);
    }

    function _insert(address id, address prevHint, address nextHint) internal {
        if (id == address(0)) revert ZeroAddress();
        if (nodes[id].exists) revert AlreadyPresent();
        uint256 nicr = _nicrOf(id);
        // A zero NICR is a vault with debt and no collateral. It has no defined
        // place in the order and must never be inserted, because it would sort
        // below every real vault and make itself the permanent redemption
        // target. The vault is responsible for not holding such a position.
        if (nicr == 0) revert ZeroNICR();

        (address prev, address next) = _findInsertPosition(nicr, prevHint, nextHint);

        nodes[id].exists = true;
        nodes[id].prev = prev;
        nodes[id].next = next;

        if (prev == address(0)) head = id;
        else nodes[prev].next = id;

        if (next == address(0)) tail = id;
        else nodes[next].prev = id;

        unchecked {
            size++;
        }
        emit NodeInserted(id, nicr);
    }

    function _remove(address id) internal {
        if (!nodes[id].exists) revert NotPresent();

        address prev = nodes[id].prev;
        address next = nodes[id].next;

        if (prev == address(0)) head = next;
        else nodes[prev].next = next;

        if (next == address(0)) tail = prev;
        else nodes[next].prev = prev;

        delete nodes[id];
        unchecked {
            size--;
        }
        emit NodeRemoved(id);
    }

    // ── Position finding ─────────────────────────────────────────────────────

    /// @notice True when `nicr` belongs exactly between `prev` and `next`.
    function validInsertPosition(uint256 nicr, address prev, address next)
        public
        view
        returns (bool)
    {
        if (prev == address(0) && next == address(0)) return size == 0;
        if (prev == address(0)) return head == next && nicr >= _nicrOf(next);
        if (next == address(0)) return tail == prev && nicr <= _nicrOf(prev);
        return nodes[prev].next == next && _nicrOf(prev) >= nicr && nicr >= _nicrOf(next);
    }

    /// @notice The neighbours `nicr` sorts between. Compute this off-chain and
    ///         pass the result as hints; on-chain it is bounded by
    ///         MAX_SEARCH_STEPS and will revert rather than burn unbounded gas.
    function findInsertPosition(uint256 nicr, address prevHint, address nextHint)
        external
        view
        returns (address, address)
    {
        return _findInsertPosition(nicr, prevHint, nextHint);
    }

    function _findInsertPosition(uint256 nicr, address prevHint, address nextHint)
        internal
        view
        returns (address, address)
    {
        if (size == 0) return (address(0), address(0));

        address prev = prevHint;
        address next = nextHint;

        // Discard hints that no longer refer to members: a hint is an
        // optimisation, never a trusted input.
        if (prev != address(0) && !nodes[prev].exists) prev = address(0);
        if (next != address(0) && !nodes[next].exists) next = address(0);

        if (prev == address(0) && next == address(0)) {
            // No usable hint: descend from the safest end.
            return _descend(nicr, head);
        }
        if (prev == address(0)) {
            return _ascend(nicr, next);
        }
        if (next == address(0)) {
            return _descend(nicr, prev);
        }
        if (validInsertPosition(nicr, prev, next)) return (prev, next);
        return _descend(nicr, prev);
    }

    /// @dev Walk from `startId` toward the riskiest end until `nicr` fits.
    function _descend(uint256 nicr, address startId) internal view returns (address, address) {
        if (startId == address(0)) return _ascend(nicr, tail);
        // If nicr is safer than the start, the answer is above it: ascend.
        if (_nicrOf(startId) < nicr) return _ascend(nicr, startId);

        address prev = startId;
        address next = nodes[startId].next;
        uint256 steps;
        while (!validInsertPosition(nicr, prev, next)) {
            prev = next;
            if (prev == address(0)) revert HintRequired();
            next = nodes[prev].next;
            unchecked {
                if (++steps > MAX_SEARCH_STEPS) revert HintRequired();
            }
        }
        return (prev, next);
    }

    /// @dev Walk from `startId` toward the safest end until `nicr` fits.
    function _ascend(uint256 nicr, address startId) internal view returns (address, address) {
        if (startId == address(0)) return _descend(nicr, head);
        // If nicr is riskier than the start, the answer is below it: descend.
        if (_nicrOf(startId) > nicr) return _descend(nicr, startId);

        address next = startId;
        address prev = nodes[startId].prev;
        uint256 steps;
        while (!validInsertPosition(nicr, prev, next)) {
            next = prev;
            if (next == address(0)) revert HintRequired();
            prev = nodes[next].prev;
            unchecked {
                if (++steps > MAX_SEARCH_STEPS) revert HintRequired();
            }
        }
        return (prev, next);
    }

    /// @dev NICR is read back from the vault rather than stored here, so the
    ///      list can never disagree with the position it is ordering. One
    ///      source of truth; a stored copy is a second one waiting to go stale.
    function _nicrOf(address id) internal view returns (uint256) {
        return IThalerNICR(vault).nominalCollateralRatio(id);
    }
}

interface IThalerNICR {
    function nominalCollateralRatio(address user) external view returns (uint256);
}
