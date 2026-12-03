// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "v4-core/src/libraries/SafeCast.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FixedPoint96} from "v4-core/src/libraries/FixedPoint96.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {Position} from "./CharterTypes.sol";

/// @title CharterMath
/// @notice Liquidity and valuation arithmetic for the Charter vault.
/// @dev Deployed as a linked library so this code does not count against the vault's size.
library CharterMath {
    using StateLibrary for IPoolManager;
    using SafeCast for uint256;

    /// @notice What minting `shares` out of `supply` costs in a strategy's positions right now.
    /// @dev Mirrors the vault's deposit. Every position grows by the same fraction, rounded up,
    ///      and the pool rounds the tokens for added liquidity up. A deposit also collects the
    ///      positions' fees into idle before it prices the depositor's share of idle, so the
    ///      fees earned and not yet collected are returned too. This runs by delegatecall: the
    ///      positions read in the PoolManager are the calling vault's.
    /// @param manager The PoolManager that holds the positions
    /// @param poolId The strategy's pool
    /// @param salt The salt of the strategy's positions
    /// @param positions The strategy's stored positions
    /// @param shares Shares to mint
    /// @param supply Share supply before the mint
    /// @return principal0 token0 the added liquidity takes
    /// @return principal1 token1 the added liquidity takes
    /// @return fees0 token0 fees the positions have earned and not collected
    /// @return fees1 token1 fees the positions have earned and not collected
    function depositCost(
        IPoolManager manager,
        PoolId poolId,
        bytes32 salt,
        Position[] storage positions,
        uint256 shares,
        uint256 supply
    ) external view returns (uint256 principal0, uint256 principal1, uint256 fees0, uint256 fees1) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        uint256 n = positions.length;
        for (uint256 i; i < n; ++i) {
            Position memory p = positions[i];
            if (p.liquidity == 0) continue;
            (uint256 x0, uint256 x1) = _amounts(
                sqrtPriceX96,
                TickMath.getSqrtPriceAtTick(p.tickLower),
                TickMath.getSqrtPriceAtTick(p.tickUpper),
                FullMath.mulDivRoundingUp(p.liquidity, shares, supply).toUint128(),
                true
            );
            principal0 += x0;
            principal1 += x1;

            if (_repeatsEarlierRange(positions, i, p)) continue;
            (uint256 f0, uint256 f1) = _uncollectedFees(manager, poolId, salt, p.tickLower, p.tickUpper);
            fees0 += f0;
            fees1 += f1;
        }
    }

    /// @notice Fees a strategy's positions have earned and not yet collected.
    /// @dev Computed as the PoolManager computes them when a position is next touched. This
    ///      runs by delegatecall: the positions read in the PoolManager are the calling vault's.
    /// @param manager The PoolManager that holds the positions
    /// @param poolId The strategy's pool
    /// @param salt The salt of the strategy's positions
    /// @param positions The strategy's stored positions
    /// @return fees0 token0 fees waiting to be collected
    /// @return fees1 token1 fees waiting to be collected
    function uncollectedFees(IPoolManager manager, PoolId poolId, bytes32 salt, Position[] storage positions)
        external
        view
        returns (uint256 fees0, uint256 fees1)
    {
        uint256 n = positions.length;
        for (uint256 i; i < n; ++i) {
            Position memory p = positions[i];
            if (p.liquidity == 0 || _repeatsEarlierRange(positions, i, p)) continue;
            (uint256 f0, uint256 f1) = _uncollectedFees(manager, poolId, salt, p.tickLower, p.tickUpper);
            fees0 += f0;
            fees1 += f1;
        }
    }

    /// @notice Sum of position amounts as if the pool sat at `sqrtPriceX96`, rounded down.
    function positionAmounts(Position[] storage positions, uint160 sqrtPriceX96)
        external
        view
        returns (uint256 amount0, uint256 amount1)
    {
        uint256 n = positions.length;
        for (uint256 i; i < n; ++i) {
            Position memory p = positions[i];
            if (p.liquidity == 0) continue;
            (uint256 x0, uint256 x1) = _amounts(
                sqrtPriceX96,
                TickMath.getSqrtPriceAtTick(p.tickLower),
                TickMath.getSqrtPriceAtTick(p.tickUpper),
                p.liquidity,
                false
            );
            amount0 += x0;
            amount1 += x1;
        }
    }

    /// @notice Largest liquidity in [tickLower, tickUpper] whose rounded-up token cost fits both budgets.
    /// @dev The periphery estimate can overshoot a budget by a wei, so it is verified and
    ///      scaled down if needed. Returns 0 if nothing fits.
    function fitLiquidity(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint256 budget0, uint256 budget1)
        external
        pure
        returns (uint128 liquidity)
    {
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(tickUpper);
        // The estimate casts each side's liquidity to uint128 before it takes the smaller, and
        // with the price a hair inside a range edge one budget alone buys more than that. So
        // each budget is first capped at what the largest liquidity costs: a capped side still
        // buys at least as much as the other, and the smaller of the two is unchanged.
        (uint256 cap0, uint256 cap1) = _amounts(sqrtPriceX96, sqrtA, sqrtB, type(uint128).max, false);
        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, sqrtA, sqrtB, budget0 < cap0 ? budget0 : cap0, budget1 < cap1 ? budget1 : cap1
        );
        for (uint256 i; i < 4 && liquidity > 0; ++i) {
            (uint256 need0, uint256 need1) = _amounts(sqrtPriceX96, sqrtA, sqrtB, liquidity, true);
            if (need0 <= budget0 && need1 <= budget1) return liquidity;
            if (need0 > budget0) liquidity = uint128(FullMath.mulDiv(liquidity, budget0, need0));
            if (need1 > budget1) liquidity = uint128(FullMath.mulDiv(liquidity, budget1, need1));
        }
        if (liquidity > 0) {
            (uint256 need0, uint256 need1) = _amounts(sqrtPriceX96, sqrtA, sqrtB, liquidity, true);
            if (need0 > budget0 || need1 > budget1) liquidity = 0;
        }
    }

    /// @notice Value of token amounts in the quote token at a sqrt price (token1 per token0).
    function quoteValue(bool quoteIsToken0, uint256 amount0, uint256 amount1, uint160 sqrtPriceX96)
        external
        pure
        returns (uint256)
    {
        if (quoteIsToken0) {
            uint256 x = FullMath.mulDiv(amount1, FixedPoint96.Q96, sqrtPriceX96);
            return amount0 + FullMath.mulDiv(x, FixedPoint96.Q96, sqrtPriceX96);
        }
        uint256 y = FullMath.mulDiv(amount0, sqrtPriceX96, FixedPoint96.Q96);
        return amount1 + FullMath.mulDiv(y, sqrtPriceX96, FixedPoint96.Q96);
    }

    /// @dev True if an earlier position with liquidity covers the same range. The PoolManager
    ///      holds the two as one position, and its fees are collected when the first is touched.
    function _repeatsEarlierRange(Position[] storage positions, uint256 index, Position memory p)
        private
        view
        returns (bool)
    {
        for (uint256 j; j < index; ++j) {
            Position memory q = positions[j];
            if (q.liquidity != 0 && q.tickLower == p.tickLower && q.tickUpper == p.tickUpper) return true;
        }
        return false;
    }

    /// @dev Fees one of the calling vault's positions has earned since it was last touched,
    ///      computed as the PoolManager computes them when the position is next modified.
    function _uncollectedFees(IPoolManager manager, PoolId poolId, bytes32 salt, int24 tickLower, int24 tickUpper)
        private
        view
        returns (uint256 fees0, uint256 fees1)
    {
        (uint128 liquidity, uint256 last0, uint256 last1) =
            manager.getPositionInfo(poolId, address(this), tickLower, tickUpper, salt);
        (uint256 inside0, uint256 inside1) = manager.getFeeGrowthInside(poolId, tickLower, tickUpper);
        // Fee growth counters wrap by design, as in v4-core.
        unchecked {
            fees0 = FullMath.mulDiv(inside0 - last0, liquidity, FixedPoint128.Q128);
            fees1 = FullMath.mulDiv(inside1 - last1, liquidity, FixedPoint128.Q128);
        }
    }

    /// @dev Token amounts for `liquidity` in [sqrtA, sqrtB] with the pool at `sqrtPriceX96`.
    function _amounts(uint160 sqrtPriceX96, uint160 sqrtA, uint160 sqrtB, uint128 liquidity, bool roundUp)
        private
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        if (sqrtPriceX96 <= sqrtA) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtA, sqrtB, liquidity, roundUp);
        } else if (sqrtPriceX96 < sqrtB) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtB, liquidity, roundUp);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtPriceX96, liquidity, roundUp);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtB, liquidity, roundUp);
        }
    }
}
