// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// Faithful enough WPLS: wraps and unwraps native PLS 1:1.
contract MockWPLS is ERC20 {
    constructor() ERC20("Wrapped Pulse", "WPLS") { }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        _burn(msg.sender, wad);
        (bool ok,) = payable(msg.sender).call{ value: wad }("");
        require(ok, "WPLS: send failed");
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// Oracle stand-in. Every value the vault reads is settable, so tests can put
/// the vault in states the real oracle only reaches after hours of market.
contract MockOracle {
    uint256 public price = 5e12; // PLS at $0.000005, as on PulseChain today
    uint256 public spotPrice;
    bool public spotActive;
    uint256 public safeDebt = 4_441_740e18; // the real depth-derived cap today
    uint256 public medianAgeValue;
    bool public reverting;
    uint256 public calls;

    function setPrice(uint256 p) external {
        price = p;
    }

    function setSpot(uint256 p, bool active) external {
        spotPrice = p;
        spotActive = active;
    }

    function setSafeDebt(uint256 d) external {
        safeDebt = d;
    }

    function setMedianAge(uint256 a) external {
        medianAgeValue = a;
    }

    function setReverting(bool r) external {
        reverting = r;
    }

    function getPriceWithTimestamp() external returns (uint256, uint256) {
        calls++;
        require(!reverting, "oracle down");
        return (price, block.timestamp);
    }

    function peekPriceView() external view returns (uint256, uint256) {
        return (price, block.timestamp);
    }

    function priceWithStatus() external view returns (uint256, uint256, bool, bool, uint256, bool) {
        return (price, block.timestamp, false, false, medianAgeValue, false);
    }

    function medianAge() external view returns (uint256) {
        return medianAgeValue;
    }

    function getLiquidationPrice() external view returns (uint256, bool) {
        if (spotActive && spotPrice > 0) return (spotPrice, true);
        return (price, false);
    }

    /// Mirrors ThalerOracle.pendingTarget(): the unconfirmed target a
    /// confirmation is holding out for, or zero. Settable so tests can drive
    /// the vault's conservative borrow price directly.
    uint256 public pendingTargetPrice;

    function setPendingTarget(uint256 t) external {
        pendingTargetPrice = t;
    }

    function pendingTarget() external view returns (uint256) {
        return pendingTargetPrice;
    }

    function maxSafeDebt() external view returns (uint256) {
        return safeDebt;
    }

    // ── Poke surface, for ThalerLens.pokeStatus() ─────────────────────

    bool public pokeable = true;
    uint256 public untilPoke;
    uint256 public catchupAvailable;
    uint256 public catchupCapped;

    function setPokeState(bool p, uint256 until_, uint256 available, uint256 capped) external {
        pokeable = p;
        untilPoke = until_;
        catchupAvailable = available;
        catchupCapped = capped;
    }

    function lastPrice() external view returns (uint256) {
        return price;
    }

    function canPoke() external view returns (bool) {
        return pokeable;
    }

    function timeUntilNextPoke() external view returns (uint256) {
        return untilPoke;
    }

    function pendingCatchup() external view returns (uint256, uint256) {
        return (catchupAvailable, catchupCapped);
    }

    function spotWarningElapsed() external view returns (uint256) {
        return 0;
    }
}

/// A borrower that refuses incoming PLS, for testing that a close or a claim
/// cannot be blocked by an uncooperative recipient.
contract RejectingBorrower {
    receive() external payable {
        revert("no thanks");
    }
}
