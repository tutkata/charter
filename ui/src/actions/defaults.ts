import { alignDown } from "../chain/units";
import type { CharterState, TokenInfo } from "../state/types";

import type { RangeInput } from "./calls";

export const DEFAULT_TICK_SPACING = 60;
export const DEFAULT_PRICE = "100";
/** Whole quote tokens a strategy may pay executors per epoch. The default charter spends four of them. */
export const DEFAULT_BOUNTY_LIMIT = "10";
/** Closes a gain must outlast before its performance fee is paid. None, so a fee shows at the first checkpoint. */
export const DEFAULT_FEE_WAIT = 0;
/** Tick spacings on either side of the price that the one-range preset covers. */
export const PRESET_HALF_WIDTH = 10;

const FULL_BUDGET_BPS = 10_000;

/** v4 orders a pool's two currencies by address. */
export function sortTokens(tokens: readonly TokenInfo[]): [TokenInfo, TokenInfo] | null {
  const [first, second] = [...tokens].sort((a, b) => (BigInt(a.address) < BigInt(b.address) ? -1 : 1));
  return first && second ? [first, second] : null;
}

/** The token with fewer decimals is the stablecoin of the test pair, and the natural quote. */
export function pickQuote(token0: TokenInfo, token1: TokenInfo): TokenInfo {
  return token0.decimals <= token1.decimals ? token0 : token1;
}

/** A charter that passes the vault's limits, sized to the pool's tick spacing. */
export function defaultCharter(tickSpacing: number, quoteDecimals: number): CharterState {
  return {
    minWidth: tickSpacing * 2,
    maxWidth: tickSpacing * 200,
    maxDistance: tickSpacing * 100,
    maxSpotDeviation: 100,
    maxRanges: 3,
    maxRebalancesPerEpoch: 4,
    minRebalanceInterval: 600,
    epochLength: 86_400,
    performanceFeeBps: 1_000,
    maxDrawdownBps: 2_000,
    safeWidth: tickSpacing * 100,
    timelock: 172_800,
    executorBounty: 10n ** BigInt(quoteDecimals),
  };
}

/** One range holding the whole inventory, reaching `cells` tick spacings either side of the price's cell. */
export function rangeAround(tick: number, tickSpacing: number, cells: number): RangeInput {
  const cell = alignDown(tick, tickSpacing);
  return {
    tickLower: cell - cells * tickSpacing,
    tickUpper: cell + (cells + 1) * tickSpacing,
    share0Bps: FULL_BUDGET_BPS,
    share1Bps: FULL_BUDGET_BPS,
  };
}
