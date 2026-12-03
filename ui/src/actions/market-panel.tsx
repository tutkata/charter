import { useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { formatPrice, parseAmount, parseInteger, priceFromSqrt, sqrtPriceFromPrice } from "../chain/units";
import { useChain } from "../state/chain-context";
import { baseToken, quoteToken, shapeOf } from "../state/labels";
import { MARKET_STATUSES, type PoolState } from "../state/types";

import { postReference, setMarketStatus, setPolicy } from "./calls";

const TIME_PRESETS = [
  { label: "+10 min", seconds: 600 },
  { label: "+1 hour", seconds: 3_600 },
  { label: "+2 hours", seconds: 7_200 },
  { label: "+1 day", seconds: 86_400 },
];
const OPEN_STATUS = "2";
/** A fee typed in percent with four decimals is, read as raw units, already in pips. */
const FEE_DECIMALS = 4;
/** v4's highest LP fee: 100% (LPFeeLibrary.MAX_LP_FEE). */
const MAX_FEE_PIPS = 1_000_000n;
const MAX_ADVANCE_SECONDS = 365 * 86_400;

/** Everything outside the vault that the contracts react to: the oracle, the fee policy and the clock. */
export function MarketPanel({ pool }: { pool: PoolState | null }): ReactNode {
  return (
    <div className="stack">
      {pool ? <OracleForm pool={pool} /> : <p className="empty">Create a pool to post prices and set its fee.</p>}
      {pool ? <PolicyForm pool={pool} /> : null}
      <TimeForm />
    </div>
  );
}

function OracleForm({ pool }: { pool: PoolState }): ReactNode {
  const { run, busy } = useChain();
  const shape = shapeOf(pool);
  const [price, setPrice] = useState(() =>
    // The grouping commas of the display format are not valid in an amount field.
    formatPrice(priceFromSqrt(pool.reference?.sqrtPriceX96 ?? pool.sqrtPriceX96, shape)).replaceAll(",", ""),
  );
  const [status, setStatus] = useState(OPEN_STATUS);
  const [error, setError] = useState<string | null>(null);
  const statusName = MARKET_STATUSES[Number(status)] ?? "Unknown";

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const sqrtPrice = sqrtPriceFromPrice(price, shape);
    if (sqrtPrice === null) {
      setError("Enter a price above zero.");
      return;
    }
    setError(null);
    void run({
      title: `Post reference price ${price}, market ${statusName.toLowerCase()}`,
      calls: [postReference(pool.id, sqrtPrice, Number(status))],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>Oracle reference</h3>
      <p className="muted">Only the relayer, the Deployer account, may post. Any other actor is refused.</p>
      <div className="field-grid">
        <Field label={`Price (${quoteToken(pool).symbol} per ${baseToken(pool).symbol})`}>
          <input
            inputMode="decimal"
            value={price}
            onChange={(event) => {
              setPrice(event.target.value);
            }}
          />
        </Field>
        <Field label="Market status">
          <select
            value={status}
            onChange={(event) => {
              setStatus(event.target.value);
            }}
          >
            {MARKET_STATUSES.map((name, value) => (
              <option key={name} value={value}>
                {name}
              </option>
            ))}
          </select>
        </Field>
      </div>
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <div className="row">
        <SubmitButton>Post price and status</SubmitButton>
        <button
          type="button"
          disabled={busy !== null}
          onClick={() => {
            void run({
              title: `Set market status to ${statusName.toLowerCase()}, price kept`,
              calls: [setMarketStatus(pool.id, Number(status))],
            });
          }}
        >
          Change status only
        </button>
      </div>
    </form>
  );
}

function PolicyForm({ pool }: { pool: PoolState }): ReactNode {
  const { run } = useChain();
  const policy = pool.policy;
  const [fee, setFee] = useState(() => (policy.kind === "unknown" ? "0.30" : (policy.fee / 10_000).toFixed(2)));
  const [halted, setHalted] = useState(policy.kind === "adjustable" && policy.halted);
  const [error, setError] = useState<string | null>(null);

  if (policy.kind !== "adjustable") {
    return (
      <div className="stack">
        <h3>Fee policy</h3>
        <p className="empty">This pool uses the static policy. Its fee is fixed and it never halts swaps.</p>
      </div>
    );
  }

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const pips = parseAmount(fee, FEE_DECIMALS);
    if (pips === null || pips > MAX_FEE_PIPS) {
      setError("Enter a fee between 0 and 100%.");
      return;
    }
    setError(null);
    void run({
      title: `Set the swap fee to ${fee}%${halted ? " and halt swaps" : ", swaps open"}`,
      calls: [setPolicy(pool.policyAddress, Number(pips), halted)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>Fee policy</h3>
      <p className="muted">
        The hook asks the policy on every swap. This test policy is shared by every pool created with it.
      </p>
      <Field label="Swap fee (%)">
        <input
          inputMode="decimal"
          value={fee}
          onChange={(event) => {
            setFee(event.target.value);
          }}
        />
      </Field>
      <label className="checkbox">
        <input
          type="checkbox"
          checked={halted}
          onChange={(event) => {
            setHalted(event.target.checked);
          }}
        />
        Halt swaps
      </label>
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <SubmitButton>Update policy</SubmitButton>
    </form>
  );
}

function TimeForm(): ReactNode {
  const { advanceTime, busy } = useChain();
  const [seconds, setSeconds] = useState("");
  const custom = parseInteger(seconds, 1, MAX_ADVANCE_SECONDS);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (custom !== null) void advanceTime(custom);
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>Chain time</h3>
      <p className="muted">
        Moves Anvil's clock forward. An open-market reference older than the pool's age limit goes stale.
      </p>
      <div className="row">
        {TIME_PRESETS.map((preset) => (
          <button
            key={preset.seconds}
            type="button"
            className="button-small"
            disabled={busy !== null}
            onClick={() => {
              void advanceTime(preset.seconds);
            }}
          >
            {preset.label}
          </button>
        ))}
      </div>
      <Field label="Custom (seconds)">
        <input
          inputMode="numeric"
          value={seconds}
          onChange={(event) => {
            setSeconds(event.target.value);
          }}
        />
      </Field>
      <SubmitButton blocked={custom === null} primary={false}>
        Advance
      </SubmitButton>
    </form>
  );
}
