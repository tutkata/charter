import type { PairShape } from "../chain/units";

import type { PoolState, StrategyState, TokenInfo } from "./types";

export function shapeOf(pool: PoolState): PairShape {
  return { decimals0: pool.token0.decimals, decimals1: pool.token1.decimals, quoteIsToken0: pool.quoteIsToken0 };
}

export function quoteToken(pool: PoolState): TokenInfo {
  return pool.quoteIsToken0 ? pool.token0 : pool.token1;
}

export function baseToken(pool: PoolState): TokenInfo {
  return pool.quoteIsToken0 ? pool.token1 : pool.token0;
}

export function poolLabel(pool: PoolState): string {
  return `${baseToken(pool).symbol}/${quoteToken(pool).symbol}, spacing ${String(pool.key.tickSpacing)}`;
}

export function strategyLabel(strategy: StrategyState): string {
  return `#${String(strategy.id)} ${strategy.name}`;
}
