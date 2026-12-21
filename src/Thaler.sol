// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import { VaultLinked } from "./VaultLinked.sol";
import { ThalerMetadata } from "./ThalerMetadata.sol";

/**
 * ╔══════════════════════════════════════════════════════════════════════════╗
 * ║  THALER (THLR) — the unit of account of the Thaler protocol              ║
 * ║  PulseChain · ERC20 + EIP-2612 · every token in existence is a debt      ║
 * ║                                                                          ║
 * ║  A thaler was a silver coin first struck in Sankt Joachimsthal in 1520.  ║
 * ║  Joachimsthaler → daler → dollar. This is a soft-dollar synthetic minted ║
 * ║  only against locked collateral, by one vault, with no admin keys, no    ║
 * ║  pause, no blacklist, no fee and no supply held by anyone.               ║
 * ╚══════════════════════════════════════════════════════════════════════════╝
 *
 * Vault linkage, including why it is not a one-shot `setVault`, lives in
 * VaultLinked — shared with the oracle so the two can never drift apart.
 * Here `_relinkIsFree()` means zero supply: with no tokens in existence there
 * is no holder a relink could harm.
 *
 * ── WHAT A VAULT CAN AND CANNOT DO ────────────────────────────────────────
 *
 * Because the vault can be repointed during bootstrap, this token deliberately
 * limits what any vault can do. A vault may mint, burn its own balance, and
 * burn an allowance a holder explicitly granted it. A vault may NOT burn from
 * an arbitrary balance. That restriction is the whole point of the design: a
 * holder's tokens can only be destroyed with that holder's approval, so a vault
 * that turns out to be wrong cannot erase balances it was never given rights
 * over. A CDP token that permits arbitrary burns has handed its vault a power
 * no timelock can take back.
 *
 * Unlimited minting by the linked vault is unavoidable in any CDP. The timelock
 * and the expiring window are the mitigation, not a cure. Judge the vault
 * before the window closes.
 *
 * ── DELIBERATE OMISSIONS ──────────────────────────────────────────────────
 *
 * No ReentrancyGuard: `_mint`/`_burn` make no external calls and OZ 5.x ERC20
 * has no transfer hooks, so there is nothing to re-enter. Guarding them would
 * cost every user gas to defend against nothing.
 *
 * No pause, no blacklist, no rescue function, no owner. Each would be an admin
 * key, and the absence of admin keys is the product.
 */
contract Thaler is ERC20Permit, VaultLinked {
    string public constant PROTOCOL_VERSION = "Thaler_v1";

    /// @notice True from the first mint onwards, and never false again.
    bool public everMinted;

    constructor() ERC20("Thaler", "THLR") ERC20Permit("Thaler") VaultLinked() { }

    /// @inheritdoc VaultLinked
    /// @dev Keyed on whether a mint has EVER happened, not on whether supply is
    ///      currently zero.
    ///
    ///      Reading `totalSupply() == 0` looks equivalent and is not: supply can
    ///      return to zero after launch, and did so in a review's test by the
    ///      vault simply burning what it held — at which point the vault became
    ///      repointable again, against the whole intent of fixing it at first
    ///      mint. A latch cannot be walked backwards.
    function _relinkIsFree() internal view override returns (bool) {
        return !everMinted;
    }

    /// @inheritdoc VaultLinked
    /// @dev FALSE, and this is the only vault-linkage rule that differs from
    ///      the oracle's.
    ///
    ///      A borrower repays by having the vault burn their THLR. Repointing
    ///      this token revokes the old vault's permission to burn, so every
    ///      open position becomes unable to repay — and therefore unable to
    ///      recover the collateral locked against its debt, since collateral
    ///      can only be released down to the minimum ratio while debt remains.
    ///      The positions are not merely orphaned, they are frozen.
    ///
    ///      An earlier version allowed this under a seven-day timelock, on the
    ///      reasoning that a notice period made it safe. It does not: notice
    ///      does not give a borrower any way out, because the thing being
    ///      removed is the exit itself. Repointing with live debt is strictly
    ///      worse than leaving a flawed vault in place, which at least lets
    ///      people repay and walk away.
    ///
    ///      So the vault can be repointed freely until the first THLR exists,
    ///      and after that it is fixed. Judge the vault before anyone borrows.
    function _allowsTimelockedRelink() internal pure override returns (bool) {
        return false;
    }

    // ── Supply ───────────────────────────────────────────────────────────────

    /// @notice Mint against collateral locked in the vault.
    function mint(address to, uint256 amount) external onlyVault {
        everMinted = true;
        _mint(to, amount);
    }

    /// @notice Burn tokens the vault already holds.
    function burn(uint256 amount) external onlyVault {
        _burn(msg.sender, amount);
    }

    /// @notice Burn from a holder who has approved the vault. Spends the
    ///         allowance, so a vault can never destroy balance it was not
    ///         granted rights over.
    function burnFrom(address from, uint256 amount) external onlyVault {
        _spendAllowance(from, msg.sender, amount);
        _burn(from, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 18;
    }

    // ── Brand ────────────────────────────────────────────────────────────────

    /// @notice ERC-7572 collection metadata: name, symbol, description and the
    ///         mark, as a self-contained base64 data URI. No gateway, no host,
    ///         no registry — the bytes are the bytecode, so they cannot rot or
    ///         be taken down, and nothing here can change after deployment.
    /// @dev    Wallets do not currently read this for ERC-20s; they read token
    ///         lists, the Trust Wallet assets repo, explorers and price APIs.
    ///         Those still need doing off-chain. This is the durable copy.
    function contractURI() external pure returns (string memory) {
        return ThalerMetadata.contractURI();
    }
}
