// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test } from "forge-std/Test.sol";
import { Thaler } from "../src/Thaler.sol";
import { VaultLinked } from "../src/VaultLinked.sol";
import { ThalerMetadata } from "../src/ThalerMetadata.sol";
import { IERC20Errors } from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract ThalerTest is Test {
    Thaler internal thaler;

    address internal deployer = address(this);
    address internal vaultA = makeAddr("vaultA");
    address internal vaultB = makeAddr("vaultB");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        vm.warp(1_700_000_000); // a sane starting timestamp
        thaler = new Thaler();
    }

    function _linkAndMint(address to, uint256 amount) internal {
        thaler.linkVault(vaultA);
        _mint(to, amount);
    }

    function _mint(address to, uint256 amount) internal {
        vm.prank(thaler.vault());
        thaler.mint(to, amount);
    }

    // ── Metadata ─────────────────────────────────────────────────────────────

    function test_Metadata() public view {
        assertEq(thaler.name(), "Thaler");
        assertEq(thaler.symbol(), "THLR");
        assertEq(thaler.decimals(), 18);
        assertEq(thaler.totalSupply(), 0);
        assertEq(thaler.PROTOCOL_VERSION(), "Thaler_v1");
        assertEq(thaler.deployer(), deployer);
        assertEq(thaler.vault(), address(0));
    }

    /// @dev The clock must measure production exposure, not build time: a token
    ///      with no vault can mint nothing, so deployment alone must not start it.
    function test_ClockDoesNotStartAtDeployment() public {
        assertFalse(thaler.bootstrapStarted());
        assertEq(thaler.bootstrapEnds(), 0);
        assertFalse(thaler.isSealed());
        assertEq(thaler.timeUntilSealed(), 90 days);

        vm.warp(block.timestamp + 365 days); // a year spent building the vault
        assertFalse(thaler.isSealed(), "an unlinked token must never self-seal");

        thaler.linkVault(vaultA);
        assertTrue(thaler.bootstrapStarted());
        assertEq(thaler.bootstrapEnds(), block.timestamp + 90 days);
        assertEq(thaler.timeUntilSealed(), 90 days);
    }

    function test_RelinkDoesNotRestartTheClock() public {
        thaler.linkVault(vaultA);
        uint256 endsAt = thaler.bootstrapEnds();

        vm.warp(block.timestamp + 30 days);
        thaler.linkVault(vaultB); // still zero supply, still free
        assertEq(thaler.bootstrapEnds(), endsAt, "relinking must not extend the window");
        assertEq(thaler.timeUntilSealed(), 60 days);
    }


    // ── Brand metadata ───────────────────────────────────────────────────────

    /// @dev Pins the embedded mark byte-for-byte. If anyone edits the SVG or the
    ///      JSON, this fails — the logo is immutable once deployed, so a silent
    ///      change to it must never slip through.
    function test_ContractURIIsPinnedExactly() public view {
        string memory uri = thaler.contractURI();
        assertEq(keccak256(bytes(uri)), ThalerMetadata.URI_HASH);
    }

    function test_ContractURIIsASelfContainedDataURI() public view {
        bytes memory uri = bytes(thaler.contractURI());
        assertGt(uri.length, 1000);

        bytes memory prefix = bytes("data:application/json;base64,");
        for (uint256 i; i < prefix.length; i++) {
            assertEq(uri[i], prefix[i], "must be an inline data URI");
        }

        // No off-chain dependency may appear anywhere in the payload: an http,
        // ipfs or ar link in an immutable contract is a link that can rot.
        assertFalse(_contains(uri, "http"), "no http dependency");
        assertFalse(_contains(uri, "ipfs"), "no ipfs dependency");
        assertFalse(_contains(uri, "ar://"), "no arweave dependency");
    }

    function _contains(bytes memory haystack, string memory needleStr)
        internal
        pure
        returns (bool)
    {
        bytes memory needle = bytes(needleStr);
        if (needle.length > haystack.length) return false;
        for (uint256 i; i <= haystack.length - needle.length; i++) {
            bool hit = true;
            for (uint256 j; j < needle.length; j++) {
                if (haystack[i + j] != needle[j]) {
                    hit = false;
                    break;
                }
            }
            if (hit) return true;
        }
        return false;
    }

    // ── Mint / burn authority ────────────────────────────────────────────────

    function test_OnlyVaultCanMint() public {
        thaler.linkVault(vaultA);

        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotVault.selector);
        thaler.mint(alice, 1e18);

        vm.prank(deployer);
        vm.expectRevert(VaultLinked.NotVault.selector);
        thaler.mint(alice, 1e18);

        vm.prank(vaultA);
        thaler.mint(alice, 1e18);
        assertEq(thaler.balanceOf(alice), 1e18);
        assertEq(thaler.totalSupply(), 1e18);
    }

    function test_MintRevertsBeforeAnyVaultLinked() public {
        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotVault.selector);
        thaler.mint(alice, 1e18);
    }

    function test_VaultBurnsOwnBalance() public {
        _linkAndMint(vaultA, 5e18);

        vm.prank(vaultA);
        thaler.burn(2e18);

        assertEq(thaler.balanceOf(vaultA), 3e18);
        assertEq(thaler.totalSupply(), 3e18);
    }

    function test_BurnFromRequiresAllowance() public {
        _linkAndMint(alice, 10e18);

        // No approval yet: the vault cannot touch Alice's balance.
        vm.prank(vaultA);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, vaultA, 0, 4e18)
        );
        thaler.burnFrom(alice, 4e18);

        vm.prank(alice);
        thaler.approve(vaultA, 4e18);

        vm.prank(vaultA);
        thaler.burnFrom(alice, 4e18);

        assertEq(thaler.balanceOf(alice), 6e18);
        assertEq(thaler.allowance(alice, vaultA), 0);
    }

    /// @dev A CDP token that lets its vault burn any balance outright has handed
    ///      it a power no timelock can take back. This asserts the capability is
    ///      genuinely absent, not merely discouraged.
    function test_VaultCannotBurnUnapprovedBalance() public {
        _linkAndMint(alice, 10e18);

        vm.prank(vaultA);
        vm.expectRevert();
        thaler.burnFrom(alice, 1);

        assertEq(thaler.balanceOf(alice), 10e18);
    }

    function test_StrangerCannotBurn() public {
        _linkAndMint(alice, 10e18);
        vm.prank(alice);
        thaler.approve(stranger, 10e18);

        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotVault.selector);
        thaler.burnFrom(alice, 1e18);

        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotVault.selector);
        thaler.burn(1e18);
    }

    // ── linkVault: free only while worthless ─────────────────────────────────

    function test_LinkVaultFreelyWhileSupplyZero() public {
        thaler.linkVault(vaultA);
        assertEq(thaler.vault(), vaultA);

        thaler.linkVault(vaultB); // still zero supply, still free
        assertEq(thaler.vault(), vaultB);
    }

    function test_LinkVaultRevertsOnceSupplyExists() public {
        _linkAndMint(alice, 1);

        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.linkVault(vaultB);
    }


    function test_LinkVaultRejectsZeroAndStrangers() public {
        vm.expectRevert(VaultLinked.ZeroAddress.selector);
        thaler.linkVault(address(0));

        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotDeployer.selector);
        thaler.linkVault(vaultA);
    }

    // ── the token has no timelocked relink ───────────────────────────────────

    /// @dev REGRESSION, from an external review. The token used to allow the
    ///      vault to be repointed under a seven-day timelock at ANY supply. A
    ///      borrower repays by having the vault burn their THLR, so repointing
    ///      revoked the only route out of every open position: unable to repay,
    ///      and therefore unable to recover collateral, since collateral is
    ///      only released down to the minimum ratio while debt remains. Notice
    ///      does not help when the thing being withdrawn is the exit itself.
    function test_ProposeVaultIsRefusedOutright() public {
        thaler.linkVault(vaultA);
        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.proposeVault(vaultB);

        _mint(alice, 100e18);
        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.proposeVault(vaultB);
    }

    function test_ProposeVaultStillRejectsStrangers() public {
        thaler.linkVault(vaultA);
        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotDeployer.selector);
        thaler.proposeVault(vaultB);
    }

    /// The vault is repointable until the first THLR exists, and fixed after.
    function test_VaultIsFreeToRepointUntilTheFirstMintThenFixed() public {
        thaler.linkVault(vaultA);
        thaler.linkVault(vaultB);
        thaler.linkVault(vaultA); // any number of times, while supply is zero
        assertEq(thaler.vault(), vaultA);

        _mint(alice, 1e18);

        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.linkVault(vaultB);
        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.proposeVault(vaultB);
        assertEq(thaler.vault(), vaultA, "the vault must be fixed once anyone holds THLR");
    }

    /// And the consequence that matters: a borrower's route out cannot be taken
    /// away from them, because there is no longer any way to take it.
    function test_NoPathCanStrandAHolder() public {
        thaler.linkVault(vaultA);
        _mint(alice, 100e18);

        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.linkVault(vaultB);
        vm.expectRevert(VaultLinked.RelinkNotFree.selector);
        thaler.proposeVault(vaultB);
        assertEq(thaler.pendingVault(), address(0), "nothing can ever be pending");

        vm.expectRevert(VaultLinked.NoPendingChange.selector);
        thaler.executeVaultChange();

        // The linked vault can still burn, which is what repayment needs.
        vm.prank(alice);
        thaler.approve(vaultA, 100e18);
        vm.prank(vaultA);
        thaler.burnFrom(alice, 100e18);
        assertEq(thaler.balanceOf(alice), 0);
    }












    // ── Sealing ──────────────────────────────────────────────────────────────

    function test_SealIsImmediateAndIrreversible() public {
        _linkAndMint(alice, 1e18);
        thaler.seal();

        assertTrue(thaler.isSealed());
        assertEq(thaler.timeUntilSealed(), 0);

        vm.expectRevert(VaultLinked.AlreadySealed.selector);
        thaler.seal();
        vm.expectRevert(VaultLinked.AlreadySealed.selector);
        thaler.linkVault(vaultB);
    }


    /// @dev The safe default: doing nothing makes the token immutable.
    function test_AutoSealsAtWindowEndWithNoAction() public {
        _linkAndMint(alice, 1e18);
        assertFalse(thaler.isSealed());

        vm.warp(thaler.bootstrapEnds() + 1);

        assertTrue(thaler.isSealed());
        assertFalse(thaler.sealedForever(), "auto-seal is by clock, not by flag");
        vm.expectRevert(VaultLinked.AlreadySealed.selector);
        thaler.linkVault(vaultB);
    }

    function test_MintStillWorksForeverAfterSealing() public {
        _linkAndMint(alice, 1e18);
        thaler.seal();
        vm.warp(block.timestamp + 3650 days);

        vm.prank(vaultA);
        thaler.mint(bob, 7e18);
        assertEq(thaler.balanceOf(bob), 7e18);
    }

    /// @dev REGRESSION, found by the invariant coverage probe: sealing before a
    ///      vault was ever linked froze the token in a state where no vault
    ///      could ever be linked, making it permanently unable to mint.
    function test_SealBeforeAnyVaultLinkedReverts() public {
        vm.expectRevert(VaultLinked.NoVaultLinked.selector);
        thaler.seal();

        assertFalse(thaler.isSealed());
        thaler.linkVault(vaultA);
        thaler.seal();
        assertTrue(thaler.isSealed());
    }

    function test_SealOnlyByDeployer() public {
        vm.prank(stranger);
        vm.expectRevert(VaultLinked.NotDeployer.selector);
        thaler.seal();
    }

    // ── EIP-2612 permit ──────────────────────────────────────────────────────

    function test_PermitLetsAVaultBurnInOneTransaction() public {
        uint256 pk = 0xA11CE;
        address signer = vm.addr(pk);
        thaler.linkVault(vaultA);
        vm.prank(vaultA);
        thaler.mint(signer, 10e18);

        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                signer,
                vaultA,
                4e18,
                thaler.nonces(signer),
                deadline
            )
        );
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", thaler.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        thaler.permit(signer, vaultA, 4e18, deadline, v, r, s);
        assertEq(thaler.allowance(signer, vaultA), 4e18);

        vm.prank(vaultA);
        thaler.burnFrom(signer, 4e18);
        assertEq(thaler.balanceOf(signer), 6e18);
    }

    // ── Fuzz ─────────────────────────────────────────────────────────────────

    function testFuzz_SupplyTracksMintAndBurn(uint128 mintAmt, uint128 burnAmt) public {
        vm.assume(mintAmt > 0);
        burnAmt = uint128(bound(burnAmt, 0, mintAmt));

        thaler.linkVault(vaultA);
        vm.startPrank(vaultA);
        thaler.mint(vaultA, mintAmt);
        thaler.burn(burnAmt);
        vm.stopPrank();

        assertEq(thaler.totalSupply(), uint256(mintAmt) - burnAmt);
        assertEq(thaler.balanceOf(vaultA), uint256(mintAmt) - burnAmt);
    }

    function testFuzz_NoOneButTheVaultEverMints(address caller, uint96 amt) public {
        thaler.linkVault(vaultA);
        vm.assume(caller != vaultA);

        vm.prank(caller);
        vm.expectRevert(VaultLinked.NotVault.selector);
        thaler.mint(caller, amt);
        assertEq(thaler.totalSupply(), 0);
    }

    function testFuzz_VaultFrozenAfterWindowRegardlessOfTiming(uint256 t) public {
        _linkAndMint(alice, 1e18);
        t = bound(t, thaler.bootstrapEnds() + 1, thaler.bootstrapEnds() + 3650 days);
        vm.warp(t);

        assertTrue(thaler.isSealed());
        vm.expectRevert(VaultLinked.AlreadySealed.selector);
        thaler.linkVault(vaultB);
        assertEq(thaler.vault(), vaultA);
    }
}
