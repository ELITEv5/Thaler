// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

contract MockERC20 {
    uint8 public immutable decimals;

    constructor(uint8 d) {
        decimals = d;
    }
}

/**
 * A faithful UniswapV2 pair for oracle tests: price accumulators advance
 * exactly as `_update` does, so the oracle's TWAP maths is exercised for real
 * rather than against a stubbed average.
 */
contract MockPair {
    address public token0;
    address public token1;

    uint112 private reserve0;
    uint112 private reserve1;
    uint32 private blockTimestampLast;

    uint256 public price0CumulativeLast;
    uint256 public price1CumulativeLast;

    constructor(address _token0, address _token1, uint112 r0, uint112 r1) {
        token0 = _token0;
        token1 = _token1;
        reserve0 = r0;
        reserve1 = r1;
        blockTimestampLast = uint32(block.timestamp);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, blockTimestampLast);
    }

    /// @dev Accrues the accumulators over the elapsed period at the OLD price,
    ///      then commits the new reserves — exactly UniswapV2Pair._update.
    function setReserves(uint112 r0, uint112 r1) public {
        _accrue();
        reserve0 = r0;
        reserve1 = r1;
        blockTimestampLast = uint32(block.timestamp);
    }

    /// @dev Accrue without changing price, like a pair that has just been synced.
    function sync() external {
        _accrue();
        blockTimestampLast = uint32(block.timestamp);
    }

    function _accrue() internal {
        uint32 nowTs = uint32(block.timestamp);
        unchecked {
            uint32 elapsed = nowTs - blockTimestampLast;
            if (elapsed > 0 && reserve0 != 0 && reserve1 != 0) {
                price0CumulativeLast += ((uint256(reserve1) << 112) / reserve0) * elapsed;
                price1CumulativeLast += ((uint256(reserve0) << 112) / reserve1) * elapsed;
            }
        }
    }

    /// @dev Move price by basis points without touching the stable-side depth
    ///      more than the constant-product relationship requires. Tests that
    ///      care about depth set reserves directly instead.
    function setPriceBps(uint256 bps) external {
        // price = reserve1/reserve0; scale reserve1.
        setReserves(reserve0, uint112((uint256(reserve1) * bps) / 10_000));
    }
}
