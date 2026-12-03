import { formatAmount, formatPrice, priceFromTick, type PairShape } from "../chain/units";
import type { ActorState, PoolState, StrategyState, TokenInfo } from "../state/types";

/** The vault's indexes and per-share values are scaled by 1e18. */
export const INDEX_DECIMALS = 18;
const ONE = 10n ** 18n;
/** v4's tick bounds (TickMath.MIN_TICK and MAX_TICK). */
const MAX_TICK = 887_272;
const TICK_BASE = 1.0001;
const Q96 = 2 ** 96;

/** A 1e18-scaled index as it stands: 1.01230. */
export function formatIndex(index: bigint): string {
  return formatAmount(index, INDEX_DECIMALS, 5);
}

/** A 1e18-scaled ratio as a signed percentage against 1: 1.0123e18 reads "+1.230%". */
export function formatRatioChange(ratio: bigint): string {
  // Display only: millionths of the ratio are far finer than the three decimals shown.
  return formatSignedPercent(Number(((ratio - ONE) * 1_000_000n) / ONE) / 1_000_000);
}

/** A fraction as a signed percentage: 0.0123 reads "+1.230%". */
export function formatSignedPercent(fraction: number): string {
  const text = (fraction * 100).toFixed(3);
  // Avoids a signed zero such as "-0.000%".
  if (Number(text) === 0) return "0.000%";
  return `${fraction > 0 ? "+" : ""}${text}%`;
}

/** Basis points as a percentage: 1000 reads "10%". */
export function formatBps(bps: number): string {
  return `${String(bps / 100)}%`;
}

/** A width in ticks with the price move it stands for: "120 ticks (1.21%)". */
export function formatTicks(ticks: number): string {
  const move = (TICK_BASE ** ticks - 1) * 100;
  return `${ticks.toLocaleString("en-US")} ticks (${move >= 100 ? move.toFixed(0) : move.toFixed(2)}%)`;
}

export function formatClock(timestamp: number): string {
  return `${new Date(timestamp * 1_000).toISOString().replace("T", " ").slice(0, 16)} UTC`;
}

/** The share `part` is of `whole`, as a percentage with two decimals. */
export function formatShareOf(part: bigint, whole: bigint): string {
  if (whole === 0n) return "–";
  return `${(Number((part * 1_000_000n) / whole) / 10_000).toFixed(2)}%`;
}

/** A price as plain digits an amount field accepts, precise enough to name one tick-spacing cell. */
export function priceInput(price: number): string {
  return formatPrice(price, 7).replaceAll(",", "");
}

/**
 * The tick nearest a price typed as quote tokens per base token, on a multiple of `spacing`.
 * Null for a price that is not above zero or lies outside v4's tick range. Ticks are whole
 * numbers, so the floating-point step here cannot leak into an amount.
 */
export function tickFromPrice(price: number, shape: PairShape, spacing: number): number | null {
  if (!Number.isFinite(price) || price <= 0) return null;
  const token1PerToken0 = shape.quoteIsToken0 ? 1 / price : price;
  const raw = token1PerToken0 / 10 ** (shape.decimals0 - shape.decimals1);
  const aligned = Math.round(Math.log(raw) / Math.log(TICK_BASE) / spacing) * spacing;
  if (Math.abs(aligned) > MAX_TICK) return null;
  // Rounding a small negative gives -0, which reads as "-0" in some formats.
  return aligned === 0 ? 0 : aligned;
}

/** The two prices at a tick span's edges, lower first whichever token is the quote. */
export function priceSpan(tickLower: number, tickUpper: number, shape: PairShape): [number, number] {
  const a = priceFromTick(tickLower, shape);
  const b = priceFromTick(tickUpper, shape);
  return a <= b ? [a, b] : [b, a];
}

/**
 * An account's wallet balance of a token. `tokens` is the snapshot's token list, which the
 * balances are ordered by. Addresses reach the page in mixed and in lower case, so they are
 * compared without regard to case.
 */
export function walletBalance(actor: ActorState, tokens: readonly TokenInfo[], token: string): bigint {
  const index = tokens.findIndex((entry) => entry.address.toLowerCase() === token.toLowerCase());
  return actor.balances[index] ?? 0n;
}

/** The label of the account at `address`, or the address itself when it is not one of the page's accounts. */
export function labelOf(address: string, actors: readonly ActorState[]): string {
  const known = actors.find((actor) => actor.address.toLowerCase() === address.toLowerCase());
  return known ? known.label : `${address.slice(0, 6)}…${address.slice(-4)}`;
}

/**
 * Display only: how the strategy stands against holding its start-of-epoch inventory, at the
 * oracle price, as a fraction. Fees the positions have earned and not yet collected are left
 * out, so it understates a little; the vault's own mark at the close is what counts.
 */
export function epochSoFar(strategy: StrategyState, pool: PoolState): number | null {
  if (!strategy.nav.ok || !pool.reference || strategy.supply === 0n || strategy.startSupply === 0n) return null;
  const ratio = Number(pool.reference.sqrtPriceX96) / Q96;
  const token1PerToken0 = ratio * ratio;
  const held = pool.quoteIsToken0
    ? Number(strategy.start0) + Number(strategy.start1) / token1PerToken0
    : Number(strategy.start0) * token1PerToken0 + Number(strategy.start1);
  if (held === 0) return null;
  const perShare = Number(strategy.nav.value) / Number(strategy.supply);
  return perShare / (held / Number(strategy.startSupply)) - 1;
}
