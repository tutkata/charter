import { useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { parseAmount, parseInteger } from "../chain/units";
import { useChain } from "../state/chain-context";
import { strategyLabel } from "../state/labels";
import type { PoolState, StrategyState } from "../state/types";

import { rebalance, type RangeInput } from "./calls";
import { PRESET_HALF_WIDTH, rangeAround } from "./defaults";

interface RebalancePanelProps {
  pool: PoolState | null;
  strategy: StrategyState | null;
}

interface RangeDraft {
  tickLower: string;
  tickUpper: string;
  share0: string;
  share1: string;
}

/** The vault's own cap on ranges per strategy (CharterVault.MAX_RANGES). */
const MAX_RANGES = 4;
/** v4's tick bounds (TickMath.MIN_TICK and MAX_TICK). */
const TICK_LIMIT = 887_272;
const PERCENT_DECIMALS = 2;
const FULL_PERCENT = 10_000n;

/** Moves the selected strategy's whole inventory into new ranges, by budget. Nothing is swapped. */
export function RebalancePanel({ pool, strategy }: RebalancePanelProps): ReactNode {
  if (!pool || !strategy) return <p className="empty">Create a strategy first, then select it.</p>;
  return <RebalanceForm pool={pool} strategy={strategy} />;
}

function RebalanceForm({ pool, strategy }: { pool: PoolState; strategy: StrategyState }): ReactNode {
  const { run } = useChain();
  const spacing = pool.key.tickSpacing;
  const [ranges, setRanges] = useState<RangeDraft[]>(() => [
    draftOf(rangeAround(pool.tick, spacing, PRESET_HALF_WIDTH)),
  ]);
  const [error, setError] = useState<string | null>(null);

  const update = (index: number, field: keyof RangeDraft, value: string): void => {
    setRanges((current) =>
      current.map((range, position) => (position === index ? { ...range, [field]: value } : range)),
    );
  };

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const parsed = ranges.map(rangeOf);
    if (parsed.some((range) => range === null)) {
      setError("Each range needs whole-number ticks and budgets from 0 to 100%.");
      return;
    }
    setError(null);
    void run({
      title:
        parsed.length === 0
          ? `Pull ${strategyLabel(strategy)} back to idle`
          : `Rebalance ${strategyLabel(strategy)} into ${String(parsed.length)} ${parsed.length === 1 ? "range" : "ranges"}`,
      calls: [
        rebalance(
          strategy.id,
          parsed.filter((range) => range !== null),
        ),
      ],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <p className="muted">
        Sent through the test harness: <code>execute</code> is not built yet, so the charter is not checked and anyone
        may call this. Ticks must be multiples of {spacing}; the pool is at tick {pool.tick}.
      </p>
      <div className="row">
        <button
          type="button"
          className="button-small"
          onClick={() => {
            setRanges([draftOf(rangeAround(pool.tick, spacing, PRESET_HALF_WIDTH))]);
          }}
        >
          One range around the pool price
        </button>
        {pool.reference ? (
          <button
            type="button"
            className="button-small"
            onClick={() => {
              if (pool.reference) setRanges([draftOf(rangeAround(pool.reference.tick, spacing, PRESET_HALF_WIDTH))]);
            }}
          >
            One range around the reference
          </button>
        ) : null}
        <button
          type="button"
          className="button-small"
          onClick={() => {
            setRanges([]);
          }}
        >
          No ranges (all idle)
        </button>
      </div>

      {ranges.length === 0 ? (
        <p className="empty">No ranges: every position is removed and the tokens stay idle.</p>
      ) : null}
      {ranges.map((range, index) => (
        <div className="range-row" key={index}>
          <Field label="Lower tick">
            <input
              inputMode="numeric"
              value={range.tickLower}
              onChange={(event) => {
                update(index, "tickLower", event.target.value);
              }}
            />
          </Field>
          <Field label="Upper tick">
            <input
              inputMode="numeric"
              value={range.tickUpper}
              onChange={(event) => {
                update(index, "tickUpper", event.target.value);
              }}
            />
          </Field>
          <Field label={`${pool.token0.symbol} %`}>
            <input
              inputMode="decimal"
              value={range.share0}
              onChange={(event) => {
                update(index, "share0", event.target.value);
              }}
            />
          </Field>
          <Field label={`${pool.token1.symbol} %`}>
            <input
              inputMode="decimal"
              value={range.share1}
              onChange={(event) => {
                update(index, "share1", event.target.value);
              }}
            />
          </Field>
          <button
            type="button"
            className="button-small"
            aria-label={`Remove range ${String(index + 1)}`}
            onClick={() => {
              setRanges((current) => current.filter((_, position) => position !== index));
            }}
          >
            Remove
          </button>
        </div>
      ))}

      <div className="row">
        <button
          type="button"
          className="button-small"
          disabled={ranges.length >= MAX_RANGES}
          onClick={() => {
            setRanges((current) => [...current, { tickLower: "", tickUpper: "", share0: "0", share1: "0" }]);
          }}
        >
          Add range
        </button>
      </div>
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <SubmitButton>Rebalance</SubmitButton>
    </form>
  );
}

function draftOf(range: RangeInput): RangeDraft {
  return {
    tickLower: String(range.tickLower),
    tickUpper: String(range.tickUpper),
    share0: String(range.share0Bps / 100),
    share1: String(range.share1Bps / 100),
  };
}

/** Null if the draft is not well formed. Alignment and ordering are left to the contracts to refuse. */
function rangeOf(draft: RangeDraft): RangeInput | null {
  const tickLower = parseInteger(draft.tickLower, -TICK_LIMIT, TICK_LIMIT);
  const tickUpper = parseInteger(draft.tickUpper, -TICK_LIMIT, TICK_LIMIT);
  // A percentage with two decimals, read as raw units, is already in basis points.
  const share0 = parseAmount(draft.share0, PERCENT_DECIMALS);
  const share1 = parseAmount(draft.share1, PERCENT_DECIMALS);
  if (tickLower === null || tickUpper === null || share0 === null || share1 === null) return null;
  if (share0 > FULL_PERCENT || share1 > FULL_PERCENT) return null;
  return { tickLower, tickUpper, share0Bps: Number(share0), share1Bps: Number(share1) };
}
