import { formatUnits, parseUnits } from "viem";

export const BPS = 10_000n;
export const SHARE_DECIMALS = 18;

const Q96 = 2n ** 96n;
const PRICE_DECIMALS = 18;

/** Which token of a pool is the quote, and the decimals of both. */
export interface PairShape {
  decimals0: number;
  decimals1: number;
  quoteIsToken0: boolean;
}

/** Parses a decimal string into raw units. Returns null for anything that is not a plain number. */
export function parseAmount(text: string, decimals: number): bigint | null {
  const cleaned = text.trim().replaceAll(",", "");
  // Digits with at most one decimal point, and no more fraction digits than the token has.
  const match = /^(\d+)(?:\.(\d*))?$/.exec(cleaned);
  if (!match) return null;
  if ((match[2] ?? "").length > decimals) return null;
  return parseUnits(cleaned, decimals);
}

/** Parses a whole number within bounds. Returns null for anything else. */
export function parseInteger(text: string, minimum: number, maximum: number): number | null {
  // An optional minus sign and digits only.
  if (!/^-?\d+$/.test(text.trim())) return null;
  const value = Number(text.trim());
  return Number.isSafeInteger(value) && value >= minimum && value <= maximum ? value : null;
}

/** Formats raw units for reading. Truncates, never rounds up, and never shows a non-zero value as 0. */
export function formatAmount(value: bigint, decimals: number, maxFraction = 4): string {
  const negative = value < 0n;
  const [whole = "0", fraction = ""] = formatUnits(negative ? -value : value, decimals).split(".");
  // Inserts a comma before every group of three digits counted from the right.
  const grouped = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  const shown = fraction.slice(0, maxFraction).replace(/0+$/, "");
  const body = shown ? `${grouped}.${shown}` : grouped;
  const sign = negative ? "-" : "";
  if (value !== 0n && body === "0") return `${sign}<0.${"0".repeat(Math.max(maxFraction - 1, 0))}1`;
  return `${sign}${body}`;
}

/** Display only: quote tokens per base token at a sqrt price. Never used to build a transaction. */
export function priceFromSqrt(sqrtPriceX96: bigint, shape: PairShape): number {
  const ratio = Number(sqrtPriceX96) / Number(Q96);
  return orient(ratio * ratio * 10 ** (shape.decimals0 - shape.decimals1), shape);
}

/** Display only: quote tokens per base token at a tick. */
export function priceFromTick(tick: number, shape: PairShape): number {
  return orient(1.0001 ** tick * 10 ** (shape.decimals0 - shape.decimals1), shape);
}

function orient(token1PerToken0: number, shape: PairShape): number {
  return shape.quoteIsToken0 ? 1 / token1PerToken0 : token1PerToken0;
}

/** The exact sqrt price for a price typed as quote tokens per base token, or null if unusable. */
export function sqrtPriceFromPrice(priceText: string, shape: PairShape): bigint | null {
  const price = parseAmount(priceText, PRICE_DECIMALS);
  if (price === null || price === 0n) return null;
  const scale = 10n ** BigInt(PRICE_DECIMALS);
  const unit0 = 10n ** BigInt(shape.decimals0);
  const unit1 = 10n ** BigInt(shape.decimals1);
  // v4 prices are raw token1 per raw token0. With token0 as quote the typed price is inverted.
  const [numerator, denominator] = shape.quoteIsToken0
    ? [scale * unit1, price * unit0]
    : [price * unit1, scale * unit0];
  return integerSqrt((numerator << 192n) / denominator);
}

function integerSqrt(value: bigint): bigint {
  if (value < 2n) return value;
  let low = value;
  let next = (low + 1n) / 2n;
  while (next < low) {
    low = next;
    next = (low + value / low) / 2n;
  }
  return low;
}

/** The lower edge of the tick-spacing cell that holds `tick`. */
export function alignDown(tick: number, spacing: number): number {
  return Math.floor(tick / spacing) * spacing;
}

export function formatPrice(price: number, significantDigits = 6): string {
  if (!Number.isFinite(price)) return "–";
  return price.toLocaleString("en-US", { maximumSignificantDigits: significantDigits });
}

/** Liquidity has no natural unit, so it is shown in scientific notation: 3.38e22. */
export function formatLiquidity(liquidity: bigint): string {
  if (liquidity === 0n) return "0";
  return Number(liquidity).toExponential(2).replace("e+", "e");
}

/** v4 fees are in pips, hundredths of a basis point: 3000 is 0.30%. */
export function formatFee(pips: number): string {
  return `${(pips / 10_000).toFixed(2)}%`;
}

export function formatDuration(totalSeconds: number): string {
  if (totalSeconds < 60) return `${String(totalSeconds)}s`;
  if (totalSeconds < 3_600) return `${String(Math.floor(totalSeconds / 60))}m`;
  if (totalSeconds < 86_400) return `${(totalSeconds / 3_600).toFixed(1)}h`;
  return `${(totalSeconds / 86_400).toFixed(1)}d`;
}

export function shortAddress(address: string): string {
  return `${address.slice(0, 6)}…${address.slice(-4)}`;
}
