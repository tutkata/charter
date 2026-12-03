import type { ReactNode } from "react";

import { Chip } from "../../components/chip";
import { Delta } from "../../components/delta";
import { SHARE_DECIMALS, formatAmount, formatDuration, formatPrice, priceFromSqrt } from "../../chain/units";
import { useChain } from "../../state/chain-context";
import { quoteToken, shapeOf } from "../../state/labels";
import type { ActorState, PoolState, StrategyState } from "../../state/types";
import { seriesColor } from "../../views/series";
import { Capacity, Holders, Inventory, Ranges } from "../../views/strategy-card";
import { checkpoint, poke } from "../calls";
import {
  INDEX_DECIMALS,
  epochSoFar,
  formatBps,
  formatClock,
  formatIndex,
  formatRatioChange,
  formatSignedPercent,
  formatTicks,
  labelOf,
} from "../format";

interface StrategyViewProps {
  pool: PoolState;
  /** Strategies on this pool, in id order. */
  strategies: readonly StrategyState[];
  strategy: StrategyState;
  /** The strategy just before the latest action, if it existed then. */
  before: StrategyState | undefined;
  actors: readonly ActorState[];
  /** Chain time. */
  now: number;
  onSelect: (id: bigint) => void;
}

const BPS = 10_000n;

/** The selected strategy: what it is worth, how it stands against holding, what it holds and its rulebook. */
export function StrategyView(props: StrategyViewProps): ReactNode {
  const { pool, strategies, strategy, before, actors, now, onSelect } = props;
  const quote = quoteToken(pool);
  const seeded = strategy.supply > 0n;

  return (
    <section className="card" aria-label={`Strategy ${strategy.name}`}>
      <div className="card-header">
        <h2 className="row">
          <span className="swatch" style={{ background: seriesColor(strategy.id) }} />
          {strategy.name} <span className="muted">{strategy.symbol}</span>
        </h2>
        <div className="row">
          <Chip>Tier {strategy.tier}</Chip>
          {strategy.safeMode ? <Chip tone="critical">Safe mode</Chip> : <Chip tone="good">Active</Chip>}
          <span className="muted">Curator: {labelOf(strategy.curator, actors)}</span>
        </div>
      </div>

      {strategies.length > 1 ? (
        <div className="switcher" role="group" aria-label="Strategy shown">
          {strategies.map((entry) => (
            <button
              key={entry.id}
              type="button"
              className="switcher-item"
              aria-pressed={entry.id === strategy.id}
              onClick={() => {
                onSelect(entry.id);
              }}
            >
              <span className="swatch" style={{ background: seriesColor(entry.id) }} />
              {entry.name}
            </button>
          ))}
        </div>
      ) : null}

      {seeded ? (
        <>
          <Capacity strategy={strategy} quote={quote} before={before} />
          <Record strategy={strategy} pool={pool} before={before} />
          <Epoch strategy={strategy} now={now} />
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
            <h3>Track record</h3>
            <History strategy={strategy} pool={pool} />
          </div>
          <details>
            <summary>
              Who holds the {formatAmount(strategy.supply, SHARE_DECIMALS)} {strategy.symbol} shares
            </summary>
            <Holders strategy={strategy} actors={actors} before={before} />
          </details>
        </>
      ) : (
        <p className="empty">
          No first deposit yet. The account that opened this strategy, or its curator, makes it on the Curate screen;
          the first epoch starts there.
        </p>
      )}

      <details>
        <summary>The charter: what the curator may and may not do</summary>
        <CharterTerms strategy={strategy} pool={pool} />
      </details>
    </section>
  );
}

/** How the strategy stands against holding the same tokens: the index, its marks and the fee set aside. */
function Record({
  strategy,
  pool,
  before,
}: {
  strategy: StrategyState;
  pool: PoolState;
  before: StrategyState | undefined;
}): ReactNode {
  const quote = quoteToken(pool);
  const live = epochSoFar(strategy, pool);
  const sharePrice = strategy.nav.ok ? (strategy.nav.value * 10n ** BigInt(SHARE_DECIMALS)) / strategy.supply : null;
  const drawdownBps =
    strategy.peakIndex > strategy.excessIndex
      ? Number(((strategy.peakIndex - strategy.excessIndex) * BPS) / strategy.peakIndex)
      : 0;

  return (
    <div className="tiles">
      <div className="tile">
        <span className="tile-label">Share price</span>
        <span className="tile-value">{sharePrice === null ? "–" : formatAmount(sharePrice, quote.decimals, 4)}</span>
        <span className="tile-note">
          {quote.symbol} per share at the oracle price, before swap fees not yet collected
        </span>
      </div>
      <div className="tile">
        <span className="tile-label">Against holding, all epochs</span>
        <span className="tile-value">
          {formatRatioChange(strategy.excessIndex)}
          <Delta before={before?.excessIndex} after={strategy.excessIndex} decimals={INDEX_DECIMALS} />
        </span>
        <span className="tile-note">
          Index {formatIndex(strategy.excessIndex)} at the last close, net of performance fees
        </span>
      </div>
      <div className="tile">
        <span className="tile-label">This epoch so far</span>
        <span className="tile-value">{live === null ? "–" : formatSignedPercent(live)}</span>
        <span className="tile-note">Estimate against holding; fees not yet collected are left out</span>
      </div>
      <div className="tile">
        <span className="tile-label">Drawdown from peak</span>
        <span className="tile-value">{formatBps(drawdownBps)}</span>
        <span className="tile-note">
          Safe mode at {formatBps(strategy.charter.maxDrawdownBps)}. Peak {formatIndex(strategy.peakIndex)}
        </span>
      </div>
      <div className="tile">
        <span className="tile-label">High-water mark</span>
        <span className="tile-value">{formatIndex(strategy.highWaterMark)}</span>
        <span className="tile-note">
          A {formatBps(strategy.charter.performanceFeeBps)} fee is due only on a lasting gain above it
        </span>
      </div>
      <div className="tile">
        <span className="tile-label">Fee in escrow</span>
        <span className="tile-value">
          {formatAmount(strategy.feeEscrow, SHARE_DECIMALS)}
          <Delta before={before?.feeEscrow} after={strategy.feeEscrow} decimals={SHARE_DECIMALS} />
        </span>
        <span className="tile-note">
          {pool.feeWaitEpochs === 0
            ? "Shares set aside for the curator, paid at the next close"
            : `Shares set aside for the curator, paid once the gain has outlasted ${
                pool.feeWaitEpochs === 1 ? "1 close" : `${String(pool.feeWaitEpochs)} closes`
              }`}
        </span>
      </div>
    </div>
  );
}

/** The running epoch, with the two calls anyone may make on it. */
function Epoch({ strategy, now }: { strategy: StrategyState; now: number }): ReactNode {
  const { run, busy } = useChain();
  const length = strategy.charter.epochLength;
  const elapsed = Math.max(now - strategy.epochStart, 0);
  const remaining = strategy.epochStart + length - now;
  const over = remaining <= 0;
  const progress = Math.min(elapsed / length, 1) * 100;

  return (
    <div className="epoch">
      <div className="card-header">
        <h3>
          Epoch {strategy.epoch + 1}{" "}
          <span className="muted">
            began {formatClock(strategy.epochStart)}, runs {formatDuration(length)}
          </span>
        </h3>
        <span className="row">
          {over ? (
            <Chip tone="warning">Ready to close</Chip>
          ) : (
            <span className="muted">{formatDuration(remaining)} left</span>
          )}
          <Chip>
            {strategy.rebalancesThisEpoch} of {strategy.charter.maxRebalancesPerEpoch} rebalances used
          </Chip>
        </span>
      </div>
      <div
        className="meter"
        role="img"
        aria-label={`${progress.toFixed(0)} percent of the epoch has passed`}
        data-over={over}
      >
        <div className="meter-fill" style={{ width: `${String(progress)}%` }} />
      </div>
      <div className="row">
        <button
          type="button"
          className={over ? "button-primary" : undefined}
          disabled={busy !== null}
          onClick={() => {
            void run({
              title: `Close epoch ${String(strategy.epoch + 1)} of ${strategy.name}`,
              calls: [checkpoint(strategy.id)],
            });
          }}
        >
          Close the epoch
        </button>
        <button
          type="button"
          disabled={busy !== null}
          onClick={() => {
            void run({ title: `Test the drawdown limit of ${strategy.name}`, calls: [poke(strategy.id)] });
          }}
        >
          Test the drawdown limit now
        </button>
        <span className="muted">Anyone may send either. A close scores the epoch against holding.</span>
      </div>
    </div>
  );
}

/** Every epoch the strategy has closed, newest first, as the vault logged it. */
function History({ strategy, pool }: { strategy: StrategyState; pool: PoolState }): ReactNode {
  if (strategy.records.length === 0) {
    return <p className="empty">No epoch has closed yet. The first close writes the first line of the record.</p>;
  }
  const quote = quoteToken(pool);
  const shape = shapeOf(pool);
  // Per-share values are whole quote tokens scaled by 1e18.
  return (
    <div className="table-scroll">
      <table>
        <thead>
          <tr>
            <th>Epoch</th>
            <th>Closed</th>
            <th>Oracle price</th>
            <th>Share ({quote.symbol})</th>
            <th>Holding ({quote.symbol})</th>
            <th>Epoch result</th>
            <th>Index</th>
            <th>Fee shares paid</th>
            <th>Rebalances</th>
            <th>Tier</th>
          </tr>
        </thead>
        <tbody>
          {[...strategy.records].reverse().map((record) => (
            <tr key={record.epoch}>
              <td>{record.epoch}</td>
              <td>{formatClock(record.closedAt)}</td>
              <td>{formatPrice(priceFromSqrt(record.refSqrtPriceX96, shape))}</td>
              <td>{formatAmount(record.navPerShare, INDEX_DECIMALS, 6)}</td>
              <td>{formatAmount(record.hodlPerShare, INDEX_DECIMALS, 6)}</td>
              <td>{formatRatioChange(record.excess)}</td>
              <td>{formatIndex(record.excessIndex)}</td>
              <td>{formatAmount(record.feeShares, SHARE_DECIMALS)}</td>
              <td>{record.rebalances}</td>
              <td>{record.tier}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

/** The charter in words. These are the rules the vault checks every directive against. */
function CharterTerms({ strategy, pool }: { strategy: StrategyState; pool: PoolState }): ReactNode {
  const charter = strategy.charter;
  const quote = quoteToken(pool);
  const terms: [string, string][] = [
    ["Range width", `${formatTicks(charter.minWidth)} to ${formatTicks(charter.maxWidth)}`],
    ["Furthest a range may sit from the oracle price", formatTicks(charter.maxDistance)],
    ["Pool price must be this close to the oracle price", formatTicks(charter.maxSpotDeviation)],
    ["Ranges per directive", String(charter.maxRanges)],
    ["Rebalances per epoch", String(charter.maxRebalancesPerEpoch)],
    ["Gap between rebalances", formatDuration(charter.minRebalanceInterval)],
    ["Epoch length", formatDuration(charter.epochLength)],
    ["Performance fee", `${formatBps(charter.performanceFeeBps)} of the gain over holding`],
    ["Drawdown that starts safe mode", formatBps(charter.maxDrawdownBps)],
    ["Safe-mode range, either side of the oracle price", formatTicks(charter.safeWidth)],
    ["Notice before any charter change", formatDuration(charter.timelock)],
    ["Paid to whoever executes a directive", `${formatAmount(charter.executorBounty, quote.decimals)} ${quote.symbol}`],
  ];
  return (
    <div className="stack">
      <dl className="terms">
        {terms.map(([term, value]) => (
          <div key={term}>
            <dt>{term}</dt>
            <dd>{value}</dd>
          </div>
        ))}
      </dl>
      <p className="muted">
        The curator signs where the liquidity goes; the vault places it only inside these rules. No instruction lets the
        curator trade the tokens or take them out, and a withdrawal needs nobody's permission.
      </p>
    </div>
  );
}
