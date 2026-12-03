import { useMemo, useState, useSyncExternalStore, type ReactNode } from "react";

import { RPC_URL } from "../chain/clients";
import { formatAmount, shortAddress } from "../chain/units";
import { useChain } from "../state/chain-context";
import type { Snapshot } from "../state/types";
import type { TickSpan } from "../views/liquidity-chart";

import type { SignedDirective } from "./directive";
import { LocalChain } from "./local/local-chain";
import { parseRows, presetRows, type RangeRow } from "./ranges";
import { CurateScreen } from "./screens/curate-screen";
import { DepositScreen } from "./screens/deposit-screen";
import { TradeScreen } from "./screens/trade-screen";
import { ActivityFeed, LatestEffect } from "./views/activity";
import { PoolView } from "./views/pool-view";
import { StrategyView } from "./views/strategy-view";

const SCREENS = [
  { id: "deposit", label: "Deposit", who: "Depositors" },
  { id: "curate", label: "Curate", who: "Curators" },
  { id: "trade", label: "Trade", who: "Traders" },
] as const;

type ScreenId = (typeof SCREENS)[number]["id"];

const START_COMMANDS = "anvil\nnpm --prefix ui run deploy\nnpm --prefix ui run dev";
const NO_SPANS: readonly TickSpan[] = [];
const NO_ROWS: readonly RangeRow[] = [];

export function App(): ReactNode {
  const chain = useChain();
  const { snapshot } = chain;

  if (chain.status === "unreachable") {
    return (
      <Frame>
        <div className="banner" data-tone="critical" role="alert">
          <h2>No chain at {RPC_URL}</h2>
          <p>{chain.problem}</p>
          <p>Start Anvil and deploy Charter to it, from the repository root:</p>
          <pre>{START_COMMANDS}</pre>
          <div>
            <button type="button" className="button-primary" onClick={chain.reconnect}>
              Try again
            </button>
          </div>
        </div>
      </Frame>
    );
  }
  if (chain.status === "not-deployed") {
    return (
      <Frame>
        <div className="banner" role="alert">
          <h2>Charter is not deployed on this chain</h2>
          <p>Anvil forgets everything when it restarts. Deploy again, then reload this page:</p>
          <pre>npm --prefix ui run deploy</pre>
          <div>
            <button type="button" className="button-primary" onClick={chain.reconnect}>
              Check again
            </button>
          </div>
        </div>
      </Frame>
    );
  }
  if (!snapshot) {
    return (
      <Frame>
        <div className="skeleton" aria-label="Connecting to the chain" role="status" />
      </Frame>
    );
  }
  return <Workspace snapshot={snapshot} />;
}

function Brand(): ReactNode {
  return (
    <span className="brand">
      <span className="brand-mark" aria-hidden="true" />
      Charter <span className="brand-light">Finance</span>
    </span>
  );
}

function Frame({ children }: { children: ReactNode }): ReactNode {
  return (
    <div className="shell">
      <header className="topbar">
        <Brand />
      </header>
      {children}
    </div>
  );
}

function subscribeToHash(notify: () => void): () => void {
  window.addEventListener("hashchange", notify);
  return () => {
    window.removeEventListener("hashchange", notify);
  };
}

/** The screen named in the address bar, so a screen can be linked to and survives a reload. */
function useScreen(): ScreenId {
  const hash = useSyncExternalStore(subscribeToHash, () => window.location.hash);
  return SCREENS.find((screen) => `#${screen.id}` === hash)?.id ?? "deposit";
}

function Workspace({ snapshot }: { snapshot: Snapshot }): ReactNode {
  const chain = useChain();
  const screen = useScreen();
  const [strategyId, setStrategyId] = useState<bigint | null>(null);
  const [draft, setDraft] = useState<{ strategyId: bigint; rows: readonly RangeRow[] } | null>(null);
  const [signed, setSigned] = useState<readonly SignedDirective[]>([]);

  // Selections fall back to the first of each, so a newly created pool or strategy is shown at once.
  const pool = snapshot.pools[0] ?? null;
  const strategies = useMemo(
    () => (pool ? snapshot.strategies.filter((candidate) => candidate.poolId === pool.id) : []),
    [pool, snapshot.strategies],
  );
  const strategy = strategies.find((candidate) => candidate.id === strategyId) ?? strategies[0] ?? null;
  const actor = snapshot.actors[chain.actorIndex];

  // Until the curator edits them, the proposed ranges follow the oracle price.
  const rows = useMemo(() => {
    if (!pool || !strategy) return NO_ROWS;
    if (draft && draft.strategyId === strategy.id) return draft.rows;
    return presetRows("tight", pool, strategy.charter);
  }, [draft, pool, strategy]);
  const proposed = useMemo(() => {
    if (screen !== "curate" || !pool || !strategy || strategy.supply === 0n) return NO_SPANS;
    return parseRows(rows, pool).ranges ?? NO_SPANS;
  }, [screen, pool, strategy, rows]);

  const before = useMemo(() => {
    const earlier = chain.before;
    const earlierPool = pool ? earlier?.pools.find((candidate) => candidate.id === pool.id) : undefined;
    if (!earlier || !earlierPool) return null;
    return {
      pool: earlierPool,
      strategies: earlier.strategies.filter((candidate) => candidate.poolId === earlierPool.id),
    };
  }, [chain.before, pool]);

  return (
    <>
      <div className="shell">
        <header className="topbar">
          <Brand />
          <nav className="nav" aria-label="Screens">
            {SCREENS.map((entry) => (
              <a
                key={entry.id}
                className="nav-link"
                href={`#${entry.id}`}
                aria-current={screen === entry.id ? "page" : undefined}
              >
                {entry.label}
                <small>{entry.who}</small>
              </a>
            ))}
          </nav>
          <div className="account">
            {actor ? (
              <span className="account-balances">
                {snapshot.tokens.map((token, index) => (
                  <span key={token.address}>
                    {formatAmount(actor.balances[index] ?? 0n, token.decimals, 2)} {token.symbol}
                  </span>
                ))}
              </span>
            ) : null}
            <label className="row">
              <span className="label">Connected</span>
              <select
                value={chain.actorIndex}
                onChange={(event) => {
                  chain.selectActor(Number(event.target.value));
                }}
              >
                {snapshot.actors.map((entry, index) => (
                  <option key={entry.address} value={index}>
                    {entry.label} · {shortAddress(entry.address)}
                  </option>
                ))}
              </select>
            </label>
          </div>
        </header>

        {pool ? (
          <main className="workspace">
            <div className="pane pane-actions">
              {screen === "deposit" ? (
                <DepositScreen pool={pool} strategies={strategies} strategy={strategy} onSelect={setStrategyId} />
              ) : null}
              {screen === "curate" ? (
                <CurateScreen
                  pool={pool}
                  strategy={strategy}
                  rows={rows}
                  onRows={(next) => {
                    if (strategy) setDraft({ strategyId: strategy.id, rows: next });
                  }}
                  signed={signed}
                  onSigned={(entry) => {
                    setSigned((current) => [
                      ...current,
                      { ...entry, key: current.reduce((highest, other) => Math.max(highest, other.key), 0) + 1 },
                    ]);
                  }}
                  onDiscard={(key) => {
                    setSigned((current) => current.filter((entry) => entry.key !== key));
                  }}
                />
              ) : null}
              {screen === "trade" ? <TradeScreen pool={pool} /> : null}
              <p className="busy-note" role="status">
                {chain.busy ? `Sending: ${chain.busy}…` : ""}
              </p>
              <LatestEffect entry={chain.log[0]} />
            </div>

            <div className="pane">
              <PoolView
                pool={pool}
                strategies={strategies}
                selected={strategy}
                before={before}
                now={snapshot.timestamp}
                proposed={proposed}
              />
              {strategy ? (
                <StrategyView
                  pool={pool}
                  strategies={strategies}
                  strategy={strategy}
                  before={chain.before?.strategies.find((candidate) => candidate.id === strategy.id)}
                  actors={snapshot.actors}
                  now={snapshot.timestamp}
                  onSelect={setStrategyId}
                />
              ) : (
                <p className="empty">
                  No strategy on this pool yet. A curator opens one, under a charter, on the Curate screen.
                </p>
              )}
              <ActivityFeed entries={chain.log} />
            </div>
          </main>
        ) : (
          <main className="pane">
            <section className="card" aria-label="Getting started">
              <h2>No Charter pool on this chain yet</h2>
              <p className="muted">
                Create one in the bar at the bottom of the page. It posts a first oracle price and calls{" "}
                <code>createPool</code> on the Charter hook, which fixes the pool's oracle, fee policy, capacity
                schedule and bounty limit for good. Curators can then open strategies on it.
              </p>
            </section>
            <LatestEffect entry={chain.log[0]} />
          </main>
        )}

        <p className="footnote">
          Unaudited software on a local test chain. Test tokens, a replay oracle and a test fee policy stand in for the
          real ones. Nothing here is an offer or advice.
        </p>
      </div>
      <LocalChain snapshot={snapshot} pool={pool} strategy={strategy} />
    </>
  );
}
