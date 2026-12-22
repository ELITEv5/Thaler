// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { console2 } from "forge-std/Test.sol";
import { ThalerVaultTestBase } from "./ThalerVault.t.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";

/**
 * `liquidateFromStabilityPool` takes no insertion hints. A partial offset
 * leaves the vault in the list at a NEW position — safer than before, because
 * collateral leaves at the bonus ratio, which near the liquidation threshold is
 * below the vault's own ratio — and the list has to walk there.
 *
 * `_syncList` substitutes the node's current neighbours when no hint is given,
 * so the walk starts adjacent rather than from the head of the list. The
 * question these tests answer is whether that is enough: the walk is still
 * O(distance moved), and `MAX_SEARCH_STEPS` is 256.
 */
contract SortedListLivenessTest is ThalerVaultTestBase {
    function _debtCeiling() internal pure override returns (uint256) {
        return 1e40;
    }

    function setUp() public override {
        super.setUp();
        oracle.setSafeDebt(1e40);
    }

    /// Build `n` vaults whose nominal ratios are packed into the band a partial
    /// offset will carry the target across.
    uint256 internal bandWidthBps = 2000;

    function _buildDenseCluster(uint256 n) internal {
        for (uint256 i; i < n; i++) {
            address u = address(uint160(0xC0FFEE0000 + i));
            uint256 debt = 5e18;
            // Nominal ratio from 1.501 upward, finely spaced across the band.
            uint256 ratioBps = 15_010 + (i * bandWidthBps) / n;
            uint256 col = _collateralWorth((debt * ratioBps) / 10_000);
            vm.deal(u, col);
            vm.startPrank(u);
            vault.depositPLS{ value: col }(address(0), address(0));
            vault.mint(debt, address(0), address(0));
            vm.stopPrank();
        }
    }

    function _runWithCluster(uint256 n) internal {
        _runWithCluster(n, address(0), address(0), false);
    }

    function _runWithCluster(uint256 n, address prevHint, address nextHint, bool shouldRevert)
        internal
    {
        address target = makeAddr("target");
        address depositor = makeAddr("spDepositor");

        // Target at exactly 150% nominal.
        uint256 tDebt = 400e18;
        uint256 tCol = _collateralWorth(600e18);
        vm.deal(target, tCol);
        vm.startPrank(target);
        vault.depositPLS{ value: tCol }(address(0), address(0));
        vault.mint(tDebt, address(0), address(0));
        vm.stopPrank();

        _buildDenseCluster(n);

        // Fund the pool with less than the target's debt, forcing a PARTIAL
        // offset — the only case that leaves the vault in the list.
        uint256 spAmount = 200e18;
        _fundInterest(depositor, spAmount);
        vm.startPrank(depositor);
        thlr.approve(address(vault), type(uint256).max);
        vault.provideToStabilityPool(spAmount);
        vm.stopPrank();

        // Crash the price so the target is liquidatable at ~109%.
        oracle.setPrice((PLS_PRICE * 109) / 150);
        _warp(1 hours);

        console2.log("list size before:", sorted.getSize());
        if (shouldRevert) vm.expectRevert(ThalerSortedVaults.HintRequired.selector);
        vm.prank(makeAddr("keeper"));
        vault.liquidateFromStabilityPool(target, prevHint, nextHint);
        if (!shouldRevert) console2.log("liquidation completed with cluster size", n);
    }

    function test_PartialOffsetCompletesWithASmallList() public {
        _runWithCluster(40);
    }

    /// The adversarial shape: more than MAX_SEARCH_STEPS vaults packed into the
    /// band the target must cross. The band is narrower than the distance the
    /// offset moves the vault, so EVERY member of the cluster is traversed.
    function test_AHintlessCallCannotLiquidateADenselyPackedList() public {
        bandWidthBps = 800; // 1.501 -> 1.581, entirely below the target's new ratio
        // Without a hint this reverts: the walk from the node's neighbours has
        // to cross all 400 cluster members, and MAX_SEARCH_STEPS is 256.
        _runWithCluster(400, address(0), address(0), true);
    }

    /// The same adversarial list, rescued by the hint the caller can now pass.
    function test_AHintRescuesTheDenselyPackedCase() public {
        bandWidthBps = 800;
        // The target lands above the whole cluster, so the cluster's top member
        // is the correct `prev`. An integrator gets this from
        // `findInsertPosition` on the predicted post-offset ratio.
        _runWithCluster(400, address(uint160(0xC0FFEE0000 + 399)), address(0), false);
    }
}
