import { SHARE_DECIMALS, formatAmount, formatFee, formatLiquidity, formatPrice, priceFromSqrt } from "../chain/units";

import { poolLabel, quoteToken, shapeOf, strategyLabel } from "./labels";
import type { PoolState, PositionState, Snapshot, StrategyState } from "./types";

export interface Change {
  subject: string;
  field: string;
  before: string;
  after: string;
  trend: "up" | "down" | "changed";
}

const NOTHING = "–";

/** Everything that differs between two snapshots, in the words the rest of the UI uses. */
export function diffSnapshots(before: Snapshot | null, after: Snapshot): Change[] {
  if (!before) return [];
  const changes: Change[] = [];

  for (const pool of after.pools) {
    diffPool(
      changes,
      before.pools.find((candidate) => candidate.id === pool.id),
      pool,
    );
    const earlier = before.pools.find((candidate) => candidate.id === pool.id);
    if (earlier) {
      text(
        changes,
        `Pool ${poolLabel(pool)}`,
        "reference",
        freshness(earlier, before.timestamp),
        freshness(pool, after.timestamp),
      );
    }
  }
  for (const strategy of after.strategies) {
    diffStrategy(
      changes,
      before,
      after,
      before.strategies.find((candidate) => candidate.id === strategy.id),
      strategy,
    );
  }
  for (const [actorIndex, actor] of after.actors.entries()) {
    const earlier = before.actors[actorIndex];
    for (const [tokenIndex, token] of after.tokens.entries()) {
      amount(
        changes,
        actor.label,
        token.symbol,
        earlier?.balances[tokenIndex],
        actor.balances[tokenIndex],
        token.decimals,
      );
    }
  }
  return changes;
}

function diffPool(changes: Change[], before: PoolState | undefined, after: PoolState): void {
  const subject = `Pool ${poolLabel(after)}`;
  const shape = shapeOf(after);
  if (!before) {
    changes.push({
      subject,
      field: "created at price",
      before: NOTHING,
      after: formatPrice(priceFromSqrt(after.sqrtPriceX96, shape)),
      trend: "changed",
    });
    return;
  }
  if (before.sqrtPriceX96 !== after.sqrtPriceX96) {
    const from = priceFromSqrt(before.sqrtPriceX96, shape);
    const to = priceFromSqrt(after.sqrtPriceX96, shape);
    changes.push({
      subject,
      field: "pool price",
      before: formatPrice(from),
      after: formatPrice(to),
      trend: to > from ? "up" : "down",
    });
    text(changes, subject, "pool tick", String(before.tick), String(after.tick));
  }
  if (before.liquidity !== after.liquidity) {
    changes.push({
      subject,
      field: "liquidity in range",
      before: formatLiquidity(before.liquidity),
      after: formatLiquidity(after.liquidity),
      trend: after.liquidity > before.liquidity ? "up" : "down",
    });
  }
  text(changes, subject, "reference price", referencePrice(before), referencePrice(after));
  text(changes, subject, "market status", before.reference?.status ?? NOTHING, after.reference?.status ?? NOTHING);
  text(changes, subject, "swap fee", policyFee(before), policyFee(after));
  text(changes, subject, "swaps", policyHalt(before), policyHalt(after));
}

function diffStrategy(
  changes: Change[],
  before: Snapshot,
  after: Snapshot,
  earlier: StrategyState | undefined,
  strategy: StrategyState,
): void {
  const subject = `Strategy ${strategyLabel(strategy)}`;
  const pool = after.pools.find((candidate) => candidate.id === strategy.poolId);
  if (!earlier) {
    changes.push({ subject, field: "created", before: NOTHING, after: `shares ${strategy.symbol}`, trend: "changed" });
  }
  amount(changes, subject, "share supply", earlier?.supply, strategy.supply, SHARE_DECIMALS);
  if (pool) {
    amount(changes, subject, `idle ${pool.token0.symbol}`, earlier?.idle0, strategy.idle0, pool.token0.decimals);
    amount(changes, subject, `idle ${pool.token1.symbol}`, earlier?.idle1, strategy.idle1, pool.token1.decimals);
    amount(changes, subject, `holds ${pool.token0.symbol}`, earlier?.total0, strategy.total0, pool.token0.decimals);
    amount(changes, subject, `holds ${pool.token1.symbol}`, earlier?.total1, strategy.total1, pool.token1.decimals);
    const quote = quoteToken(pool);
    const navBefore = earlier?.nav.ok ? earlier.nav.value : undefined;
    const navAfter = strategy.nav.ok ? strategy.nav.value : undefined;
    if (navBefore !== undefined && navAfter !== undefined) {
      amount(changes, subject, `NAV (${quote.symbol})`, navBefore, navAfter, quote.decimals);
    }
    if (earlier) text(changes, subject, "valuation", valuation(earlier), valuation(strategy));
  }
  if (earlier) {
    amount(changes, subject, "index against holding", earlier.excessIndex, strategy.excessIndex, SHARE_DECIMALS);
    amount(changes, subject, "fee escrow (shares)", earlier.feeEscrow, strategy.feeEscrow, SHARE_DECIMALS);
    text(changes, subject, "epochs closed", String(earlier.epoch), String(strategy.epoch));
    text(
      changes,
      subject,
      "rebalances this epoch",
      String(earlier.rebalancesThisEpoch),
      String(strategy.rebalancesThisEpoch),
    );
    text(changes, subject, "directive nonce", String(earlier.nonce), String(strategy.nonce));
    text(changes, subject, "capacity tier", String(earlier.tier), String(strategy.tier));
    text(changes, subject, "safe mode", earlier.safeMode ? "on" : "off", strategy.safeMode ? "on" : "off");
  }
  text(
    changes,
    subject,
    "ranges",
    earlier ? describePositions(earlier.positions) : NOTHING,
    describePositions(strategy.positions),
  );
  for (const [actorIndex, actor] of after.actors.entries()) {
    if (!before.actors[actorIndex]) continue;
    amount(
      changes,
      actor.label,
      `${strategy.symbol} shares`,
      earlier?.holdings[actorIndex] ?? 0n,
      strategy.holdings[actorIndex],
      SHARE_DECIMALS,
    );
  }
}

function amount(
  changes: Change[],
  subject: string,
  field: string,
  before: bigint | undefined,
  after: bigint | undefined,
  decimals: number,
): void {
  const from = before ?? 0n;
  const to = after ?? 0n;
  if (from === to) return;
  // A change smaller than the short format shows would read as "x fell to x": print it in full.
  const precision = formatAmount(from, decimals) === formatAmount(to, decimals) ? decimals : undefined;
  changes.push({
    subject,
    field,
    before: formatAmount(from, decimals, precision),
    after: formatAmount(to, decimals, precision),
    trend: to > from ? "up" : "down",
  });
}

function text(changes: Change[], subject: string, field: string, before: string, after: string): void {
  if (before !== after) changes.push({ subject, field, before, after, trend: "changed" });
}

function referencePrice(pool: PoolState): string {
  return pool.reference ? formatPrice(priceFromSqrt(pool.reference.sqrtPriceX96, shapeOf(pool))) : NOTHING;
}

function policyFee(pool: PoolState): string {
  return pool.policy.kind === "unknown" ? NOTHING : formatFee(pool.policy.fee);
}

function policyHalt(pool: PoolState): string {
  return pool.policy.kind === "adjustable" && pool.policy.halted ? "halted" : "open";
}

function describePositions(positions: readonly PositionState[]): string {
  if (positions.length === 0) return "none";
  return positions
    .map(
      (position) =>
        `[${String(position.tickLower)}, ${String(position.tickUpper)}] ${formatLiquidity(position.liquidity)}`,
    )
    .join("; ");
}

/** Whether the vault can mark the strategy, and if not, the reason it gives. */
function valuation(strategy: StrategyState): string {
  return strategy.nav.ok ? "available" : `refused, ${strategy.nav.reason}`;
}

/** Whether the vault would accept the pool's reference at `timestamp`, by the rule in `_usableReference`. */
function freshness(pool: PoolState, timestamp: number): string {
  if (!pool.reference) return "not posted";
  if (pool.reference.status === "Unknown") return "unusable, market status unknown";
  if (pool.reference.status === "Closed") return "usable, market closed";
  return timestamp > pool.reference.updatedAt + pool.maxReferenceAge ? "stale" : "fresh";
}

/** The line a deliberate jump of the chain's clock adds to the log. */
export function clockChange(before: Snapshot, after: Snapshot): Change {
  return {
    subject: "Chain",
    field: "time",
    before: clock(before.timestamp),
    after: clock(after.timestamp),
    trend: "up",
  };
}

function clock(timestamp: number): string {
  return new Date(timestamp * 1_000).toISOString().replace("T", " ").slice(0, 19);
}
