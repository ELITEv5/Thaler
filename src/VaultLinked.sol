// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

/**
 * Shared vault-linkage state machine for the Thaler token and oracle.
 *
 * ── WHY BOTH CONTRACTS MUST SHARE THIS ────────────────────────────────────
 *
 * A single irreversible `setVault` on the token — and another on the oracle —
 * is the obvious design and the costly one: it makes the first deployment the
 * only deployment, so correcting a vault means redeploying the whole protocol
 * and re-pointing every downstream integration that ever referenced it.
 *
 * Replacing it on the token alone would achieve nothing: the vault calls the
 * oracle too, so a new vault that the oracle refuses to serve is not a working
 * vault. Both sides have to be repointable over the same window, or neither is.
 *
 * And they have to be the SAME implementation. Two hand-written copies of a
 * security-critical state machine diverge — one gets a fix the other misses.
 * This is the single copy both inherit, with one set of tests behind it.
 *
 * ── THE MODEL ─────────────────────────────────────────────────────────────
 *
 *   1. While the contract holds nothing at risk (`_relinkIsFree()`), the
 *      deployer may link or relink instantly. The token defines that as zero
 *      supply; the oracle as never having served the vault.
 *   2. Otherwise a change must be published and waits VAULT_CHANGE_DELAY, then
 *      anyone may execute it within EXECUTION_WINDOW. After that it goes stale
 *      and must be re-published, so a months-old proposal can never fire on
 *      notice nobody remembers.
 *   3. The clock starts at the FIRST link, not at deployment, so build time is
 *      not charged against the safety window. It never restarts.
 *   4. At `bootstrapEnds` the whole mechanism expires on its own. No action is
 *      required to become immutable — forgetting is the safe default, which is
 *      the opposite of a renounce pattern.
 *   5. `seal()` ends it early and irreversibly.
 */
abstract contract VaultLinked {
    /// @notice The vault contract this one serves.
    address public vault;

    /// @notice Set at construction; the only address that may link a vault.
    address public immutable deployer;

    /// @notice After this timestamp the vault address is frozen forever. Zero
    ///         until the first link starts the clock.
    uint256 public bootstrapEnds;

    /// @notice True once the deployer has permanently given up relinking.
    bool public sealedForever;

    /// @notice Change awaiting its timelock, and when it becomes executable.
    address public pendingVault;
    uint256 public pendingVaultReadyAt;

    /// @notice How long, from the first link, the deployer may change the vault.
    uint256 public constant BOOTSTRAP_WINDOW = 90 days;

    /// @notice Public notice period for a change once the contract is in use.
    uint256 public constant VAULT_CHANGE_DELAY = 7 days;

    /// @notice How long a ripe proposal stays executable before going stale.
    uint256 public constant EXECUTION_WINDOW = 7 days;

    event VaultLinkedTo(address indexed vault, address indexed previous);
    event VaultChangeProposed(address indexed vault, uint256 executableAt);
    event VaultChangeCancelled(address indexed vault);
    event Sealed(uint256 at);
    event BootstrapStarted(uint256 endsAt);

    error NotVault();
    error NotDeployer();
    error ZeroAddress();
    error AlreadySealed();
    error RelinkNotFree();
    error NoPendingChange();
    error TimelockNotElapsed();
    error WindowTooShort();
    error NoVaultLinked();
    error ProposalExpired();

    modifier onlyVault() {
        if (msg.sender != vault || vault == address(0)) revert NotVault();
        _;
    }

    modifier onlyDeployer() {
        if (msg.sender != deployer) revert NotDeployer();
        _;
    }

    constructor() {
        deployer = msg.sender;
    }

    /// @dev Implemented by each contract: true while an instant relink can harm
    ///      nobody. Token: no supply exists. Oracle: it has never served a price
    ///      to its vault, so no position was ever priced by it.
    function _relinkIsFree() internal view virtual returns (bool);

    /// @dev Implemented by each contract: whether a relink is permitted AT ALL
    ///      once `_relinkIsFree()` has stopped being true.
    ///
    ///      The oracle allows it under the timelock, because repointing a price
    ///      feed takes nothing away from anybody: positions are held by the
    ///      vault, not by the oracle.
    ///
    ///      The token does NOT. Repointing the token revokes the old vault's
    ///      permission to burn, and burning is how a borrower repays — so every
    ///      open position is left unable to repay and unable to recover the
    ///      collateral held against its debt. That is strictly worse than
    ///      sealing a flawed vault, which at least lets people exit, so the
    ///      capability was never a remedy for anything. See Thaler.sol.
    function _allowsTimelockedRelink() internal pure virtual returns (bool) {
        return true;
    }

    /// @notice True when the vault address can never change again. Becomes true
    ///         on its own at `bootstrapEnds` even if nobody calls `seal()`.
    function isSealed() public view returns (bool) {
        if (sealedForever) return true;
        return bootstrapEnds != 0 && block.timestamp > bootstrapEnds;
    }

    /// @notice True once the first link has started the bootstrap clock.
    function bootstrapStarted() public view returns (bool) {
        return bootstrapEnds != 0;
    }

    /// @notice Link instantly. Only valid while a relink can harm nobody.
    function linkVault(address _vault) external onlyDeployer {
        if (isSealed()) revert AlreadySealed();
        if (_vault == address(0)) revert ZeroAddress();
        if (!_relinkIsFree()) revert RelinkNotFree();

        if (bootstrapEnds == 0) {
            bootstrapEnds = block.timestamp + BOOTSTRAP_WINDOW;
            emit BootstrapStarted(bootstrapEnds);
        }

        address previous = vault;
        vault = _vault;
        delete pendingVault;
        delete pendingVaultReadyAt;
        emit VaultLinkedTo(_vault, previous);
    }

    /// @notice Begin a timelocked change. A proposal is only accepted if the
    ///         notice period AND a full execution window both fit before
    ///         `bootstrapEnds`, so every accepted proposal is genuinely
    ///         executable and the deadline stays hard with no overhang.
    function proposeVault(address _vault) external onlyDeployer {
        if (!_allowsTimelockedRelink()) revert RelinkNotFree();
        if (isSealed()) revert AlreadySealed();
        if (_vault == address(0)) revert ZeroAddress();
        if (bootstrapEnds == 0) revert NoVaultLinked();
        if (block.timestamp + VAULT_CHANGE_DELAY + EXECUTION_WINDOW > bootstrapEnds) {
            revert WindowTooShort();
        }

        pendingVault = _vault;
        pendingVaultReadyAt = block.timestamp + VAULT_CHANGE_DELAY;
        emit VaultChangeProposed(_vault, pendingVaultReadyAt);
    }

    /// @notice Execute a proposal whose notice period has elapsed. Permissionless:
    ///         it was published a week ago and anyone who objected has had the
    ///         whole period to act.
    function executeVaultChange() external {
        if (isSealed()) revert AlreadySealed();
        if (pendingVault == address(0)) revert NoPendingChange();
        if (block.timestamp < pendingVaultReadyAt) revert TimelockNotElapsed();
        if (block.timestamp > pendingVaultReadyAt + EXECUTION_WINDOW) revert ProposalExpired();

        address previous = vault;
        vault = pendingVault;
        delete pendingVault;
        delete pendingVaultReadyAt;
        emit VaultLinkedTo(vault, previous);
    }

    /// @notice Abandon a pending change.
    function cancelVaultChange() external onlyDeployer {
        if (pendingVault == address(0)) revert NoPendingChange();
        emit VaultChangeCancelled(pendingVault);
        delete pendingVault;
        delete pendingVaultReadyAt;
    }

    /// @notice Permanently end the bootstrap period. Irreversible.
    function seal() external onlyDeployer {
        if (sealedForever) revert AlreadySealed();
        // Sealing with no vault linked would brick the contract permanently:
        // no vault could ever be linked afterwards.
        if (vault == address(0)) revert NoVaultLinked();
        sealedForever = true;
        delete pendingVault;
        delete pendingVaultReadyAt;
        emit Sealed(block.timestamp);
    }

    /// @notice Target, executable-at and expires-at of any pending change.
    function vaultChangeState()
        external
        view
        returns (address target, uint256 executableAt, uint256 expiresAt)
    {
        if (pendingVault == address(0)) return (address(0), 0, 0);
        return (pendingVault, pendingVaultReadyAt, pendingVaultReadyAt + EXECUTION_WINDOW);
    }

    /// @notice Seconds until the window closes on its own. Zero once shut.
    ///         Before the first link the clock has not started, so this reports
    ///         the full window that will then apply.
    function timeUntilSealed() external view returns (uint256) {
        if (isSealed()) return 0;
        if (bootstrapEnds == 0) return BOOTSTRAP_WINDOW;
        return bootstrapEnds - block.timestamp;
    }
}
