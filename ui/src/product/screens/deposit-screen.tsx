import { useEffect, useState, type ReactNode, type SubmitEvent } from "react";
import type { Address } from "viem";

import { deposit } from "../../actions/calls";
import { Chip } from "../../components/chip";
import { Field } from "../../components/field";
import { SubmitButton } from "../../components/submit-button";
import { publicClient } from "../../chain/clients";
import { describeFailure } from "../../chain/errors";
import { BPS, SHARE_DECIMALS, formatAmount, parseAmount } from "../../chain/units";
import { vaultAbi } from "../../generated/abis";
import { deployment } from "../../generated/deployment";
import { useChain } from "../../state/chain-context";
import { quoteToken } from "../../state/labels";
import type { ActorState, PoolState, StrategyState, TokenInfo } from "../../state/types";
import { seriesColor } from "../../views/series";
import { withdrawAtLeast } from "../calls";
import { explainFailure } from "../explain";
import { formatBps, formatRatioChange, formatShareOf, labelOf, walletBalance } from "../format";

interface DepositScreenProps {
  pool: PoolState;
  /** Strategies on this pool, in id order. */
  strategies: readonly StrategyState[];
  strategy: StrategyState | null;
  onSelect: (id: bigint) => void;
}

/** What the vault says a deposit or a withdrawal would move, for the share amount it was asked about. */
type Quote =
  | { kind: "none" }
  | { kind: "loading" }
  | { kind: "quoted"; shares: bigint; amount0: bigint; amount1: bigint }
  | { kind: "refused"; reason: string };

type Mode = "deposit" | "withdraw";

/** Room left above a deposit's quote and below a withdrawal's, in basis points, for a trade that lands first. */
const MARGIN_BPS = 50n;
const WITHDRAW_PRESETS = [25n, 50n, 100n];

/** The depositor's screen: choose a curator's strategy, put tokens in, take them out. */
export function DepositScreen({ pool, strategies, strategy, onSelect }: DepositScreenProps): ReactNode {
  const { snapshot, actorIndex } = useChain();
  const [mode, setMode] = useState<Mode>("deposit");
  const actor = snapshot?.actors[actorIndex];
  if (!snapshot || !actor) return null;

  return (
    <>
      <section className="card" aria-label="Strategies">
        <div className="card-header">
          <h2>Strategies</h2>
          <span className="label">Pick a curator</span>
        </div>
        {strategies.length === 0 ? (
          <p className="empty">No strategy on this pool yet. A curator opens one on the Curate screen.</p>
        ) : (
          <ul className="strategy-list">
            {strategies.map((entry) => (
              <li key={entry.id}>
                <StrategyRow
                  strategy={entry}
                  pool={pool}
                  actors={snapshot.actors}
                  held={entry.holdings[actorIndex] ?? 0n}
                  selected={entry.id === strategy?.id}
                  onSelect={onSelect}
                />
              </li>
            ))}
          </ul>
        )}
      </section>

      {strategy ? (
        <section className="card" aria-label={`Your position in ${strategy.name}`}>
          <div className="card-header">
            <h2>Your position in {strategy.name}</h2>
            <span className="label">{actor.label}</span>
          </div>
          <Position pool={pool} strategy={strategy} held={strategy.holdings[actorIndex] ?? 0n} />
          {strategy.supply === 0n ? (
            <p className="empty">
              This strategy has had no first deposit. Its creator or its curator makes it; deposits open after that.
            </p>
          ) : (
            <>
              <div className="tabs" role="tablist" aria-label="Deposit or withdraw">
                {(["deposit", "withdraw"] as const).map((entry) => (
                  <button
                    key={entry}
                    type="button"
                    role="tab"
                    className="tab"
                    aria-selected={mode === entry}
                    onClick={() => {
                      setMode(entry);
                    }}
                  >
                    {entry === "deposit" ? "Deposit" : "Withdraw"}
                  </button>
                ))}
              </div>
              {mode === "deposit" ? (
                <DepositForm key={String(strategy.id)} pool={pool} strategy={strategy} actor={actor} />
              ) : (
                <WithdrawForm
                  key={String(strategy.id)}
                  pool={pool}
                  strategy={strategy}
                  actor={actor}
                  held={strategy.holdings[actorIndex] ?? 0n}
                />
              )}
            </>
          )}
        </section>
      ) : null}
    </>
  );
}

interface StrategyRowProps {
  strategy: StrategyState;
  pool: PoolState;
  actors: readonly ActorState[];
  held: bigint;
  selected: boolean;
  onSelect: (id: bigint) => void;
}

/** One strategy as a depositor weighs it: who runs it, its record against holding, its fee and its room. */
function StrategyRow({ strategy, pool, actors, held, selected, onSelect }: StrategyRowProps): ReactNode {
  const quote = quoteToken(pool);
  const seeded = strategy.supply > 0n;
  return (
    <button
      type="button"
      className="strategy-row"
      aria-pressed={selected}
      onClick={() => {
        onSelect(strategy.id);
      }}
    >
      <span className="strategy-row-head">
        <span className="row">
          <span className="swatch" style={{ background: seriesColor(strategy.id) }} />
          <strong>{strategy.name}</strong>
          <span className="muted">by {labelOf(strategy.curator, actors)}</span>
        </span>
        <span className="row">
          {strategy.safeMode ? <Chip tone="critical">Safe mode</Chip> : null}
          {seeded ? <Chip>Tier {strategy.tier}</Chip> : <Chip tone="warning">Not open yet</Chip>}
        </span>
      </span>
      <span className="strategy-row-stats">
        <span>
          <span className="tile-label">Against holding</span>
          <strong>{seeded ? formatRatioChange(strategy.excessIndex) : "–"}</strong>
        </span>
        <span>
          <span className="tile-label">Value</span>
          <strong>
            {strategy.nav.ok ? `${formatAmount(strategy.nav.value, quote.decimals, 0)} ${quote.symbol}` : "–"}
          </strong>
        </span>
        <span>
          <span className="tile-label">Performance fee</span>
          <strong>{formatBps(strategy.charter.performanceFeeBps)}</strong>
        </span>
        <span>
          <span className="tile-label">Your shares</span>
          <strong>{formatAmount(held, SHARE_DECIMALS)}</strong>
        </span>
      </span>
    </button>
  );
}

/** What the connected account holds: shares, their value at the oracle price, and the tokens behind them. */
function Position({ pool, strategy, held }: { pool: PoolState; strategy: StrategyState; held: bigint }): ReactNode {
  const quote = quoteToken(pool);
  const supply = strategy.supply;
  const value = strategy.nav.ok && supply > 0n ? (strategy.nav.value * held) / supply : null;
  const part0 = supply > 0n ? (strategy.total0 * held) / supply : 0n;
  const part1 = supply > 0n ? (strategy.total1 * held) / supply : 0n;
  return (
    <div className="tiles">
      <div className="tile">
        <span className="tile-label">Shares</span>
        <span className="tile-value">{formatAmount(held, SHARE_DECIMALS)}</span>
        <span className="tile-note">
          {strategy.symbol}, {formatShareOf(held, supply)} of the supply
        </span>
      </div>
      <div className="tile">
        <span className="tile-label">Worth</span>
        <span className="tile-value">{value === null ? "–" : formatAmount(value, quote.decimals, 2)}</span>
        <span className="tile-note">
          {strategy.nav.ok ? `${quote.symbol}, at the oracle price` : "The vault cannot value it right now"}
        </span>
      </div>
      <div className="tile">
        <span className="tile-label">Redeemable for</span>
        <span className="tile-value tile-value-small">
          {formatAmount(part0, pool.token0.decimals)} {pool.token0.symbol}
          <br />
          {formatAmount(part1, pool.token1.decimals)} {pool.token1.symbol}
        </span>
        <span className="tile-note">In kind, at the pool price, before uncollected fees</span>
      </div>
    </div>
  );
}

interface FormProps {
  pool: PoolState;
  strategy: StrategyState;
  actor: ActorState;
}

/** Deposits a value named in the quote token. The vault takes both tokens, in the strategy's own mix. */
function DepositForm({ pool, strategy, actor }: FormProps): ReactNode {
  const { snapshot, run } = useChain();
  const quote = quoteToken(pool);
  const [valueText, setValueText] = useState("");
  const [quoted, setQuoted] = useState<Quote>({ kind: "none" });
  const blockNumber = snapshot?.blockNumber;

  const value = parseAmount(valueText, quote.decimals);
  const nav = strategy.nav.ok ? strategy.nav.value : null;
  // Shares are priced at the oracle value of the strategy; the vault then names the exact tokens.
  const shares = value !== null && value > 0n && nav !== null && nav > 0n ? (value * strategy.supply) / nav : null;

  // The quote is a view call, so it is fetched, and fetched again whenever the chain or the input moves.
  useEffect(() => {
    if (shares === null || shares === 0n) return undefined;
    let current = true;
    publicClient
      .readContract({
        address: deployment.vault,
        abi: vaultAbi,
        functionName: "previewDeposit",
        args: [strategy.id, shares],
      })
      .then(([amount0, amount1]) => {
        if (current) setQuoted({ kind: "quoted", shares, amount0, amount1 });
      })
      .catch((error: unknown) => {
        if (current) setQuoted({ kind: "refused", reason: describeFailure(error) });
      });
    return () => {
      current = false;
    };
  }, [strategy.id, shares, blockNumber]);

  const shown = quoteFor(shares, quoted);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (shown.kind !== "quoted") return;
    void run({
      title: `Deposit about ${valueText} ${quote.symbol} into ${strategy.name}`,
      calls: [deposit(strategy.id, shown.shares, withMargin(shown.amount0), withMargin(shown.amount1), actor.address)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      {strategy.safeMode ? (
        <p className="notice" data-tone="critical">
          This strategy is in safe mode, so the vault refuses deposits. Withdrawals stay open.
        </p>
      ) : null}
      {nav === null ? (
        <p className="notice" data-tone="warning">
          Deposits are paused: the vault cannot value the strategy without a usable oracle price. Withdrawals stay open.
        </p>
      ) : null}
      <Field
        label={`Amount to deposit, in ${quote.symbol} of value`}
        hint={`You pay it as both tokens, in the strategy's current mix. Wallet: ${walletLine(pool, actor, snapshot?.tokens ?? [])}`}
      >
        <input
          inputMode="decimal"
          placeholder="0.00"
          value={valueText}
          onChange={(event) => {
            setValueText(event.target.value);
          }}
        />
      </Field>
      <QuoteLines pool={pool} strategy={strategy} quote={shown} verb="pay" empty="Enter an amount to see the quote." />
      <SubmitButton blocked={shown.kind !== "quoted"}>Deposit</SubmitButton>
    </form>
  );
}

/** Burns shares for the same fraction of everything the strategy holds. Nothing in Charter can pause it. */
function WithdrawForm({ pool, strategy, actor, held }: FormProps & { held: bigint }): ReactNode {
  const { snapshot, run } = useChain();
  const [sharesText, setSharesText] = useState("");
  const [quoted, setQuoted] = useState<Quote>({ kind: "none" });
  const blockNumber = snapshot?.blockNumber;
  const parsed = parseAmount(sharesText, SHARE_DECIMALS);
  const shares = parsed !== null && parsed > 0n ? parsed : null;
  const account: Address = actor.address;

  // A dry run of the withdrawal itself: the vault's own answer for what these shares pay out now.
  useEffect(() => {
    if (shares === null) return undefined;
    let current = true;
    publicClient
      .simulateContract({
        account,
        address: deployment.vault,
        abi: vaultAbi,
        functionName: "withdraw",
        args: [strategy.id, shares, 0n, 0n, account],
      })
      .then(({ result }) => {
        if (current) setQuoted({ kind: "quoted", shares, amount0: result[0], amount1: result[1] });
      })
      .catch((error: unknown) => {
        if (current) setQuoted({ kind: "refused", reason: describeFailure(error) });
      });
    return () => {
      current = false;
    };
  }, [strategy.id, shares, account, blockNumber]);

  const shown = quoteFor(shares, quoted);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (shown.kind !== "quoted") return;
    void run({
      title: `Withdraw ${formatAmount(shown.shares, SHARE_DECIMALS, 6)} ${strategy.symbol} shares from ${strategy.name}`,
      calls: [
        withdrawAtLeast({
          id: strategy.id,
          shares: shown.shares,
          amount0Min: lessMargin(shown.amount0),
          amount1Min: lessMargin(shown.amount1),
          recipient: account,
        }),
      ],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <p className="notice">
        A withdrawal reads no oracle and has no pause. Safe mode, a stale price or a closed market cannot block it.
      </p>
      <Field
        label={`Shares to redeem (${strategy.symbol})`}
        hint={`You hold ${formatAmount(held, SHARE_DECIMALS, 6)}.`}
      >
        <input
          inputMode="decimal"
          placeholder="0.00"
          value={sharesText}
          onChange={(event) => {
            setSharesText(event.target.value);
          }}
        />
      </Field>
      <div className="row">
        {WITHDRAW_PRESETS.map((percent) => (
          <button
            key={percent}
            type="button"
            className="button-small"
            disabled={held === 0n}
            onClick={() => {
              setSharesText(formatAmount((held * percent) / 100n, SHARE_DECIMALS, SHARE_DECIMALS).replaceAll(",", ""));
            }}
          >
            {String(percent)}%
          </button>
        ))}
      </div>
      <QuoteLines
        pool={pool}
        strategy={strategy}
        quote={shown}
        verb="receive"
        empty="Enter a share amount to see what it redeems for."
      />
      <SubmitButton blocked={shown.kind !== "quoted"}>Withdraw</SubmitButton>
    </form>
  );
}

interface QuoteLinesProps {
  pool: PoolState;
  strategy: StrategyState;
  quote: Quote;
  verb: "pay" | "receive";
  empty: string;
}

function QuoteLines({ pool, strategy, quote, verb, empty }: QuoteLinesProps): ReactNode {
  if (quote.kind === "none") return <p className="muted">{empty}</p>;
  if (quote.kind === "loading") return <p className="muted">Asking the vault…</p>;
  if (quote.kind === "refused") {
    return (
      <p className="form-error" role="alert">
        <code>{quote.reason}</code> {explainFailure(quote.reason) ?? ""}
      </p>
    );
  }
  return (
    <dl className="quote" aria-live="polite">
      <div>
        <dt>You {verb}</dt>
        <dd>
          {formatAmount(quote.amount0, pool.token0.decimals, 6)} {pool.token0.symbol}
        </dd>
      </div>
      <div>
        <dt>and</dt>
        <dd>
          {formatAmount(quote.amount1, pool.token1.decimals, 6)} {pool.token1.symbol}
        </dd>
      </div>
      <div>
        <dt>{verb === "pay" ? "You receive" : "You burn"}</dt>
        <dd>
          {formatAmount(quote.shares, SHARE_DECIMALS, 6)} {strategy.symbol}
        </dd>
      </div>
      <div>
        <dt>Limit</dt>
        <dd>
          At most {formatBps(Number(MARGIN_BPS))} {verb === "pay" ? "more" : "less"} than this quote, or it reverts
        </dd>
      </div>
    </dl>
  );
}

/** A quote only counts for the share amount it was asked for. */
function quoteFor(shares: bigint | null, quoted: Quote): Quote {
  if (shares === null || shares === 0n) return { kind: "none" };
  if (quoted.kind === "none") return { kind: "loading" };
  if (quoted.kind === "quoted" && quoted.shares !== shares) return { kind: "loading" };
  return quoted;
}

/** The quote plus the margin, rounded up: the most a deposit may take. */
function withMargin(amount: bigint): bigint {
  return amount + (amount * MARGIN_BPS + BPS - 1n) / BPS;
}

/** The quote less the margin, rounded down: the least a withdrawal may pay. */
function lessMargin(amount: bigint): bigint {
  return amount - (amount * MARGIN_BPS + BPS - 1n) / BPS;
}

function walletLine(pool: PoolState, actor: ActorState, tokens: readonly TokenInfo[]): string {
  return [pool.token0, pool.token1]
    .map((token) => `${formatAmount(walletBalance(actor, tokens, token.address), token.decimals, 2)} ${token.symbol}`)
    .join(" and ");
}
