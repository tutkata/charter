import { useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { formatAmount, parseAmount, parseInteger } from "../chain/units";
import { useChain } from "../state/chain-context";
import { quoteToken } from "../state/labels";
import type { CharterState, PoolState } from "../state/types";

import { createStrategy } from "./calls";
import { defaultCharter } from "./defaults";

/** Every charter term except the bounty, which is a token amount. All are whole numbers. */
export const CHARTER_FIELDS = [
  { key: "minWidth", label: "Narrowest range (ticks)" },
  { key: "maxWidth", label: "Widest range (ticks)" },
  { key: "maxDistance", label: "Farthest edge from reference (ticks)" },
  { key: "maxSpotDeviation", label: "Pool-to-reference tolerance (ticks)" },
  { key: "maxRanges", label: "Ranges per directive" },
  { key: "maxRebalancesPerEpoch", label: "Rebalances per epoch" },
  { key: "minRebalanceInterval", label: "Gap between rebalances (s)" },
  { key: "epochLength", label: "Epoch length (s)" },
  { key: "performanceFeeBps", label: "Performance fee (bps)" },
  { key: "maxDrawdownBps", label: "Drawdown limit (bps)" },
  { key: "safeWidth", label: "Safe-mode half-width (ticks)" },
  { key: "timelock", label: "Timelock (s)" },
] as const;

export type CharterKey = (typeof CHARTER_FIELDS)[number]["key"];
const CURATOR_INDEX = 3;
const MAX_UINT32 = 2 ** 32 - 1;

/** Opens a strategy on the selected pool, with its charter. */
export function StrategyPanel({ pool }: { pool: PoolState | null }): ReactNode {
  if (!pool) return <p className="empty">Create a pool first. A strategy lives on one pool.</p>;
  return <StrategyForm pool={pool} />;
}

function StrategyForm({ pool }: { pool: PoolState }): ReactNode {
  const { snapshot, run } = useChain();
  const quote = quoteToken(pool);
  const defaults = defaultCharter(pool.key.tickSpacing, quote.decimals);
  const [name, setName] = useState("Careful");
  const [symbol, setSymbol] = useState("CARE");
  const [curatorIndex, setCuratorIndex] = useState(CURATOR_INDEX);
  const [terms, setTerms] = useState<Record<CharterKey, string>>(() => termsOf(defaults));
  const [bounty, setBounty] = useState(formatAmount(defaults.executorBounty, quote.decimals));
  const [error, setError] = useState<string | null>(null);

  const actors = snapshot?.actors ?? [];
  const curator = actors[curatorIndex];

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const executorBounty = parseAmount(bounty, quote.decimals);
    const charter = charterOf(terms, executorBounty);
    if (!curator) {
      setError("Choose a curator.");
      return;
    }
    if (!name.trim() || !symbol.trim()) {
      setError("Give the share token a name and a symbol.");
      return;
    }
    if (!charter) {
      setError("Every charter term is a whole number, zero or more, and the bounty is an amount.");
      return;
    }
    setError(null);
    void run({
      title: `Create the strategy ${name} with ${curator.label} as curator`,
      calls: [createStrategy(pool.key, charter, curator.address, name.trim(), symbol.trim())],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <p className="muted">
        Anyone may open a strategy; whoever opens it, or its curator, makes its first deposit. The vault rejects a
        charter outside its hard limits.
      </p>
      <div className="field-grid">
        <Field label="Share token name">
          <input
            value={name}
            onChange={(event) => {
              setName(event.target.value);
            }}
          />
        </Field>
        <Field label="Symbol">
          <input
            value={symbol}
            onChange={(event) => {
              setSymbol(event.target.value);
            }}
          />
        </Field>
      </div>
      <Field label="Curator" hint="The address whose signature will authorise directives.">
        <select
          value={curatorIndex}
          onChange={(event) => {
            setCuratorIndex(Number(event.target.value));
          }}
        >
          {actors.map((actor, index) => (
            <option key={actor.address} value={index}>
              {actor.label}
            </option>
          ))}
        </select>
      </Field>
      <details>
        <summary>Charter terms</summary>
        <div className="field-grid" style={{ marginTop: "var(--space-3)" }}>
          {CHARTER_FIELDS.map((field) => (
            <Field key={field.key} label={field.label}>
              <input
                inputMode="numeric"
                value={terms[field.key]}
                onChange={(event) => {
                  setTerms((current) => ({ ...current, [field.key]: event.target.value }));
                }}
              />
            </Field>
          ))}
          <Field
            label={`Executor bounty (${quote.symbol})`}
            hint={`Times the rebalances per epoch, it must fit the pool's limit of ${formatAmount(pool.maxBountyPerEpoch, quote.decimals)} ${quote.symbol}.`}
          >
            <input
              inputMode="decimal"
              value={bounty}
              onChange={(event) => {
                setBounty(event.target.value);
              }}
            />
          </Field>
        </div>
      </details>
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <SubmitButton>Create strategy</SubmitButton>
    </form>
  );
}

export function termsOf(charter: CharterState): Record<CharterKey, string> {
  return {
    minWidth: String(charter.minWidth),
    maxWidth: String(charter.maxWidth),
    maxDistance: String(charter.maxDistance),
    maxSpotDeviation: String(charter.maxSpotDeviation),
    maxRanges: String(charter.maxRanges),
    maxRebalancesPerEpoch: String(charter.maxRebalancesPerEpoch),
    minRebalanceInterval: String(charter.minRebalanceInterval),
    epochLength: String(charter.epochLength),
    performanceFeeBps: String(charter.performanceFeeBps),
    maxDrawdownBps: String(charter.maxDrawdownBps),
    safeWidth: String(charter.safeWidth),
    timelock: String(charter.timelock),
  };
}

/** Null if any term is not a whole number. Range limits are left to the vault, whose refusal is the test. */
export function charterOf(terms: Record<CharterKey, string>, executorBounty: bigint | null): CharterState | null {
  const term = (key: CharterKey): number | null => parseInteger(terms[key], 0, MAX_UINT32);
  const minWidth = term("minWidth");
  const maxWidth = term("maxWidth");
  const maxDistance = term("maxDistance");
  const maxSpotDeviation = term("maxSpotDeviation");
  const maxRanges = term("maxRanges");
  const maxRebalancesPerEpoch = term("maxRebalancesPerEpoch");
  const minRebalanceInterval = term("minRebalanceInterval");
  const epochLength = term("epochLength");
  const performanceFeeBps = term("performanceFeeBps");
  const maxDrawdownBps = term("maxDrawdownBps");
  const safeWidth = term("safeWidth");
  const timelock = term("timelock");
  if (
    minWidth === null ||
    maxWidth === null ||
    maxDistance === null ||
    maxSpotDeviation === null ||
    maxRanges === null ||
    maxRebalancesPerEpoch === null ||
    minRebalanceInterval === null ||
    epochLength === null ||
    performanceFeeBps === null ||
    maxDrawdownBps === null ||
    safeWidth === null ||
    timelock === null ||
    executorBounty === null
  ) {
    return null;
  }
  return {
    minWidth,
    maxWidth,
    maxDistance,
    maxSpotDeviation,
    maxRanges,
    maxRebalancesPerEpoch,
    minRebalanceInterval,
    epochLength,
    performanceFeeBps,
    maxDrawdownBps,
    safeWidth,
    timelock,
    executorBounty,
  };
}
