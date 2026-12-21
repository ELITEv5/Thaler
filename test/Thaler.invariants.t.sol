// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { Thaler } from "../src/Thaler.sol";
import { VaultLinked } from "../src/VaultLinked.sol";

/**
 * Stateful invariant suite.
 *
 * The unit tests assert that behaviour we designed on purpose works. These
 * assert that properties we are relying on cannot be broken by ANY ordering of
 * calls the fuzzer can find, including orderings nobody thought of. The handler
 * deliberately lets a hostile caller try everything: strangers calling deployer
 * functions, vaults minting to themselves, time jumping across the seal, vault
 * swaps racing mints, proposals racing expiry.
 */
contract Handler is Test {
    Thaler public thaler;

    address public immutable deployer;
    address[3] public vaults;
    address[3] public users;

    // Ghost state the invariants check the contract against.
    bool public everSealed;
    address public vaultWhenFirstSealed;
    uint256 public bootstrapEndsOnceSet;
    uint256 public ghostMinted;
    uint256 public ghostBurned;
    uint256 public timeAdvanced;
    uint256 public linksMade;
    uint256 public executionsDone;

    /// Remembers which vault was linked the first time any THLR existed.
    bool public everHadSupply;
    address public vaultAtFirstSupply;

    constructor(Thaler _thaler, address _deployer) {
        thaler = _thaler;
        deployer = _deployer;
        vaults = [makeAddr("v1"), makeAddr("v2"), makeAddr("v3")];
        users = [makeAddr("u1"), makeAddr("u2"), makeAddr("u3")];
    }

    /// @dev Records the facts the invariants compare against, after every action.
    function _noteSupply() internal {
        if (!everHadSupply && thaler.totalSupply() > 0) {
            everHadSupply = true;
            vaultAtFirstSupply = thaler.vault();
        }
    }

    function _snapshot() internal {
        _noteSupply();
        if (thaler.isSealed() && !everSealed) {
            everSealed = true;
            vaultWhenFirstSealed = thaler.vault();
        }
        if (thaler.bootstrapEnds() != 0 && bootstrapEndsOnceSet == 0) {
            bootstrapEndsOnceSet = thaler.bootstrapEnds();
        }
    }

    function _caller(uint256 seed) internal view returns (address) {
        uint256 k = seed % 5;
        if (k == 0) return deployer;
        if (k < 3) return vaults[seed % 3];
        return users[seed % 3];
    }

    function linkVault(uint256 who, uint256 which) public {
        vm.prank(_caller(who));
        try thaler.linkVault(vaults[which % 3]) {
            linksMade++;
        } catch { }
        _snapshot();
    }

    function proposeVault(uint256 who, uint256 which) public {
        vm.prank(_caller(who));
        try thaler.proposeVault(vaults[which % 3]) { } catch { }
        _snapshot();
    }

    function executeVaultChange(uint256 who) public {
        vm.prank(_caller(who));
        try thaler.executeVaultChange() {
            executionsDone++;
        } catch { }
        _snapshot();
    }

    function cancelVaultChange(uint256 who) public {
        vm.prank(_caller(who));
        try thaler.cancelVaultChange() { } catch { }
        _snapshot();
    }

    /// @dev Gated: an unweighted seal fires almost immediately and leaves the
    ///      whole pre-seal state space unexplored, which would make every
    ///      invariant guarded on `everSealed` vacuously true.
    function seal(uint256 who) public {
        if (who % 8 != 0) return;
        vm.prank(_caller(who));
        try thaler.seal() { } catch { }
        _snapshot();
    }

    /// @dev Targets vaults as well as users. Minting only to users left every
    ///      vault with a zero balance, so `burn()` could never succeed and that
    ///      whole path went unexercised.
    function mint(uint256 who, uint256 to, uint96 amount) public {
        address target = (to % 2 == 0) ? users[to % 3] : vaults[to % 3];
        vm.prank(_caller(who));
        try thaler.mint(target, amount) {
            ghostMinted += amount;
        } catch { }
        _snapshot();
    }

    /// @dev Approves the CURRENT vault specifically. A random spender almost
    ///      never happened to be the live vault, so `burnFrom` never succeeded.
    function approveLiveVault(uint256 who, uint96 amount) public {
        address v = thaler.vault();
        if (v == address(0)) return;
        vm.prank(_caller(who));
        try thaler.approve(v, amount) { } catch { }
        _snapshot();
    }

    /// @dev Jumps straight to a ripe proposal and executes it. Random 3-day
    ///      warps essentially never cleared the 7-day timelock without a
    ///      cancel, reseal or re-propose intervening, so vault swaps were
    ///      never actually completed by the fuzzer.
    function ripenAndExecute(uint256 who) public {
        (, uint256 executableAt,) = thaler.vaultChangeState();
        if (executableAt == 0) return;
        if (block.timestamp < executableAt) {
            vm.warp(executableAt);
            timeAdvanced += 1;
        }
        vm.prank(_caller(who));
        try thaler.executeVaultChange() {
            executionsDone++;
        } catch { }
        _snapshot();
    }

    function burn(uint256 who, uint96 amount) public {
        address caller = (who % 3 == 0) ? _caller(who) : thaler.vault();
        if (caller == address(0)) caller = _caller(who);
        vm.prank(caller);
        try thaler.burn(amount) {
            ghostBurned += amount;
        } catch { }
        _snapshot();
    }

    function burnFrom(uint256 who, uint256 from, uint96 amount) public {
        vm.prank(thaler.vault() == address(0) ? _caller(who) : thaler.vault());
        try thaler.burnFrom(users[from % 3], amount) {
            ghostBurned += amount;
        } catch { }
        _snapshot();
    }

    function approve(uint256 who, uint256 spender, uint96 amount) public {
        vm.prank(_caller(who));
        try thaler.approve(_caller(spender), amount) { } catch { }
        _snapshot();
    }

    function transfer(uint256 who, uint256 to, uint96 amount) public {
        vm.prank(_caller(who));
        try thaler.transfer(users[to % 3], amount) { } catch { }
        _snapshot();
    }

    /// @dev Bounded to ~3 days so a 64-deep run walks across the 90-day
    ///      boundary gradually instead of leaping past it on the first call.
    function warp(uint32 secs) public {
        vm.warp(block.timestamp + (uint256(secs) % 3 days) + 1);
        timeAdvanced += (uint256(secs) % 3 days) + 1;
        _snapshot();
    }

    function totalHeld() external view returns (uint256 sum) {
        for (uint256 i; i < 3; i++) {
            sum += thaler.balanceOf(users[i]) + thaler.balanceOf(vaults[i]);
        }
        sum += thaler.balanceOf(deployer);
    }
}

contract ThalerInvariantsTest is Test {
    Thaler internal thaler;
    Handler internal handler;

    function setUp() public {
        vm.warp(1_700_000_000);
        thaler = new Thaler();
        handler = new Handler(thaler, address(this));

        // The handler must be able to act as the deployer for the privileged paths.
        targetContract(address(handler));
    }

    /// @dev Supply can only ever be the net of vault-authorised mints and burns.
    function invariant_SupplyEqualsNetMintedByVaults() public view {
        assertEq(thaler.totalSupply(), handler.ghostMinted() - handler.ghostBurned());
    }

    /// @dev No tokens can exist outside the accounts the handler knows about,
    ///      i.e. nothing is minted to an address no vault chose.
    function invariant_AllSupplyIsAccountedFor() public view {
        assertEq(thaler.totalSupply(), handler.totalHeld());
    }

    /// @dev The central guarantee: once sealed, by clock or by hand, the vault
    ///      address is frozen for good no matter what anyone calls afterwards.
    function invariant_VaultFrozenOnceSealed() public view {
        if (handler.everSealed()) {
            assertEq(thaler.vault(), handler.vaultWhenFirstSealed());
            assertTrue(thaler.isSealed(), "sealing must never reverse");
        }
    }

    /// @dev The bootstrap deadline is written exactly once and never moved,
    ///      so nobody can extend their own window by relinking.
    function invariant_BootstrapDeadlineNeverMoves() public view {
        if (handler.bootstrapEndsOnceSet() != 0) {
            assertEq(thaler.bootstrapEnds(), handler.bootstrapEndsOnceSet());
        }
    }

    /// @dev A pending change always carries a full notice period and a bounded
    ///      execution window that both fit inside the bootstrap period.
    /// @dev The token now has NO timelocked relink at all, so nothing can ever
    ///      be pending on it and the vault is fixed from the first mint. This
    ///      replaces the swap-execution coverage that used to live here: with
    ///      the capability gone, the property to hold is that it stays gone.
    function invariant_VaultCanNeverChangeOnceSupplyExists() public view {
        if (handler.everHadSupply()) {
            assertEq(handler.vaultAtFirstSupply(), thaler.vault(), "the vault moved after someone held THLR");
        }
        assertEq(thaler.pendingVault(), address(0), "the token must never hold a pending vault change");
    }

    function invariant_PendingChangeIsWellFormed() public view {
        (address target, uint256 executableAt, uint256 expiresAt) = thaler.vaultChangeState();
        if (target != address(0)) {
            assertGt(executableAt, 0);
            assertEq(expiresAt, executableAt + thaler.EXECUTION_WINDOW());
            assertLe(expiresAt, thaler.bootstrapEnds(), "proposal must fit in the window");
        }
    }

    /// @dev A sealed token always has a real vault. Sealing with none would
    ///      freeze it in a state where it could never mint again.
    function invariant_SealedImpliesAVaultExists() public view {
        if (thaler.isSealed()) {
            assertTrue(thaler.vault() != address(0), "sealed with no vault = bricked");
        }
    }

    /// @dev Supply may only exist once some vault has been linked.
    function invariant_NoSupplyWithoutAVault() public view {
        if (thaler.totalSupply() > 0) {
            assertTrue(thaler.vault() != address(0));
            assertTrue(thaler.bootstrapStarted());
        }
    }
}
