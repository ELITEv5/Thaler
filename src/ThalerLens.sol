// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

interface IVaultReads {
    function vaults(address) external view returns (uint256, uint256, uint64, uint64);
    function debtOf(address) external view returns (uint256);
    function totalDebt() external view returns (uint256);
    function totalCollateral() external view returns (uint256);
    function totalCollateralSurplus() external view returns (uint256);
    function protocolCollateral() external view returns (uint256);
    function stabilityPoolCollateral() external view returns (uint256);
    function totalStabilityDeposits() external view returns (uint256);
    function surplusBuffer() external view returns (uint256);
    function lossReserve() external view returns (uint256);
    function badDebtAccumulated() external view returns (uint256);
    function collateralRatio(address) external view returns (uint256);
    function nominalCollateralRatio(address) external view returns (uint256);
    function isUXSafe() external view returns (bool);
    function vaultCap() external view returns (uint256);
    function effectiveDebtCeiling() external view returns (uint256);
    function sortedVaults() external view returns (address);
    function oracle() external view returns (address);
    function wpls() external view returns (address);
    function P() external view returns (uint256);
    function currentScale() external view returns (uint128);
    function currentEpoch() external view returns (uint128);
    function COLLATERAL_RATIO() external view returns (uint256);
    function LIQUIDATION_RATIO() external view returns (uint256);
    function MIN_DEBT() external view returns (uint256);
    function NICR_PRECISION() external view returns (uint256);
    function debtIndex() external view returns (uint256);
}

interface ISortedReads {
    function findInsertPosition(uint256 nicr, address prevHint, address nextHint)
        external
        view
        returns (address, address);
    function getLast() external view returns (address);
    function getFirst() external view returns (address);
    function getPrev(address) external view returns (address);
    function getSize() external view returns (uint256);
    function contains(address) external view returns (bool);
}

interface IOracleReads {
    function peekPriceView() external view returns (uint256, uint256);
    function getLiquidationPrice() external view returns (uint256, bool);
    function lastPrice() external view returns (uint256);
    function medianAge() external view returns (uint256);
    function pendingTarget() external view returns (uint256);
    function canPoke() external view returns (bool);
    function timeUntilNextPoke() external view returns (uint256);
    function pendingCatchup() external view returns (uint256, uint256);
    function spotWarningElapsed() external view returns (uint256);
}

interface IERC20Balance {
    function balanceOf(address) external view returns (uint256);
}

/**
 * ╔══════════════════════════════════════════════════════════════════════════╗
 * ║  THALER LENS — read-only helpers for front-ends and keepers              ║
 * ╚══════════════════════════════════════════════════════════════════════════╝
 *
 * Holds no state, has no privileges, and can be redeployed or replaced freely:
 * everything here is derived from public vault state, so a bug in this contract
 * can mislead a caller but can never move a token.
 *
 * It exists because the vault was within a few hundred bytes of the contract
 * size limit. Convenience reads are the right thing to move out — they are the
 * only code in the system whose correctness is not load-bearing, and keeping
 * them here leaves the vault room to be fixed later without a redeploy of the
 * whole protocol.
 */
contract ThalerLens {
    uint256 public constant PRECISION = 1e18;

    IVaultReads public immutable vault;

    constructor(address _vault) {
        vault = IVaultReads(_vault);
    }

    function _ratioAt(uint256 col, uint256 debt, uint256 price) internal pure returns (uint256) {
        if (debt == 0) return type(uint256).max;
        return Math.mulDiv(col * 100, price, debt * PRECISION);
    }

    function _priceView() internal view returns (uint256) {
        (uint256 p,) = IOracleReads(vault.oracle()).peekPriceView();
        return p;
    }

    function _liquidationPriceView() internal view returns (uint256, bool) {
        (uint256 p, bool spot) = IOracleReads(vault.oracle()).getLiquidationPrice();
        if (spot && p > 0) return (p, true);
        return (_priceView(), false);
    }

    function vaultInfo(address user)
        external
        view
        returns (
            uint256 collateral,
            uint256 debt,
            uint256 ratio,
            uint256 nicr,
            uint64 lastDepositTime,
            uint64 undercollateralizedSince,
            bool inList
        )
    {
        (uint256 col,, uint64 lastDep, uint64 ucSince) = vault.vaults(user);
        return (
            col,
            vault.debtOf(user),
            vault.collateralRatio(user),
            vault.nominalCollateralRatio(user),
            lastDep,
            ucSince,
            ISortedReads(vault.sortedVaults()).contains(user)
        );
    }

    /// @notice Additional THLR this vault could borrow right now, after every
    ///         limit the vault would apply.
    function maxMint(address user) external view returns (uint256) {
        if (!vault.isUXSafe()) return 0;
        uint256 price = _priceView();
        if (price == 0) return 0;

        (uint256 col,,,) = vault.vaults(user);
        uint256 maxDebt = Math.mulDiv(col * 100, price, PRECISION) / vault.COLLATERAL_RATIO();
        uint256 debt = vault.debtOf(user);
        if (maxDebt <= debt) return 0;
        uint256 room = maxDebt - debt;

        uint256 cap = vault.vaultCap();
        if (debt + room > cap) room = cap > debt ? cap - debt : 0;

        uint256 ceiling = vault.effectiveDebtCeiling();
        uint256 td = vault.totalDebt();
        if (td + room > ceiling) room = ceiling > td ? ceiling - td : 0;

        return room;
    }

    /// @notice THLR needed to bring this vault back to the minimum ratio.
    function repayToHealth(address user) external view returns (uint256) {
        uint256 debt = vault.debtOf(user);
        if (debt == 0) return 0;
        (uint256 col,,,) = vault.vaults(user);
        uint256 maxDebt = Math.mulDiv(col * 100, _priceView(), PRECISION) / vault.COLLATERAL_RATIO();
        return debt > maxDebt ? debt - maxDebt : 0;
    }

    function isLiquidatable(address user)
        external
        view
        returns (bool canLiquidate, uint256 ratio, bool atSpotPrice)
    {
        uint256 debt = vault.debtOf(user);
        if (debt == 0) return (false, type(uint256).max, false);
        (uint256 col,,,) = vault.vaults(user);
        (uint256 price, bool isSpot) = _liquidationPriceView();
        ratio = _ratioAt(col, debt, price);
        return (ratio < vault.LIQUIDATION_RATIO(), ratio, isSpot);
    }

    /// @notice The riskiest vault — the next redemption target and the first
    ///         place a keeper should look.
    function riskiestVault() external view returns (address) {
        return ISortedReads(vault.sortedVaults()).getLast();
    }

    function borrowerCount() external view returns (uint256) {
        return ISortedReads(vault.sortedVaults()).getSize();
    }

    /// @notice Walk the riskiest `count` vaults, safest-last. What a keeper
    ///         polls, and what a redeemer uses to compute hints.
    function riskiestVaults(uint256 count) external view returns (address[] memory out) {
        ISortedReads list = ISortedReads(vault.sortedVaults());
        uint256 n = list.getSize();
        if (count < n) n = count;
        out = new address[](n);
        address cur = list.getLast();
        for (uint256 i; i < n && cur != address(0); i++) {
            out[i] = cur;
            cur = list.getPrev(cur);
        }
    }

    /// @notice Work out, off-chain, what a redemption would do and the hints it
    ///         needs. Pass `prevHint` and `nextHint` straight into
    ///         `ThalerVault.redeem`.
    ///
    /// @dev The walk touches at most one vault partially, and that vault has to
    ///      be re-inserted into the risk ordering — a long way from where it
    ///      sits now, because redemption makes a vault markedly safer. The
    ///      list's fallback search is deliberately bounded, so beyond a few
    ///      hundred borrowers a redemption without a hint will fail rather than
    ///      burn unbounded gas. This is how a caller gets one.
    ///
    ///      It mirrors `redeem`'s loop and could in principle drift from it.
    ///      That is the accepted cost of keeping the vault inside the contract
    ///      size limit; being wrong here costs a caller a reverted transaction,
    ///      never a token, because the vault recomputes everything itself.
    ///
    /// @return redeemable   how much THLR the walk would actually consume
    /// @return partialVault the one vault left partially redeemed, if any
    /// @return prevHint     re-insert hints for that vault, when they could be
    /// @return nextHint     found within the list's own search bound
    /// @return partialNICR  where that vault will sort afterwards
    ///
    /// @dev Returns `partialNICR` whether or not the hints were found, and
    ///      never reverts on their account. The list's position search is
    ///      bounded, so asking it from a poor starting point can fail — and a
    ///      planner that reverts is useless precisely in the case it exists
    ///      for. A caller that gets no hints back can page through the list
    ///      off-chain with `findInsertPosition` and this NICR.
    function redemptionPlan(uint256 thlrAmount, uint256 maxIterations)
        external
        view
        returns (
            uint256 redeemable,
            address partialVault,
            address prevHint,
            address nextHint,
            uint256 partialNICR
        )
    {
        ISortedReads list = ISortedReads(vault.sortedVaults());
        uint256 price = _priceView();
        if (price == 0) return (0, address(0), address(0), address(0), 0);

        uint256 minDebt = vault.MIN_DEBT();
        uint256 liqRatio = vault.LIQUIDATION_RATIO();
        uint256 remaining = thlrAmount;
        address cur = list.getLast();

        for (uint256 i; i < maxIterations && remaining > 0 && cur != address(0); i++) {
            address nextTarget = list.getPrev(cur);
            (uint256 col, uint256 shares,,) = vault.vaults(cur);
            uint256 debt = vault.debtOf(cur);

            if (debt == 0 || _ratioAt(col, debt, price) < liqRatio) {
                cur = nextTarget;
                continue;
            }

            uint256 cancel = remaining < debt ? remaining : debt;
            bool stop;
            if (cancel < debt && debt - cancel < minDebt) {
                if (debt <= minDebt) {
                    cur = nextTarget;
                    continue;
                }
                cancel = debt - minDebt;
                stop = true;
            }

            uint256 collDrawn = Math.mulDiv(cancel, PRECISION, price);
            if (collDrawn > col) collDrawn = col;

            uint256 idx = vault.debtIndex();
            uint256 used =
                cancel == debt ? shares : Math.mulDiv(cancel, PRECISION, idx, Math.Rounding.Ceil);
            if (used > shares) used = shares;

            redeemable += cancel;
            remaining -= cancel;

            if (shares - used > 0) {
                partialVault = cur;
                partialNICR = Math.mulDiv(col - collDrawn, vault.NICR_PRECISION(), shares - used);
                try list.findInsertPosition(partialNICR, list.getFirst(), address(0)) returns (
                    address p, address n
                ) {
                    prevHint = p;
                    nextHint = n;
                } catch {
                    // Out of the list's search bound from this starting point.
                    // The NICR above is still correct and still usable.
                }
            }

            if (stop) break;
            cur = nextTarget;
        }
    }

    function systemEquity() external view returns (int256) {
        return int256(vault.surplusBuffer() + vault.lossReserve()) - int256(vault.badDebtAccumulated());
    }

    function getStabilityPoolStats()
        external
        view
        returns (uint256 deposits, uint256 collateralHeld, uint256 p, uint128 scale, uint128 epoch)
    {
        return (
            vault.totalStabilityDeposits(),
            vault.stabilityPoolCollateral(),
            vault.P(),
            vault.currentScale(),
            vault.currentEpoch()
        );
    }

    /// @notice Everything the vault's WPLS balance is spoken for by. The sum of
    ///         the first four must never exceed `held`; if it does, collateral
    ///         has been double-counted somewhere.
    function collateralBuckets()
        external
        view
        returns (uint256 borrowers, uint256 stabilityPool, uint256 surplus, uint256 protocolOwned, uint256 held)
    {
        return (
            vault.totalCollateral(),
            vault.stabilityPoolCollateral(),
            vault.totalCollateralSurplus(),
            vault.protocolCollateral(),
            IERC20Balance(vault.wpls()).balanceOf(address(vault))
        );
    }

    // ── Poking ────────────────────────────────────────────────────

    /// @notice Everything a poke button or a community keeper needs, in one
    ///         call. Thaler ships with no funded keeper: `poke()` is
    ///         permissionless and whoever needs a fresh price produces one, so
    ///         this view is part of how the protocol stays maintained rather
    ///         than a convenience. Read it, show it, and let people act on it.
    /// @return committed      the price the protocol is currently committed to
    /// @return target         the unconfirmed target, 0 if none is pending. The
    ///                        vault lends at min(committed, target), so a
    ///                        target BELOW `committed` is already in force.
    /// @return ageSeconds     seconds since a valid pool median was last read
    /// @return pokeable       whether `poke()` would succeed right now
    /// @return untilPokeable  seconds until it would, 0 if it already does
    /// @return behindPeriods  staircase periods a call right now would consume
    /// @return behindCapped   how many of those it is actually allowed to take.
    ///                        `behindPeriods > behindCapped` means the oracle
    ///                        is further behind than one call can recover, and
    ///                        more than one call is needed.
    /// @return mintable       whether the vault will issue new debt right now
    function pokeStatus()
        external
        view
        returns (
            uint256 committed,
            uint256 target,
            uint256 ageSeconds,
            bool pokeable,
            uint256 untilPokeable,
            uint256 behindPeriods,
            uint256 behindCapped,
            bool mintable
        )
    {
        IOracleReads o = IOracleReads(vault.oracle());
        committed = o.lastPrice();
        target = o.pendingTarget();
        ageSeconds = o.medianAge();
        pokeable = o.canPoke();
        untilPokeable = o.timeUntilNextPoke();
        (behindPeriods, behindCapped) = o.pendingCatchup();
        mintable = vault.isUXSafe();
    }
}
