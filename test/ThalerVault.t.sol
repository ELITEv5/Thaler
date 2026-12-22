// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Test, console2 } from "forge-std/Test.sol";
import { Thaler } from "../src/Thaler.sol";
import { ThalerVault } from "../src/ThalerVault.sol";
import { ThalerSortedVaults } from "../src/ThalerSortedVaults.sol";
import { ThalerLens } from "../src/ThalerLens.sol";
import { MockWPLS, MockOracle } from "./mocks/VaultMocks.sol";

contract ThalerVaultTestBase is Test {
    uint256 internal constant START = 1_700_000_000;
    uint256 internal constant PLS_PRICE = 5e12; // $0.000005 per PLS

    Thaler internal thlr;
    MockWPLS internal wpls;
    MockOracle internal oracle;
    ThalerVault internal vault;
    ThalerSortedVaults internal sorted;
    ThalerLens internal lens;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");

    uint256 internal nowTs; // explicit clock: block.timestamp is not a snapshot under viaIR

    /// The immutable outer bound on system debt. Overridden by the scale suite,
    /// which needs headroom above a billion.
    function _debtCeiling() internal view virtual returns (uint256) {
        return 100_000_000e18;
    }

    /// @dev Defaults to the initial ceiling, which pins it: a vault built this
    ///      way can never raise. Override to give a test real headroom.
    function _maxDebtCeiling() internal view virtual returns (uint256) {
        return _debtCeiling();
    }

    function setUp() public virtual {
        nowTs = START;
        vm.warp(nowTs);

        thlr = new Thaler();
        wpls = new MockWPLS();
        oracle = new MockOracle();
        vault = new ThalerVault(address(wpls), address(thlr), address(oracle), _debtCeiling(), _maxDebtCeiling());
        sorted = new ThalerSortedVaults(address(vault));
        vault.setSortedVaults(address(sorted));
        lens = new ThalerLens(address(vault));

        thlr.linkVault(address(vault));

        for (uint256 i; i < 4; i++) {
            address u = [alice, bob, carol, dave][i];
            // 1e15 PLS each: about $5bn at the modelled price, so tests can model
            // positions from ten dollars to billions without running out of PLS.
            vm.deal(u, 1e33);
            vm.prank(u);
            thlr.approve(address(vault), type(uint256).max);
        }
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    function _warp(uint256 by) internal {
        nowTs += by;
        vm.warp(nowTs);
    }

    /// Collateral (in wei of PLS) whose value at the current price is `usd`.
    function _collateralWorth(uint256 usd) internal view returns (uint256) {
        return (usd * 1e18) / oracle.price();
    }

    function _open(address who, uint256 collateralUsd, uint256 debtUsd) internal {
        uint256 col = _collateralWorth(collateralUsd);
        vm.prank(who);
        vault.depositPLS{ value: col }(address(0), address(0));
        if (debtUsd > 0) {
            vm.prank(who);
            vault.mint(debtUsd, address(0), address(0));
        }
    }

    /// A borrower cannot close a vault with only the THLR they borrowed: they
    /// also owe interest, which by definition was never minted to them. This
    /// mints some from a separate position so a test can model a borrower who
    /// bought the shortfall on the market.
    function _fundInterest(address who, uint256 amount) internal {
        address whale = makeAddr("interestWhale");
        uint256 col = _collateralWorth(amount * 10 + 100e18);
        vm.deal(whale, col);
        vm.startPrank(whale);
        vault.depositPLS{ value: col }(address(0), address(0));
        vault.mint(amount + 5e18, address(0), address(0));
        thlr.transfer(who, amount);
        vm.stopPrank();
    }

    function _pastCooldown() internal {
        _warp(vault.WITHDRAW_COOLDOWN() + 1);
    }
}

contract ThalerVaultBasicsTest is ThalerVaultTestBase {
    function test_DepositRecordsCollateral() public {
        uint256 col = _collateralWorth(1000e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));

        (uint256 c,,,) = vault.vaults(alice);
        assertEq(c, col);
        assertEq(vault.totalCollateral(), col);
        assertEq(wpls.balanceOf(address(vault)), col);
    }

    /// A vault with no debt is not a borrower and does not belong in the
    /// redemption ordering.
    function test_CollateralWithoutDebtIsNotInTheList() public {
        _open(alice, 1000e18, 0);
        assertFalse(sorted.contains(alice));
        assertEq(sorted.getSize(), 0);
    }

    function test_MintCreatesDebtAndEntersTheList() public {
        _open(alice, 1000e18, 500e18);
        assertEq(vault.debtOf(alice), 500e18);
        assertEq(thlr.balanceOf(alice), 500e18);
        assertTrue(sorted.contains(alice));
        assertEq(sorted.getSize(), 1);
    }

    function test_CannotMintBeyondCollateralRatio() public {
        _open(alice, 1000e18, 0);
        // 1000 of collateral at 150% supports 666.66
        vm.prank(alice);
        vm.expectRevert(ThalerVault.InsufficientCollateral.selector);
        vault.mint(700e18, address(0), address(0));
    }

    function test_MintUpToExactlyTheRatioSucceeds() public {
        _open(alice, 1500e18, 0);
        vm.prank(alice);
        vault.mint(1000e18, address(0), address(0));
        assertEq(vault.collateralRatio(alice), 150);
    }

    function test_RepayReducesDebt() public {
        _open(alice, 1000e18, 500e18);
        vm.prank(alice);
        vault.repay(200e18, address(0), address(0));
        assertEq(vault.debtOf(alice), 300e18);
        assertEq(thlr.balanceOf(alice), 300e18);
    }

    function test_RepayAllClearsTheVaultAndLeavesTheList() public {
        _open(alice, 1000e18, 500e18);
        vm.prank(alice);
        vault.repay(500e18, address(0), address(0));
        assertEq(vault.debtOf(alice), 0);
        assertFalse(sorted.contains(alice));
        assertEq(vault.totalDebtShares(), 0);
    }

    function test_WithdrawAfterCooldown() public {
        uint256 col = _collateralWorth(1000e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        _pastCooldown();

        uint256 before = alice.balance;
        vm.prank(alice);
        vault.withdrawPLS(col, address(0), address(0));
        assertEq(alice.balance, before + col);
        assertEq(vault.totalCollateral(), 0);
    }

    function test_WithdrawBeforeCooldownReverts() public {
        uint256 col = _collateralWorth(1000e18);
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vm.expectRevert(ThalerVault.WithdrawCooldown.selector);
        vault.withdrawPLS(col, address(0), address(0));
    }

    function test_WithdrawBelowRatioReverts() public {
        _open(alice, 1500e18, 1000e18);
        _pastCooldown();
        uint256 bite = _collateralWorth(1e18);
        vm.prank(alice);
        vm.expectRevert(ThalerVault.InsufficientCollateral.selector);
        vault.withdrawPLS(bite, address(0), address(0));
    }

    function test_CloseVaultRepaysAndReturnsEverything() public {
        uint256 col = _collateralWorth(1000e18);
        _open(alice, 1000e18, 500e18);
        _pastCooldown();
        _fundInterest(alice, 1e18);
        uint256 before = alice.balance;

        vm.prank(alice);
        vault.closeVault();

        assertEq(alice.balance, before + col);
        assertEq(vault.debtOf(alice), 0);
        (uint256 c, uint256 sh,,) = vault.vaults(alice);
        assertEq(c, 0);
        assertEq(sh, 0);
        assertFalse(sorted.contains(alice));
    }

    /// The shortfall above is not a bug and deserves to be pinned: debt grows
    /// with interest that was never minted to the borrower, so closing out
    /// always needs slightly more THLR than was borrowed. A borrower holding
    /// exactly their principal cannot close, and the amount they are short is
    /// exactly the accrued interest.
    function test_ClosingNeedsInterestTheBorrowerNeverBorrowed() public {
        _open(alice, 1000e18, 500e18);
        _warp(365 days);

        uint256 owed = vault.debtOf(alice);
        assertApproxEqRel(owed, 500e18 + 5e18, 0.01e18, "a year at 1% on 500");
        assertEq(thlr.balanceOf(alice), 500e18);

        vm.prank(alice);
        vm.expectRevert();
        vault.closeVault();

        _fundInterest(alice, 5e18);
        vm.prank(alice);
        vault.closeVault();
        assertEq(vault.debtOf(alice), 0);
    }

    // ── minimum debt ─────────────────────────────────────────────────────────

    function test_DebtBelowMinimumRejected() public {
        _open(alice, 1000e18, 0);
        uint256 tooLittle = vault.MIN_DEBT() - 1;
        vm.prank(alice);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.mint(tooLittle, address(0), address(0));
    }

    function test_PartialRepayLeavingDustRejected() public {
        _open(alice, 1000e18, 100e18);
        vm.prank(alice);
        vm.expectRevert(ThalerVault.DebtBelowMinimum.selector);
        vault.repay(100e18 - 1e18, address(0), address(0)); // would leave 1 THLR
    }

    // ── the ten-dollar floor ─────────────────────────────────────────────────

    /// The smallest position the protocol is built to serve: about $7.50 of PLS
    /// backing the 5 THLR minimum.
    function test_SmallestViablePositionWorksEndToEnd() public {
        uint256 col = _collateralWorth(8e18); // $8 of PLS
        vm.prank(alice);
        vault.depositPLS{ value: col }(address(0), address(0));
        vm.prank(alice);
        vault.mint(5e18, address(0), address(0));

        assertEq(vault.debtOf(alice), 5e18);
        assertGe(vault.collateralRatio(alice), 150);

        _pastCooldown();
        _fundInterest(alice, 1e18);
        vm.prank(alice);
        vault.closeVault();
        assertEq(vault.debtOf(alice), 0);
    }

    // ── guards ───────────────────────────────────────────────────────────────

    function test_ReceiveRejectsStrangers() public {
        vm.deal(alice, 1e18);
        vm.prank(alice);
        (bool ok,) = address(vault).call{ value: 1e18 }("");
        assertFalse(ok, "the vault must not accept PLS from anyone but WPLS");
    }

    function test_SortedVaultsCanOnlyBeSetOnce() public {
        ThalerSortedVaults other = new ThalerSortedVaults(address(vault));
        vm.expectRevert(ThalerVault.AlreadyInitialised.selector);
        vault.setSortedVaults(address(other));
    }

    function test_SortedVaultsMustPointBack() public {
        ThalerVault other = new ThalerVault(address(wpls), address(thlr), address(oracle), 1e24, 1e24);
        ThalerSortedVaults foreign = new ThalerSortedVaults(address(other));
        vm.expectRevert(ThalerVault.ZeroAddress.selector);
        other.setSortedVaults(address(sorted)); // sorted points at `vault`, not `other`
        // and the matching one is accepted
        other.setSortedVaults(address(foreign));
    }
}

contract ThalerVaultInterestTest is ThalerVaultTestBase {
    function test_IndexIsAPureFunctionOfTime() public {
        assertEq(vault.debtIndex(), 1e18);
        _warp(365 days);
        assertApproxEqRel(vault.debtIndex(), 1.01e18, 1e12, "1% after a year");
        _warp(365 days);
        assertApproxEqRel(vault.debtIndex(), 1.02e18, 1e12, "simple, not compound");
    }

    /// @dev THE property the global index exists for. Accruing per vault on
    ///      touch, compounding once per call, makes two identical positions owe
    ///      different amounts according to how often each was poked — and the
    ///      risk ordering a redemption depends on then decays silently. Here,
    ///      accrual frequency is not an input to anything.
    function test_AccrualFrequencyChangesNothing() public {
        _open(alice, 1000e18, 500e18);
        _open(bob, 1000e18, 500e18);

        // Alice's position is realised every day for a year; Bob's is never
        // touched at all.
        for (uint256 i; i < 365; i++) {
            _warp(1 days);
            vault.realizeInterest();
        }

        assertEq(vault.debtOf(alice), vault.debtOf(bob), "debt diverged with touch frequency");
        assertEq(
            vault.nominalCollateralRatio(alice),
            vault.nominalCollateralRatio(bob),
            "risk ordering diverged with touch frequency"
        );
    }

    /// Ordering still responds to the things it should: a real change in the
    /// position, not the timing of a call.
    function test_OrderingRespondsToRealChangesOnly() public {
        _open(alice, 1000e18, 500e18);
        _open(bob, 1000e18, 500e18);
        assertEq(vault.nominalCollateralRatio(alice), vault.nominalCollateralRatio(bob));

        uint256 more = _collateralWorth(500e18);
        vm.prank(alice);
        vault.depositPLS{ value: more }(address(0), address(0));

        assertGt(vault.nominalCollateralRatio(alice), vault.nominalCollateralRatio(bob));
        assertEq(sorted.getFirst(), alice, "the safer vault must lead");
        assertEq(sorted.getLast(), bob, "the riskier vault must be the redemption target");
    }

    function test_InterestGoesToSurplusWhenThePoolIsEmpty() public {
        _open(alice, 1000e18, 500e18);
        _warp(365 days);
        vault.realizeInterest();
        assertApproxEqRel(vault.surplusBuffer(), 3.75e18, 0.01e18, "1% of 500, less the 25% reserve cut");
        assertApproxEqRel(vault.lossReserve(), 1.25e18, 0.01e18, "and the cut itself");
    }

    function test_InterestPaysStabilityDepositorsWhenThePoolIsNotEmpty() public {
        _open(alice, 1000e18, 500e18);
        vm.prank(alice);
        vault.provideToStabilityPool(100e18);

        _warp(365 days);
        vault.realizeInterest();

        assertApproxEqRel(
            vault.getCompoundedStabilityDeposit(alice), 103.75e18, 0.01e18, "a year of fees on 500 of debt, net of the reserve cut"
        );
        assertEq(vault.surplusBuffer(), 0);
    }

    /// Interest realised with no debt outstanding must not invent yield.
    function test_NoDebtMeansNoInterest() public {
        _warp(365 days);
        vault.realizeInterest();
        assertEq(vault.surplusBuffer(), 0);
        assertEq(vault.totalDebt(), 0);
    }

    function test_TotalDebtTracksTheSumOfPositions() public {
        _open(alice, 1000e18, 500e18);
        _open(bob, 2000e18, 1000e18);
        _warp(100 days);
        assertEq(vault.totalDebt(), vault.debtOf(alice) + vault.debtOf(bob));
    }
}

contract ThalerVaultGuardsTest is ThalerVaultTestBase {
    /// @dev A one-click path with its own gate list is how the convenience
    ///      path ends up the unguarded one. Both go through `_increaseDebt`,
    ///      so this is deliberately the same check twice.
    function test_StaleOracleBlocksBothBorrowPaths() public {
        _open(alice, 1000e18, 0);
        oracle.setMedianAge(vault.MAX_MEDIAN_AGE() + 1);

        vm.prank(alice);
        vm.expectRevert(ThalerVault.SystemNotSafe.selector);
        vault.mint(100e18, address(0), address(0));

        uint256 col = _collateralWorth(1000e18);
        vm.prank(alice);
        vm.expectRevert(ThalerVault.SystemNotSafe.selector);
        vault.depositAndMintPLS{ value: col }(address(0), address(0));
    }

    function test_OneClickPathHonoursTheSystemHealthGate() public {
        _open(alice, 1000e18, 600e18);
        // Collapse the price so system health falls under the floor.
        oracle.setPrice(PLS_PRICE / 2);
        assertLt(vault.systemHealth(), vault.MIN_SYSTEM_HEALTH());

        // A deposit too small to lift the system back over the floor cannot
        // then borrow against itself.
        uint256 small = _collateralWorth(10e18);
        vm.prank(bob);
        vm.expectRevert(ThalerVault.SystemNotSafe.selector);
        vault.depositAndMintPLS{ value: small }(address(0), address(0));
    }

    /// @dev The gate is evaluated on the state BEFORE the new debt, which means
    ///      a deposit large enough to lift system health over the floor lets
    ///      the same call then borrow. That is deliberate and not a hole: the
    ///      collateral is genuinely present, and borrowing against it at the
    ///      minimum ratio pulls system health toward 150% from below, never
    ///      further down. `mint` behaves identically once the deposit is a
    ///      separate transaction — the two paths agree, which is the whole
    ///      point of routing them through one place.
    function test_ARescuingDepositMayBorrowInTheSameCall() public {
        _open(alice, 1000e18, 600e18);
        oracle.setPrice(PLS_PRICE / 2);
        assertLt(vault.systemHealth(), vault.MIN_SYSTEM_HEALTH());

        uint256 big = _collateralWorth(5000e18);
        vm.prank(bob);
        vault.depositAndMintPLS{ value: big }(address(0), address(0));

        assertGt(vault.debtOf(bob), 0);
        assertGe(vault.systemHealth(), vault.MIN_SYSTEM_HEALTH(), "the system must end healthier, not worse");
    }

    function test_OneClickPathBorrowsAtTheAutoRatio() public {
        uint256 col = _collateralWorth(1550e18);
        vm.prank(alice);
        vault.depositAndMintPLS{ value: col }(address(0), address(0));
        assertApproxEqRel(vault.debtOf(alice), 1000e18, 1e15);
        assertApproxEqRel(vault.collateralRatio(alice), 155, 1e16);
    }

    function test_VaultCapLimitsASinglePosition() public {
        oracle.setSafeDebt(1000e18); // cap per vault = 100
        _open(alice, 10_000e18, 0);
        vm.prank(alice);
        vm.expectRevert(ThalerVault.VaultCapReached.selector);
        vault.mint(101e18, address(0), address(0));

        vm.prank(alice);
        vault.mint(100e18, address(0), address(0));
    }

    function test_DebtCeilingIsTheLesserOfFixedAndDepthDerived() public {
        oracle.setSafeDebt(50_000e18);
        assertEq(vault.effectiveDebtCeiling(), 50_000e18);
        oracle.setSafeDebt(1e30);
        assertEq(vault.effectiveDebtCeiling(), 100_000_000e18, "the fixed outer bound must still bind");
    }

    /// Actions that REDUCE risk keep working when the oracle cannot price.
    function test_OracleOutageStillAllowsCollateralAndRepayment() public {
        _open(alice, 1000e18, 500e18);
        uint256 topUp = _collateralWorth(1e18);
        oracle.setReverting(true);
        oracle.setPrice(0);

        vm.prank(alice);
        vault.depositPLS{ value: topUp }(address(0), address(0));

        vm.prank(alice);
        vault.repay(100e18, address(0), address(0));
        assertEq(vault.debtOf(alice), 400e18);
    }

    /// ...and actions that INCREASE it fail closed.
    function test_OracleOutageBlocksBorrowingAndWithdrawal() public {
        _open(alice, 1000e18, 500e18);
        _pastCooldown();
        oracle.setReverting(true);
        oracle.setPrice(0);

        vm.prank(alice);
        vm.expectRevert(ThalerVault.SystemNotSafe.selector);
        vault.mint(1e18, address(0), address(0));

        vm.prank(alice);
        vm.expectRevert(ThalerVault.InsufficientCollateral.selector);
        vault.withdrawPLS(1e18, address(0), address(0));
    }
}

contract ThalerVaultStabilityPoolTest is ThalerVaultTestBase {
    function setUp() public override {
        super.setUp();
        _open(alice, 3000e18, 1000e18);
        _open(bob, 3000e18, 1000e18);
    }

    function test_DepositAndWithdrawAfterCooldown() public {
        vm.prank(alice);
        vault.provideToStabilityPool(500e18);
        assertEq(vault.totalStabilityDeposits(), 500e18);

        _warp(vault.SP_WITHDRAW_COOLDOWN() + 1);
        // Withdraw the COMPOUNDED balance, not the principal: by now the
        // deposit has earned fees, and asking for the principal alone would
        // correctly leave the yield behind.
        vm.prank(alice);
        vault.withdrawFromStabilityPool(type(uint256).max);
        assertEq(vault.totalStabilityDeposits(), 0);
        assertGt(thlr.balanceOf(alice), 500e18 - 1, "the yield must come out with it");
    }

    /// @dev Without a cooldown a depositor joins, triggers a liquidation and
    ///      leaves inside one transaction — capturing the reward with no
    ///      exposure to the risk that pays for it.
    function test_CannotJoinAndLeaveImmediately() public {
        vm.prank(alice);
        vault.provideToStabilityPool(500e18);
        vm.prank(alice);
        vm.expectRevert(ThalerVault.StabilityCooldown.selector);
        vault.withdrawFromStabilityPool(500e18);
    }

    function test_WithdrawWithoutDepositReverts() public {
        vm.prank(carol);
        vm.expectRevert(ThalerVault.NoDeposit.selector);
        vault.withdrawFromStabilityPool(1e18);
    }

    function test_FeesCompoundIntoTheDeposit() public {
        vm.prank(alice);
        vault.provideToStabilityPool(1000e18);
        uint256 before = vault.getCompoundedStabilityDeposit(alice);

        _warp(365 days);
        vault.realizeInterest();

        assertGt(vault.getCompoundedStabilityDeposit(alice), before, "the pool must earn the stability fee");
    }

    function test_TwoDepositorsShareProRata() public {
        vm.prank(alice);
        vault.provideToStabilityPool(750e18);
        vm.prank(bob);
        vault.provideToStabilityPool(250e18);

        _warp(365 days);
        vault.realizeInterest();

        uint256 aGain = vault.getCompoundedStabilityDeposit(alice) - 750e18;
        uint256 bGain = vault.getCompoundedStabilityDeposit(bob) - 250e18;
        assertApproxEqRel(aGain, bGain * 3, 1e15, "gains must be exactly pro-rata");
    }
}
