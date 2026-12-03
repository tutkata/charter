import { useState, type ReactNode } from "react";
import type { Hex } from "viem";

import { GuardsPanel } from "./actions/guards-panel";
import { LiquidityPanel } from "./actions/liquidity-panel";
import { MarketPanel } from "./actions/market-panel";
import { PoolPanel } from "./actions/pool-panel";
import { quickStart } from "./actions/quick-start";
import { RebalancePanel } from "./actions/rebalance-panel";
import { StrategyPanel } from "./actions/strategy-panel";
import { TradePanel } from "./actions/trade-panel";
import { RPC_URL } from "./chain/clients";
import { useChain } from "./state/chain-context";
import { poolLabel } from "./state/labels";
import type { PoolState, Snapshot, StrategyState } from "./state/types";
import { ActivityLog } from "./views/activity-log";
import { BalancesTable } from "./views/balances-table";
import { LatestResult } from "./views/latest-result";
import { LiquidityChart } from "./views/liquidity-chart";
import { PoolSummary } from "./views/pool-summary";
import { StrategyCard } from "./views/strategy-card";

const TABS = [
  { id: "pool", label: "Pool" },
  { id: "strategy", label: "Strategy" },
  { id: "liquidity", label: "Liquidity" },
  { id: "rebalance", label: "Rebalance" },
  { id: "market", label: "Market" },
  { id: "trade", label: "Trade" },
  { id: "guards", label: "Guards" },
] as const;

type TabId = (typeof TABS)[number]["id"];

const START_COMMANDS = "anvil\nnpm --prefix ui run deploy\nnpm --prefix ui run dev";

export function App(): ReactNode {
  const chain = useChain();
  const { snapshot } = chain;

  if (chain.status === "unreachable") {
    return (
      <Shell>
        <div className="banner" data-tone="critical" role="alert">
          <h2>Cannot reach the local chain at {RPC_URL}</h2>
          <p>{chain.problem}</p>
          <p>Start Anvil and deploy, from the repository root:</p>
          <pre>{START_COMMANDS}</pre>
          <div>
            <button type="button" className="button-primary" onClick={chain.reconnect}>
              Try again
            </button>
          </div>
        </div>
      </Shell>
    );
  }
  if (chain.status === "not-deployed") {
    return (
      <Shell>
        <div className="banner" role="alert">
          <h2>The chain is running, but Charter is not deployed on it</h2>
          <p>Anvil forgets everything when it restarts. Deploy again, then reload this page:</p>
          <pre>npm --prefix ui run deploy</pre>
          <div>
            <button type="button" className="button-primary" onClick={chain.reconnect}>
              Check again
            </button>
          </div>
        </div>
      </Shell>
    );
  }
  if (!snapshot) {
    return (
      <Shell>
        <div className="skeleton" aria-label="Connecting to the local chain" role="status" />
      </Shell>
    );
  }
  return <Console snapshot={snapshot} />;
}

function Shell({ children }: { children: ReactNode }): ReactNode {
  return (
    <main className="app">
      <header className="app-header">
        <h1>Charter test console</h1>
      </header>
      {children}
    </main>
  );
}

function Console({ snapshot }: { snapshot: Snapshot }): ReactNode {
  const chain = useChain();
  const [poolId, setPoolId] = useState<Hex | null>(null);
  const [strategyId, setStrategyId] = useState<bigint | null>(null);
  const [tab, setTab] = useState<TabId>("pool");

  // Selections fall back to the first of each, so a newly created pool or strategy is shown at once.
  const pool = snapshot.pools.find((candidate) => candidate.id === poolId) ?? snapshot.pools[0] ?? null;
  const strategies = pool ? snapshot.strategies.filter((candidate) => candidate.poolId === pool.id) : [];
  const strategy = strategies.find((candidate) => candidate.id === strategyId) ?? strategies[0] ?? null;
  const beforePool = pool ? chain.before?.pools.find((candidate) => candidate.id === pool.id) : undefined;
  const beforeStrategies = pool
    ? (chain.before?.strategies.filter((candidate) => candidate.poolId === pool.id) ?? [])
    : [];

  return (
    <main className="app">
      <header className="app-header">
        <div>
          <h1>Charter test console</h1>
          <p className="muted">
            Local Anvil chain only. Unaudited contracts and a test harness vault: rebalances skip the charter checks
            until <code>execute</code> exists.
          </p>
        </div>
        <div className="app-header-meta">
          <span>Block {String(snapshot.blockNumber)}</span>
          <span>
            Chain time {new Date(snapshot.timestamp * 1_000).toISOString().replace("T", " ").slice(0, 19)} UTC
          </span>
          <label className="row">
            Acting as
            <select
              style={{ width: "auto" }}
              value={chain.actorIndex}
              onChange={(event) => {
                chain.selectActor(Number(event.target.value));
              }}
            >
              {snapshot.actors.map((actor, index) => (
                <option key={actor.address} value={index}>
                  {actor.label}
                </option>
              ))}
            </select>
          </label>
          {snapshot.pools.length > 1 && pool ? (
            <label className="row">
              Pool
              <select
                style={{ width: "auto" }}
                value={pool.id}
                onChange={(event) => {
                  setPoolId(snapshot.pools.find((candidate) => candidate.id === event.target.value)?.id ?? null);
                }}
              >
                {snapshot.pools.map((candidate) => (
                  <option key={candidate.id} value={candidate.id}>
                    {poolLabel(candidate)}
                  </option>
                ))}
              </select>
            </label>
          ) : null}
        </div>
      </header>

      <div className="layout">
        <div className="column column-pinned">
          <section className="card" aria-label="Actions">
            <div className="card-header">
              <h2>Actions</h2>
              <span className="busy-note" role="status">
                {chain.busy ? `Sending: ${chain.busy}…` : ""}
              </span>
            </div>
            <div className="tabs" role="tablist" aria-label="Action groups">
              {TABS.map((entry) => (
                <button
                  key={entry.id}
                  type="button"
                  role="tab"
                  className="tab"
                  id={`tab-${entry.id}`}
                  aria-selected={tab === entry.id}
                  aria-controls="action-panel"
                  onClick={() => {
                    setTab(entry.id);
                  }}
                >
                  {entry.label}
                </button>
              ))}
            </div>
            <div role="tabpanel" id="action-panel" aria-labelledby={`tab-${tab}`}>
              <ActionPanel tab={tab} pool={pool} strategy={strategy} />
            </div>
          </section>

          <section className="card" aria-label="Latest result">
            <h2>Latest result</h2>
            <LatestResult entry={chain.log[0]} />
          </section>
        </div>

        <div className="column">
          {pool ? (
            <section className="card" aria-label="Pool">
              <div className="card-header">
                <h2>Pool {poolLabel(pool)}</h2>
              </div>
              <PoolSummary pool={pool} now={snapshot.timestamp} />
              <LiquidityChart
                pool={pool}
                strategies={strategies}
                before={beforePool ? { pool: beforePool, strategies: beforeStrategies } : null}
              />
            </section>
          ) : (
            <section className="card" aria-label="Getting started">
              <h2>No pool yet</h2>
              <p className="muted">
                Create one in the Pool tab, or let the console build a working setup step by step: a first oracle price,
                a pool, a strategy, a first deposit and one range. Each step is sent by the actor who would send it, and
                appears in the log below.
              </p>
              <div>
                <button
                  type="button"
                  className="button-primary"
                  disabled={chain.busy !== null}
                  onClick={() => {
                    void quickStart(snapshot, chain.run);
                  }}
                >
                  Build a working setup
                </button>
              </div>
            </section>
          )}

          {pool && strategies.length === 0 ? (
            <p className="empty">No strategy on this pool yet. Create one in the Strategy tab.</p>
          ) : null}
          {pool
            ? strategies.map((entry) => (
                <StrategyCard
                  key={entry.id}
                  strategy={entry}
                  pool={pool}
                  actors={snapshot.actors}
                  before={chain.before?.strategies.find((candidate) => candidate.id === entry.id)}
                  selected={entry.id === strategy?.id}
                  onSelect={() => {
                    setStrategyId(entry.id);
                  }}
                />
              ))
            : null}

          <section className="card" aria-label="Wallet balances">
            <h2>Wallet balances</h2>
            <BalancesTable snapshot={snapshot} before={chain.before} actorIndex={chain.actorIndex} />
          </section>

          <section className="card" aria-label="Activity">
            <h2>Activity</h2>
            <ActivityLog entries={chain.log} />
          </section>
        </div>
      </div>
    </main>
  );
}

interface ActionPanelProps {
  tab: TabId;
  pool: PoolState | null;
  strategy: StrategyState | null;
}

/** Forms are keyed by what they act on, so switching pool or strategy starts them from fresh defaults. */
function ActionPanel({ tab, pool, strategy }: ActionPanelProps): ReactNode {
  const poolKey = pool?.id ?? "none";
  const strategyKey = `${poolKey}-${String(strategy?.id ?? "none")}`;
  switch (tab) {
    case "pool":
      return <PoolPanel />;
    case "strategy":
      return <StrategyPanel key={poolKey} pool={pool} />;
    case "liquidity":
      return <LiquidityPanel key={strategyKey} pool={pool} strategy={strategy} />;
    case "rebalance":
      return <RebalancePanel key={strategyKey} pool={pool} strategy={strategy} />;
    case "market":
      return <MarketPanel key={poolKey} pool={pool} />;
    case "trade":
      return <TradePanel key={poolKey} pool={pool} />;
    case "guards":
      return <GuardsPanel pool={pool} strategy={strategy} />;
  }
}
