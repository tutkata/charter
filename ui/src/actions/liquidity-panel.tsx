import { useEffect, useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { publicClient } from "../chain/clients";
import { describeFailure } from "../chain/errors";
import { BPS, SHARE_DECIMALS, formatAmount, parseAmount } from "../chain/units";
import { vaultAbi } from "../generated/abis";
import { deployment } from "../generated/deployment";
import { useChain } from "../state/chain-context";
import { strategyLabel } from "../state/labels";
import type { PoolState, StrategyState } from "../state/types";

import { deposit, seed, withdraw } from "./calls";

interface LiquidityPanelProps {
  pool: PoolState | null;
  strategy: StrategyState | null;
}

type Quote =
  | { kind: "none" }
  | { kind: "loading" }
  | { kind: "quoted"; shares: bigint; amount0: bigint; amount1: bigint }
  | { kind: "refused"; reason: string };

const WITHDRAW_PRESETS = [25n, 50n, 100n];
/** Margin a deposit leaves above its quote, in percent, unless changed. */
const DEFAULT_MARGIN = "0.5";
const PERCENT_DECIMALS = 2;

/** Money in and out of the selected strategy: the first deposit, later deposits with a quote, and withdrawals. */
export function LiquidityPanel({ pool, strategy }: LiquidityPanelProps): ReactNode {
  const { snapshot, actorIndex } = useChain();
  const actor = snapshot?.actors[actorIndex];
  if (!pool || !strategy || !actor) return <p className="empty">Create a strategy first, then select it.</p>;
  const seeded = strategy.supply > 0n;
  return (
    <div className="stack">
      <p className="muted">
        Acting on <strong>{strategyLabel(strategy)}</strong> as <strong>{actor.label}</strong>.
      </p>
      {seeded ? <DepositForm pool={pool} strategy={strategy} /> : <SeedForm pool={pool} strategy={strategy} />}
      {seeded ? <WithdrawForm strategy={strategy} held={strategy.holdings[actorIndex] ?? 0n} /> : null}
    </div>
  );
}

function SeedForm({ pool, strategy }: { pool: PoolState; strategy: StrategyState }): ReactNode {
  const { snapshot, actorIndex, run } = useChain();
  const [amount0, setAmount0] = useState("");
  const [amount1, setAmount1] = useState("");
  const [error, setError] = useState<string | null>(null);
  const actor = snapshot?.actors[actorIndex];

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const raw0 = parseAmount(amount0 || "0", pool.token0.decimals);
    const raw1 = parseAmount(amount1 || "0", pool.token1.decimals);
    if (!actor || raw0 === null || raw1 === null) {
      setError("Enter both amounts as plain numbers.");
      return;
    }
    setError(null);
    void run({
      title: `Seed ${strategyLabel(strategy)} with ${amount0 || "0"} ${pool.token0.symbol} and ${amount1 || "0"} ${pool.token1.symbol}`,
      calls: [seed(strategy.id, raw0, raw1, actor.address)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>First deposit</h3>
      <p className="muted">
        Any mix of the two tokens, worth at least one whole quote token. Only the account that created the strategy or
        its curator may make it. Shares are minted for its value at the oracle reference, and it starts as idle
        inventory.
      </p>
      <div className="field-grid">
        <Field label={`${pool.token0.symbol} amount`}>
          <input
            inputMode="decimal"
            value={amount0}
            onChange={(event) => {
              setAmount0(event.target.value);
            }}
          />
        </Field>
        <Field label={`${pool.token1.symbol} amount`}>
          <input
            inputMode="decimal"
            value={amount1}
            onChange={(event) => {
              setAmount1(event.target.value);
            }}
          />
        </Field>
      </div>
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <SubmitButton>Seed strategy</SubmitButton>
    </form>
  );
}

function DepositForm({ pool, strategy }: { pool: PoolState; strategy: StrategyState }): ReactNode {
  const { snapshot, actorIndex, run } = useChain();
  const [sharesText, setSharesText] = useState("");
  const [margin, setMargin] = useState(DEFAULT_MARGIN);
  const [quote, setQuote] = useState<Quote>({ kind: "none" });
  const actor = snapshot?.actors[actorIndex];
  const shares = parseAmount(sharesText, SHARE_DECIMALS);
  const marginBps = parseAmount(margin, PERCENT_DECIMALS);
  const blockNumber = snapshot?.blockNumber;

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
        if (current) setQuote({ kind: "quoted", shares, amount0, amount1 });
      })
      .catch((error: unknown) => {
        if (current) setQuote({ kind: "refused", reason: describeFailure(error) });
      });
    return () => {
      current = false;
    };
  }, [strategy.id, shares, blockNumber]);

  // A quote only counts for the share amount it was asked for.
  const shown: Quote =
    shares === null || shares === 0n
      ? { kind: "none" }
      : quote.kind === "quoted" && quote.shares !== shares
        ? { kind: "loading" }
        : quote;
  const ready = shown.kind === "quoted" && marginBps !== null && actor !== undefined;

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (shown.kind !== "quoted" || marginBps === null || !actor) return;
    void run({
      title: `Deposit for ${sharesText} ${strategy.symbol} shares`,
      calls: [
        deposit(
          strategy.id,
          shown.shares,
          withMargin(shown.amount0, marginBps),
          withMargin(shown.amount1, marginBps),
          actor.address,
        ),
      ],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>Deposit</h3>
      <p className="muted">
        Name the shares to mint. You pay the same fraction of every range and of both idle balances.
      </p>
      <div className="field-grid">
        <Field
          label={`Shares to mint (${strategy.symbol})`}
          hint={`Supply is ${formatAmount(strategy.supply, SHARE_DECIMALS)}.`}
        >
          <input
            inputMode="decimal"
            value={sharesText}
            onChange={(event) => {
              setSharesText(event.target.value);
            }}
          />
        </Field>
        <Field label="Margin above the quote (%)">
          <input
            inputMode="decimal"
            value={margin}
            onChange={(event) => {
              setMargin(event.target.value);
            }}
          />
        </Field>
      </div>
      <div className="muted" aria-live="polite">
        {shown.kind === "none" ? "Enter a share amount to see what it costs." : null}
        {shown.kind === "loading" ? "Asking the vault for a quote…" : null}
        {shown.kind === "refused" ? `The vault would not quote this: ${shown.reason}` : null}
        {shown.kind === "quoted" ? (
          <>
            Quote from <code>previewDeposit</code>:{" "}
            <strong>{formatAmount(shown.amount0, pool.token0.decimals, 6)}</strong> {pool.token0.symbol} and{" "}
            <strong>{formatAmount(shown.amount1, pool.token1.decimals, 6)}</strong> {pool.token1.symbol}.
          </>
        ) : null}
      </div>
      <SubmitButton blocked={!ready}>Deposit</SubmitButton>
    </form>
  );
}

function WithdrawForm({ strategy, held }: { strategy: StrategyState; held: bigint }): ReactNode {
  const { snapshot, actorIndex, run } = useChain();
  const [sharesText, setSharesText] = useState("");
  const actor = snapshot?.actors[actorIndex];
  const shares = parseAmount(sharesText, SHARE_DECIMALS);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (shares === null || shares === 0n || !actor) return;
    void run({
      title: `Withdraw ${sharesText} ${strategy.symbol} shares`,
      calls: [withdraw(strategy.id, shares, actor.address)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>Withdraw</h3>
      <p className="muted">
        Burns shares for the same fraction of everything, in kind. It reads no oracle and nothing can pause it.
      </p>
      <Field label={`Shares to burn (${strategy.symbol})`} hint={`You hold ${formatAmount(held, SHARE_DECIMALS, 18)}.`}>
        <input
          inputMode="decimal"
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
      <SubmitButton blocked={shares === null || shares === 0n}>Withdraw</SubmitButton>
    </form>
  );
}

/** The quote plus the margin, rounded up, as the most the deposit may take. */
function withMargin(amount: bigint, marginBps: bigint): bigint {
  return amount + (amount * marginBps + BPS - 1n) / BPS;
}
