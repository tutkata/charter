// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import {CharterMath} from "../src/libraries/CharterMath.sol";

contract CharterMathTest is Test {
    /// With the price a hair inside either edge of a range, one token's budget alone would buy
    /// more liquidity than a uint128 holds. The fit must still return liquidity, and liquidity
    /// that both budgets cover at the pool's rounded-up cost.
    function testFuzz_fitLiquidity_nextToAnEdge_fitsBothBudgets(
        int24 lowerSeed,
        uint24 widthSeed,
        uint160 gapSeed,
        bool atUpperEdge,
        uint128 budgetSeed0,
        uint128 budgetSeed1
    ) public pure {
        int24 tickLower = int24(bound(lowerSeed, -200_000, 200_000));
        int24 tickUpper = tickLower + int24(uint24(bound(widthSeed, 1, 20_000)));
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
        uint160 gap = uint160(bound(gapSeed, 1, 1e12)); // far narrower than any one-tick range here
        uint160 sqrtPrice = atUpperEdge ? sqrtUpper - gap : sqrtLower + gap;
        uint256 budget0 = bound(budgetSeed0, 1e6, type(uint128).max);
        uint256 budget1 = bound(budgetSeed1, 1e6, type(uint128).max);

        uint128 liquidity = CharterMath.fitLiquidity(sqrtPrice, tickLower, tickUpper, budget0, budget1);

        assertGt(liquidity, 0, "budgets of a million units buy some liquidity");
        assertLe(SqrtPriceMath.getAmount0Delta(sqrtPrice, sqrtUpper, liquidity, true), budget0, "token0 over budget");
        assertLe(SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtPrice, liquidity, true), budget1, "token1 over budget");
    }
}
