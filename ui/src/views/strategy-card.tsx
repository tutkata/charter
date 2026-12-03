import type { ReactNode } from "react";

import { Chip } from "../components/chip";
import { Delta } from "../components/delta";
import { SHARE_DECIMALS, formatAmount, formatLiquidity, formatPrice, priceFromTick } from "../chain/units";
import { quoteToken, shapeOf, strategyLabel } from "../state/labels";
import type { ActorState, PoolState, StrategyState, TokenInfo } from "../state/types";

import { seriesColor } from "./series";

interface StrategyCardProps {
  strategy: StrategyState;
  pool: PoolState;
  actors: readonly ActorState[];
  /** The strategy just before the latest action, if it existed then. */
  before: StrategyState | undefined;
  selected: boolean;
  onSelect: () => void;
}

const PERCENT_SCALE = 10_000n;

/** One strategy: what it holds, where it sits, who owns it, and how the latest action moved each number. */
export function StrategyCard({ strategy, pool, actors, before, selected, onSelect }: StrategyCardProps): ReactNode {
  const quote = quoteToken(pool);
  const curator = actors.find((actor) => actor.address === strategy.curator)?.label ?? strategy.curator;

  return (
    <section className="card" aria-label={`Strategy ${strategyLabel(strategy)}`}>
      <div className="card-header">
        <h2 className="row">
          <span className="swatch" style={{ background: seriesColor(strategy.id) }} />
          {strategyLabel(strategy)} <span className="muted">({strategy.symbol})</span>
        </h2>
        <div className="row">
          <Chip>Tier {strategy.tier}</Chip>
          {strategy.safeMode ? <Chip tone="critical">Safe mode</Chip> : null}
          <span className="muted">Curator: {curator}</span>
          <button type="button" className="button-small" onClick={onSelect} aria-pressed={selected}>
            {selected ? "Selected" : "Select"}
          </button>
        </div>
      </div>

      <Capacity strategy={strategy} quote={quote} before={before} />

      <div className="field-grid">
        <Inventory
          token={pool.token0}
          total={strategy.total0}
          idle={strategy.idle0}
          beforeTotal={before?.total0}
          beforeIdle={before?.idle0}
        />
        <Inventory
          token={pool.token1}
          total={strategy.total1}
          idle={strategy.idle1}
          beforeTotal={before?.total1}
          beforeIdle={before?.idle1}
        />
      </div>

      <div className="stack">
        <h3>Ranges</h3>
        <Ranges strategy={strategy} pool={pool} />
      </div>

      <div className="stack">
        <h3>
          Shares: {formatAmount(strategy.supply, SHARE_DECIMALS)} {strategy.symbol}
          <Delta before={before?.supply} after={strategy.supply} decimals={SHARE_DECIMALS} />
        </h3>
        <Holders strategy={strategy} actors={actors} before={before} />
      </div>
    </section>
  );
}

export function Capacity({
  strategy,
  quote,
  before,
}: {
  strategy: StrategyState;
  quote: TokenInfo;
  before: StrategyState | undefined;
}): ReactNode {
  if (!strategy.nav.ok) {
    return (
      <div className="row">
        <Chip tone="warning">Cannot be valued</Chip>
        <span className="muted">
          The vault refuses to mark it: {strategy.nav.reason}. Deposits pause; withdrawals stay open.
        </span>
      </div>
    );
  }
  const nav = strategy.nav.value;
  const filled = strategy.capacity === 0n ? 0 : Number((nav * PERCENT_SCALE) / strategy.capacity) / 100;
  return (
    <div className="stack" style={{ gap: "var(--space-1)" }}>
      <div className="card-header">
        <span>
          NAV at the reference: <strong>{formatAmount(nav, quote.decimals, 2)}</strong> {quote.symbol}
          <Delta before={before?.nav.ok ? before.nav.value : undefined} after={nav} decimals={quote.decimals} />
        </span>
        <span className="muted">
          {filled.toFixed(2)}% of {formatAmount(strategy.capacity, quote.decimals, 0)} {quote.symbol} capacity
        </span>
      </div>
      <div className="meter" role="img" aria-label={`${filled.toFixed(2)} percent of deposit capacity used`}>
        <div className="meter-fill" style={{ width: `${String(Math.min(filled, 100))}%` }} />
      </div>
    </div>
  );
}

interface InventoryProps {
  token: TokenInfo;
  total: bigint;
  idle: bigint;
  beforeTotal: bigint | undefined;
  beforeIdle: bigint | undefined;
}

/** One token's holdings, split into what waits idle in the vault and what is placed in ranges. */
export function Inventory({ token, total, idle, beforeTotal, beforeIdle }: InventoryProps): ReactNode {
  const placed = total > idle ? total - idle : 0n;
  // Display only: the split of a bar, which needs no more than float precision.
  const idleShare = total === 0n ? 0 : Number((idle * PERCENT_SCALE) / total);
  return (
    <div className="inventory">
      <span>
        <strong>{formatAmount(total, token.decimals)}</strong> {token.symbol}
        <Delta before={beforeTotal} after={total} decimals={token.decimals} />
      </span>
      <div
        className="split-bar"
        role="img"
        aria-label={`${token.symbol}: ${String(idleShare / 100)} percent idle, the rest in ranges`}
      >
        {total === 0n ? <span className="split-idle" style={{ flexGrow: 1, opacity: 0.3 }} /> : null}
        {idle > 0n ? <span className="split-idle" style={{ flexGrow: idleShare }} /> : null}
        {placed > 0n ? (
          <span style={{ flexGrow: Number(PERCENT_SCALE) - idleShare, background: "var(--accent)" }} />
        ) : null}
      </div>
      <div className="inventory-legend">
        <span>
          <span className="swatch split-idle" /> Idle {formatAmount(idle, token.decimals)}
          <Delta before={beforeIdle} after={idle} decimals={token.decimals} />
        </span>
        <span>
          <span className="swatch" style={{ background: "var(--accent)" }} /> In ranges{" "}
          {formatAmount(placed, token.decimals)}
        </span>
      </div>
    </div>
  );
}

export function Ranges({ strategy, pool }: { strategy: StrategyState; pool: PoolState }): ReactNode {
  if (strategy.positions.length === 0) {
    return <p className="empty">No ranges. Everything this strategy holds is idle until it is rebalanced.</p>;
  }
  const shape = shapeOf(pool);
  return (
    <div className="table-scroll">
      <table>
        <thead>
          <tr>
            <th>Ticks</th>
            <th>Price range</th>
            <th>Liquidity</th>
            <th>At pool price</th>
          </tr>
        </thead>
        <tbody>
          {strategy.positions.map((position, index) => {
            const prices = [priceFromTick(position.tickLower, shape), priceFromTick(position.tickUpper, shape)].sort(
              (a, b) => a - b,
            );
            const inRange = pool.tick >= position.tickLower && pool.tick < position.tickUpper;
            return (
              <tr key={index}>
                <td>
                  {position.tickLower} to {position.tickUpper}
                </td>
                <td>
                  {formatPrice(prices[0] ?? 0, 5)} to {formatPrice(prices[1] ?? 0, 5)}
                </td>
                <td>{formatLiquidity(position.liquidity)}</td>
                <td>{inRange ? <Chip tone="good">In range</Chip> : <Chip>Out of range</Chip>}</td>
              </tr>
            );
          })}
        </tbody>
      </table>
    </div>
  );
}

export function Holders({
  strategy,
  actors,
  before,
}: {
  strategy: StrategyState;
  actors: readonly ActorState[];
  before: StrategyState | undefined;
}): ReactNode {
  if (strategy.supply === 0n) {
    return <p className="empty">Not seeded yet. The first deposit is priced at the oracle reference.</p>;
  }
  const held = strategy.holdings.reduce((sum, shares) => sum + shares, 0n);
  return (
    <div className="table-scroll">
      <table>
        <thead>
          <tr>
            <th>Holder</th>
            <th>Shares</th>
            <th>Of supply</th>
          </tr>
        </thead>
        <tbody>
          {actors.map((actor, index) => {
            const shares = strategy.holdings[index] ?? 0n;
            if (shares === 0n && (before?.holdings[index] ?? 0n) === 0n) return null;
            return (
              <tr key={actor.address}>
                <td>{actor.label}</td>
                <td>
                  {formatAmount(shares, SHARE_DECIMALS)}
                  <Delta
                    before={before ? (before.holdings[index] ?? 0n) : undefined}
                    after={shares}
                    decimals={SHARE_DECIMALS}
                  />
                </td>
                <td>{percentOf(shares, strategy.supply)}</td>
              </tr>
            );
          })}
          <tr>
            <td>Locked at first deposit</td>
            <td>{formatAmount(strategy.supply - held, SHARE_DECIMALS, 18)}</td>
            <td>{percentOf(strategy.supply - held, strategy.supply)}</td>
          </tr>
        </tbody>
      </table>
    </div>
  );
}

function percentOf(part: bigint, whole: bigint): string {
  if (whole === 0n) return "–";
  return `${(Number((part * PERCENT_SCALE) / whole) / 100).toFixed(2)}%`;
}
