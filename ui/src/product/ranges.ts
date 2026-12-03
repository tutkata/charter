import type { RangeInput } from "../actions/calls";
import { parseAmount, type PairShape } from "../chain/units";
import { shapeOf } from "../state/labels";
import type { CharterState, PoolState } from "../state/types";

import { priceInput, priceSpan, tickFromPrice } from "./format";

/** One range as the curator types it: two prices and the share of each token's inventory it gets. */
export interface RangeRow {
  lower: string;
  upper: string;
  /** Percent of the strategy's token0. */
  share0: string;
  /** Percent of the strategy's token1. */
  share1: string;
}

export type Preset = "tight" | "wide" | "ladder";

export const PRESET_LABELS: Record<Preset, string> = {
  tight: "Tight, about 1% either side",
  wide: "Wide, about 10% either side",
  ladder: "Core and two wings",
};

/** Tick spacings either side of the oracle price that the tight and the wide presets reach. */
const TIGHT_CELLS = 2;
const WIDE_CELLS = 16;
/** A share typed in percent with two decimals is, read as raw units, already in basis points. */
const PERCENT_DECIMALS = 2;
const FULL_BUDGET_BPS = 10_000n;
const PRICE_DECIMALS = 18;

/** Ranges around the oracle price (the pool price until there is one), sized to fit the charter. */
export function presetRows(preset: Preset, pool: PoolState, charter: CharterState): RangeRow[] {
  const spacing = pool.key.tickSpacing;
  const shape = shapeOf(pool);
  const centre = Math.round((pool.reference?.tick ?? pool.tick) / spacing) * spacing;
  // Half-widths on the tick spacing, pulled inside the charter's narrowest and widest range.
  const narrowest = Math.ceil(charter.minWidth / 2 / spacing) * spacing;
  const widest = Math.max(Math.floor(charter.maxWidth / 2 / spacing) * spacing, narrowest);
  const tight = Math.min(Math.max(TIGHT_CELLS * spacing, narrowest), widest);
  const wide = Math.min(Math.max(WIDE_CELLS * spacing, tight + Math.max(charter.minWidth, spacing)), widest);

  if (preset === "tight") return [rowOf(centre - tight, centre + tight, "100", "100", shape)];
  if (preset === "wide") return [rowOf(centre - wide, centre + wide, "100", "100", shape)];
  // A range wholly above the pool's tick holds only token0, and one wholly below holds only token1.
  return [
    rowOf(centre - tight, centre + tight, "50", "50", shape),
    rowOf(centre - wide, centre - tight, "0", "50", shape),
    rowOf(centre + tight, centre + wide, "50", "0", shape),
  ];
}

function rowOf(tickLower: number, tickUpper: number, share0: string, share1: string, shape: PairShape): RangeRow {
  const [low, high] = priceSpan(tickLower, tickUpper, shape);
  return { lower: priceInput(low), upper: priceInput(high), share0, share1 };
}

/** A typed price as a tick on a multiple of `spacing`, or null if it is not a usable price. */
export function tickOfPriceText(text: string, shape: PairShape, spacing: number): number | null {
  // The amount parser accepts plain decimals only, which rules out signs, exponents and blanks.
  if (parseAmount(text, PRICE_DECIMALS) === null) return null;
  return tickFromPrice(Number(text), shape, spacing);
}

/** The rows as the ranges of a directive, each price snapped to the pool's tick spacing. */
export function parseRows(
  rows: readonly RangeRow[],
  pool: PoolState,
): { ranges: RangeInput[]; error: null } | { ranges: null; error: string } {
  const shape = shapeOf(pool);
  const ranges: RangeInput[] = [];
  for (const [index, row] of rows.entries()) {
    const name = `Range ${String(index + 1)}`;
    const a = tickOfPriceText(row.lower, shape, pool.key.tickSpacing);
    const b = tickOfPriceText(row.upper, shape, pool.key.tickSpacing);
    if (a === null || b === null) return { ranges: null, error: `${name}: enter both prices as numbers above zero.` };
    if (a === b) return { ranges: null, error: `${name}: its two prices fall on the same tick.` };
    const share0 = parseAmount(row.share0, PERCENT_DECIMALS);
    const share1 = parseAmount(row.share1, PERCENT_DECIMALS);
    if (share0 === null || share1 === null || share0 > FULL_BUDGET_BPS || share1 > FULL_BUDGET_BPS) {
      return { ranges: null, error: `${name}: each share is a percentage from 0 to 100.` };
    }
    ranges.push({
      tickLower: Math.min(a, b),
      tickUpper: Math.max(a, b),
      share0Bps: Number(share0),
      share1Bps: Number(share1),
    });
  }
  return { ranges, error: null };
}
