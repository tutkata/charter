import { useMemo, type ReactNode } from "react";

import { baseToken, quoteToken } from "../../state/labels";
import type { PoolState, StrategyState } from "../../state/types";
import { LiquidityChart, type ChartZone, type TickSpan } from "../../views/liquidity-chart";
import { PoolSummary } from "../../views/pool-summary";

interface PoolViewProps {
  pool: PoolState;
  /** Strategies on this pool, in id order. */
  strategies: readonly StrategyState[];
  selected: StrategyState | null;
  /** The pool and its strategies just before the latest action, if the pool existed then. */
  before: { pool: PoolState; strategies: readonly StrategyState[] } | null;
  /** Chain time, to age the oracle price. */
  now: number;
  /** Ranges a curator is composing and has not yet placed. */
  proposed: readonly TickSpan[];
}

/** The pool every screen acts on: its prices, its fee, and where each strategy's liquidity sits. */
export function PoolView({ pool, strategies, selected, before, now, proposed }: PoolViewProps): ReactNode {
  const referenceTick = pool.reference?.tick;
  const tolerance = selected?.charter.maxSpotDeviation;
  const name = selected?.name;
  // A rebalance runs only while the pool price is inside this band around the oracle price.
  const zone = useMemo<ChartZone | null>(
    () =>
      referenceTick === undefined || tolerance === undefined || name === undefined
        ? null
        : {
            tickLower: referenceTick - tolerance,
            tickUpper: referenceTick + tolerance,
            label: `Where ${name} may rebalance: pool price near the oracle price`,
          },
    [referenceTick, tolerance, name],
  );

  return (
    <section className="card" aria-label="Pool">
      <div className="card-header">
        <h2>
          {baseToken(pool).symbol} / {quoteToken(pool).symbol} pool
        </h2>
        <span className="label">Uniswap v4 · Charter hook · tick spacing {pool.key.tickSpacing}</span>
      </div>
      <PoolSummary pool={pool} now={now} />
      <LiquidityChart
        pool={pool}
        strategies={strategies}
        before={before}
        selectedId={selected?.id ?? null}
        zone={zone}
        proposed={proposed}
      />
    </section>
  );
}
