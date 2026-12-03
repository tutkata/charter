import { useState, type ReactNode, type SubmitEvent } from "react";
import { isAddressEqual } from "viem";

import { createStrategy, seed } from "../../actions/calls";
import { CHARTER_FIELDS, charterOf, termsOf, type CharterKey } from "../../actions/strategy-panel";
import { Chip } from "../../components/chip";
import { Field } from "../../components/field";
import { SubmitButton } from "../../components/submit-button";
import { describeFailure } from "../../chain/errors";
import { formatAmount, formatDuration, formatPrice, parseAmount } from "../../chain/units";
import { useChain } from "../../state/chain-context";
import { baseToken, quoteToken, shapeOf } from "../../state/labels";
import type { ActorState, CharterState, PoolState, StrategyState } from "../../state/types";
import { cancel, execute, freeze, type Directive } from "../calls";
import { checkDirective, signDirective, type Check, type SignedDirective } from "../directive";
import { labelOf, priceInput, priceSpan } from "../format";
import { PRESET_LABELS, parseRows, presetRows, tickOfPriceText, type Preset, type RangeRow } from "../ranges";

interface CurateScreenProps {
  pool: PoolState;
  strategy: StrategyState | null;
  /** The ranges being composed for the selected strategy. The page owns them so the chart can draw them. */
  rows: readonly RangeRow[];
  onRows: (rows: readonly RangeRow[]) => void;
  /** Directives signed in this session and not yet executed or discarded. */
  signed: readonly SignedDirective[];
  onSigned: (entry: Omit<SignedDirective, "key">) => void;
  onDiscard: (key: number) => void;
}

const VALIDITY_CHOICES = [
  { seconds: 600, label: "10 minutes" },
  { seconds: 3_600, label: "1 hour" },
  { seconds: 86_400, label: "1 day" },
];
const DEFAULT_VALIDITY = 3_600;
/** Ticks either side of the oracle price that the default trigger band spans: about 5%. */
const DEFAULT_TRIGGER_TICKS = 500;
const EMPTY_ROW: RangeRow = { lower: "", upper: "", share0: "0", share1: "0" };
/** Where the vault checks the signature among its checks: after safe mode and the charter hash. */
const SIGNER_CHECK_POSITION = 2;

/** The curator's screen: open a strategy under a charter, then direct its liquidity by signed directive. */
export function CurateScreen(props: CurateScreenProps): ReactNode {
  const { pool, strategy } = props;
  const { snapshot, actorIndex } = useChain();
  const actor = snapshot?.actors[actorIndex];
  if (!snapshot || !actor) return null;

  return (
    <>
      {strategy ? <Desk {...props} strategy={strategy} actor={actor} actors={snapshot.actors} /> : null}
      <section className="card" aria-label="Open a strategy">
        <details open={strategy === null}>
          <summary>Open a new strategy</summary>
          <OpenStrategyForm key={pool.id} pool={pool} actor={actor} actors={snapshot.actors} />
        </details>
      </section>
    </>
  );
}

interface DeskProps extends CurateScreenProps {
  strategy: StrategyState;
  actor: ActorState;
  actors: readonly ActorState[];
}

/** Everything a curator does with one strategy. */
function Desk(props: DeskProps): ReactNode {
  const { pool, strategy, actor, actors, signed } = props;
  const { selectActor } = useChain();
  const isCurator = isAddressEqual(actor.address, strategy.curator);
  const curatorIndex = actors.findIndex((entry) => isAddressEqual(entry.address, strategy.curator));
  const waiting = signed.filter((entry) => entry.directive.strategyId === strategy.id);

  return (
    <>
      <section className="card" aria-label="Curator desk">
        <div className="card-header">
          <h2>Curator desk: {strategy.name}</h2>
          {isCurator ? <Chip tone="good">You are the curator</Chip> : <Chip tone="warning">Not the curator</Chip>}
        </div>
        {isCurator ? (
          <p className="muted">
            You decide where this strategy's liquidity sits. You cannot trade its tokens or take them out: the vault
            only moves them between ranges, inside the charter.
          </p>
        ) : (
          <div className="row">
            <span className="muted">
              You are connected as {actor.label}. The curator is {labelOf(strategy.curator, actors)}; the vault accepts
              no other signature.
            </span>
            {curatorIndex >= 0 ? (
              <button
                type="button"
                className="button-small"
                onClick={() => {
                  selectActor(curatorIndex);
                }}
              >
                Connect as {labelOf(strategy.curator, actors)}
              </button>
            ) : null}
          </div>
        )}
        {strategy.supply === 0n ? <SeedForm pool={pool} strategy={strategy} actor={actor} /> : null}
      </section>

      {strategy.supply > 0n ? (
        <>
          <Composer key={String(strategy.id)} {...props} />
          <Waiting pool={pool} strategy={strategy} entries={waiting} actors={actors} onDiscard={props.onDiscard} />
          <Controls strategy={strategy} />
        </>
      ) : null}
    </>
  );
}

/** The strategy's first deposit, which only its creator or its curator may make. */
function SeedForm({
  pool,
  strategy,
  actor,
}: {
  pool: PoolState;
  strategy: StrategyState;
  actor: ActorState;
}): ReactNode {
  const { run } = useChain();
  const [amount0, setAmount0] = useState("");
  const [amount1, setAmount1] = useState("");
  const [error, setError] = useState<string | null>(null);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const raw0 = parseAmount(amount0 || "0", pool.token0.decimals);
    const raw1 = parseAmount(amount1 || "0", pool.token1.decimals);
    if (raw0 === null || raw1 === null) {
      setError("Enter both amounts as plain numbers.");
      return;
    }
    setError(null);
    void run({
      title: `First deposit into ${strategy.name}: ${amount0 || "0"} ${pool.token0.symbol} and ${amount1 || "0"} ${pool.token1.symbol}`,
      calls: [seed(strategy.id, raw0, raw1, actor.address)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>First deposit</h3>
      <p className="muted">
        Any mix of the two tokens, worth at least one whole {quoteToken(pool).symbol}. It sets the mix every later
        deposit must match, mints shares at the oracle price, and starts the first epoch. The tokens wait idle until the
        first directive places them.
      </p>
      <div className="field-grid">
        <Field label={`${pool.token0.symbol} amount`}>
          <input
            inputMode="decimal"
            placeholder="0.00"
            value={amount0}
            onChange={(event) => {
              setAmount0(event.target.value);
            }}
          />
        </Field>
        <Field label={`${pool.token1.symbol} amount`}>
          <input
            inputMode="decimal"
            placeholder="0.00"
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
      <SubmitButton>Make the first deposit</SubmitButton>
    </form>
  );
}

/** Builds a directive, shows how it stands against the charter, and has the connected account sign it. */
function Composer({ pool, strategy, actor, rows, onRows, onSigned }: DeskProps): ReactNode {
  const { snapshot, run, busy } = useChain();
  const shape = shapeOf(pool);
  const anchor = pool.reference?.tick ?? pool.tick;
  const [trigger, setTrigger] = useState(() => {
    const [low, high] = priceSpan(anchor - DEFAULT_TRIGGER_TICKS, anchor + DEFAULT_TRIGGER_TICKS, shape);
    return { low: priceInput(low), high: priceInput(high) };
  });
  const [validity, setValidity] = useState(DEFAULT_VALIDITY);
  const [signing, setSigning] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const now = snapshot?.timestamp ?? 0;
  const unit = `${quoteToken(pool).symbol} per ${baseToken(pool).symbol}`;

  const parsed = parseRows(rows, pool);
  const triggerA = tickOfPriceText(trigger.low, shape, 1);
  const triggerB = tickOfPriceText(trigger.high, shape, 1);
  const directive: Directive | null =
    parsed.ranges === null || triggerA === null || triggerB === null
      ? null
      : {
          strategyId: strategy.id,
          charterHash: strategy.charterHash,
          nonce: strategy.nonce,
          validAfter: 0n,
          deadline: BigInt(now + validity),
          triggerTickLower: Math.min(triggerA, triggerB),
          triggerTickUpper: Math.max(triggerA, triggerB),
          ranges: parsed.ranges,
        };
  const vaultChecks = directive ? checkDirective(directive, strategy, pool, now) : [];
  // The vault recovers the signer after the charter hash and before the nonce.
  const signerCheck: Check = {
    label: "Signer is the strategy's curator",
    ok: isAddressEqual(actor.address, strategy.curator),
    detail: `Signing as ${actor.label}`,
  };
  const checks = [
    ...vaultChecks.slice(0, SIGNER_CHECK_POSITION),
    signerCheck,
    ...vaultChecks.slice(SIGNER_CHECK_POSITION),
  ];
  const failing = checks.filter((check) => !check.ok).length;
  const inputError = parsed.error ?? (directive ? null : "Enter the trigger band as two prices above zero.");

  const setRow = (index: number, patch: Partial<RangeRow>): void => {
    onRows(rows.map((row, at) => (at === index ? { ...row, ...patch } : row)));
  };

  /** Signs as the connected account. With `thenExecute`, the same account sends it at once. */
  const sign = (thenExecute: boolean): void => {
    if (!directive) return;
    setSigning(true);
    setProblem(null);
    signDirective(actor.address, directive)
      .then(({ signature, digest }) => {
        if (!thenExecute) {
          onSigned({ directive, signature, digest, signer: actor.address });
          return;
        }
        void run({
          title: `Rebalance ${strategy.name}: execute directive ${String(directive.nonce)}`,
          calls: [execute(directive, signature)],
        });
      })
      .catch((error: unknown) => {
        setProblem(describeFailure(error));
      })
      .finally(() => {
        setSigning(false);
      });
  };

  return (
    <section className="card" aria-label="Rebalance directive">
      <div className="card-header">
        <h2>Rebalance directive</h2>
        <span className="label">Nonce {String(strategy.nonce)}</span>
      </div>
      <p className="muted">
        Say where the liquidity should sit and how much of each token every range gets. The chart shows the proposal as
        dashed outlines. Prices are in {unit} and snap to the pool's tick spacing.
      </p>
      <div className="row">
        {(Object.keys(PRESET_LABELS) as Preset[])
          .filter((preset) => preset !== "ladder" || strategy.charter.maxRanges >= 3)
          .map((preset) => (
            <button
              key={preset}
              type="button"
              className="button-small"
              onClick={() => {
                onRows(presetRows(preset, pool, strategy.charter));
              }}
            >
              {PRESET_LABELS[preset]}
            </button>
          ))}
      </div>

      {rows.map((row, index) => (
        <fieldset className="range" key={index}>
          <legend>Range {index + 1}</legend>
          <div className="range-fields">
            <Field label="From price">
              <input
                inputMode="decimal"
                value={row.lower}
                onChange={(event) => {
                  setRow(index, { lower: event.target.value });
                }}
              />
            </Field>
            <Field label="To price">
              <input
                inputMode="decimal"
                value={row.upper}
                onChange={(event) => {
                  setRow(index, { upper: event.target.value });
                }}
              />
            </Field>
            <Field label={`${pool.token0.symbol} %`}>
              <input
                inputMode="decimal"
                value={row.share0}
                onChange={(event) => {
                  setRow(index, { share0: event.target.value });
                }}
              />
            </Field>
            <Field label={`${pool.token1.symbol} %`}>
              <input
                inputMode="decimal"
                value={row.share1}
                onChange={(event) => {
                  setRow(index, { share1: event.target.value });
                }}
              />
            </Field>
            <button
              type="button"
              className="button-small"
              aria-label={`Remove range ${String(index + 1)}`}
              onClick={() => {
                onRows(rows.filter((_, at) => at !== index));
              }}
            >
              Remove
            </button>
          </div>
          <RangeNote row={row} pool={pool} />
        </fieldset>
      ))}
      <div className="row">
        <button
          type="button"
          className="button-small"
          onClick={() => {
            onRows([...rows, EMPTY_ROW]);
          }}
        >
          Add a range
        </button>
        {rows.length === 0 ? (
          <span className="muted">With no ranges, the directive pulls everything back to idle.</span>
        ) : null}
      </div>

      <div className="field-grid">
        <Field label="Trigger: oracle price from" hint={`Runs only inside this band, in ${unit}.`}>
          <input
            inputMode="decimal"
            value={trigger.low}
            onChange={(event) => {
              setTrigger({ ...trigger, low: event.target.value });
            }}
          />
        </Field>
        <Field label="Trigger: to" hint="It reads the oracle, not the pool, which a trader can nudge.">
          <input
            inputMode="decimal"
            value={trigger.high}
            onChange={(event) => {
              setTrigger({ ...trigger, high: event.target.value });
            }}
          />
        </Field>
        <Field label="Signature valid for" hint="Void after that.">
          <select
            value={validity}
            onChange={(event) => {
              setValidity(Number(event.target.value));
            }}
          >
            {VALIDITY_CHOICES.map((choice) => (
              <option key={choice.seconds} value={choice.seconds}>
                {choice.label}
              </option>
            ))}
          </select>
        </Field>
      </div>

      {inputError ? (
        <p className="form-error" role="alert">
          {inputError}
        </p>
      ) : (
        <div className="stack">
          <h3>
            Against the charter{" "}
            <span className="muted">
              {failing === 0 ? "every check passes as things stand" : `${String(failing)} would fail as things stand`}
            </span>
          </h3>
          <ul className="checks">
            {checks.map((check) => (
              <li key={check.label} data-ok={check.ok}>
                <span className="check-mark" aria-hidden="true">
                  {check.ok ? "✓" : "✕"}
                </span>
                <span>
                  <span className="visually-hidden">{check.ok ? "Passes:" : "Fails:"}</span>
                  {check.label} <span className="muted">{check.detail}</span>
                </span>
              </li>
            ))}
          </ul>
          <p className="muted">
            The pool's policy is asked on chain as well. The vault's own answer is what decides: a directive it refuses
            is never sent.
          </p>
        </div>
      )}

      {problem ? (
        <p className="form-error" role="alert">
          Signing failed: {problem}
        </p>
      ) : null}
      <div className="row">
        <button
          type="button"
          className="button-primary"
          disabled={directive === null || signing || busy !== null}
          onClick={() => {
            sign(true);
          }}
        >
          Sign and execute
        </button>
        <button
          type="button"
          disabled={directive === null || signing || busy !== null}
          onClick={() => {
            sign(false);
          }}
        >
          Sign only
        </button>
        <span className="muted">
          Signed as {actor.label} (EIP-712). Anyone may execute a signed directive and earn the bounty.
        </span>
      </div>
    </section>
  );
}

/** The ticks a row's prices snap to, so the curator sees what will be signed. */
function RangeNote({ row, pool }: { row: RangeRow; pool: PoolState }): ReactNode {
  const parsed = parseRows([row], pool);
  const range = parsed.ranges?.[0];
  if (!range) return null;
  const [low, high] = priceSpan(range.tickLower, range.tickUpper, shapeOf(pool));
  return (
    <p className="muted">
      Ticks {range.tickLower} to {range.tickUpper}, {range.tickUpper - range.tickLower} wide. Snapped prices{" "}
      {formatPrice(low, 6)} to {formatPrice(high, 6)}.
    </p>
  );
}

interface WaitingProps {
  pool: PoolState;
  strategy: StrategyState;
  entries: readonly SignedDirective[];
  actors: readonly ActorState[];
  onDiscard: (key: number) => void;
}

/** Signed directives waiting for an executor. In production a curator would hand these to keepers. */
function Waiting({ pool, strategy, entries, actors, onDiscard }: WaitingProps): ReactNode {
  const { snapshot, run, busy } = useChain();
  if (entries.length === 0) return null;
  const now = snapshot?.timestamp ?? 0;
  const shape = shapeOf(pool);
  return (
    <section className="card" aria-label="Signed directives">
      <div className="card-header">
        <h2>Signed, waiting for an executor</h2>
        <span className="label">Held in this page only</span>
      </div>
      <ul className="log">
        {entries.map((entry) => {
          const directive = entry.directive;
          const state = stateOf(directive, strategy, now);
          return (
            <li key={entry.key} className="log-entry">
              <div className="card-header">
                <span className="log-title">
                  Directive {String(directive.nonce)}, signed by {labelOf(entry.signer, actors)}
                </span>
                <Chip tone={state.live ? "good" : "neutral"}>{state.text}</Chip>
              </div>
              <ul className="changes">
                {directive.ranges.map((range, index) => {
                  const [low, high] = priceSpan(range.tickLower, range.tickUpper, shape);
                  return (
                    <li key={index}>
                      <span className="change-subject">Range {index + 1}</span>
                      <span>
                        {formatPrice(low, 6)} to {formatPrice(high, 6)}
                      </span>
                      <span className="change-values">
                        {range.share0Bps / 100}% {pool.token0.symbol}, {range.share1Bps / 100}% {pool.token1.symbol}
                      </span>
                    </li>
                  );
                })}
                {directive.ranges.length === 0 ? <li>No ranges: everything back to idle</li> : null}
              </ul>
              <p className="muted mono">Digest {entry.digest}</p>
              <div className="row">
                <button
                  type="button"
                  className="button-primary button-small"
                  disabled={busy !== null}
                  onClick={() => {
                    void run({
                      title: `Execute directive ${String(directive.nonce)} on ${strategy.name}`,
                      calls: [execute(directive, entry.signature)],
                    }).then((sent) => {
                      if (sent) onDiscard(entry.key);
                    });
                  }}
                >
                  Execute as the connected account
                </button>
                <button
                  type="button"
                  className="button-small"
                  onClick={() => {
                    onDiscard(entry.key);
                  }}
                >
                  Discard
                </button>
              </div>
            </li>
          );
        })}
      </ul>
    </section>
  );
}

function stateOf(directive: Directive, strategy: StrategyState, now: number): { live: boolean; text: string } {
  if (directive.charterHash !== strategy.charterHash) return { live: false, text: "Void: the charter changed" };
  if (directive.nonce !== strategy.nonce) return { live: false, text: "Void: its nonce is spent" };
  if (BigInt(now) > directive.deadline) return { live: false, text: "Expired" };
  return { live: true, text: `Valid for ${formatDuration(Number(directive.deadline) - now)}` };
}

/** The two things a curator can do without a directive, both of which only tighten. */
function Controls({ strategy }: { strategy: StrategyState }): ReactNode {
  const { run, busy } = useChain();
  const [confirming, setConfirming] = useState(false);
  return (
    <section className="card" aria-label="Curator controls">
      <h2>Controls</h2>
      <div className="row">
        <button
          type="button"
          disabled={busy !== null}
          onClick={() => {
            void run({
              title: `Void every directive of ${strategy.name} signed under nonce ${String(strategy.nonce)}`,
              calls: [cancel(strategy.id)],
            });
          }}
        >
          Void signed directives
        </button>
        <span className="muted">Moves the nonce on, so nothing signed so far can run.</span>
      </div>
      <div className="row">
        {confirming ? (
          <>
            <button
              type="button"
              className="button-danger"
              disabled={busy !== null}
              onClick={() => {
                setConfirming(false);
                void run({ title: `Freeze ${strategy.name}: enter safe mode`, calls: [freeze(strategy.id)] });
              }}
            >
              Yes, freeze it for good
            </button>
            <button
              type="button"
              onClick={() => {
                setConfirming(false);
              }}
            >
              Keep it running
            </button>
          </>
        ) : (
          <button
            type="button"
            disabled={busy !== null || strategy.safeMode}
            onClick={() => {
              setConfirming(true);
            }}
          >
            Freeze the strategy
          </button>
        )}
        <span className="muted">
          {strategy.safeMode
            ? "Safe mode is on. Directives and deposits are stopped; withdrawals are open."
            : "For a leaked key: stops every directive and deposit at once. Withdrawals stay open. Nothing reopens a strategy yet."}
        </span>
      </div>
    </section>
  );
}

/** Whole-number charter terms, in the order of the form, with what each one means. */
const TERM_HINTS: Record<CharterKey, string> = {
  minWidth: "A directive may not set a range narrower than this.",
  maxWidth: "Nor one wider than this.",
  maxDistance: "A range's nearer edge must lie within this of the oracle price.",
  maxSpotDeviation: "A rebalance runs only while the pool is this close to the oracle.",
  maxRanges: "Four at most.",
  maxRebalancesPerEpoch: "The count resets when the epoch closes.",
  minRebalanceInterval: "Seconds that must pass between two rebalances.",
  epochLength: "Seconds. Each close scores the strategy against holding.",
  performanceFeeBps: "Of the gain over holding, above the high-water mark. 1000 is 10%.",
  maxDrawdownBps: "A fall this far from the peak starts safe mode. 400 is 4%.",
  safeWidth: "How far either side of the oracle the safe-mode range reaches.",
  timelock: "Seconds of notice before any charter change.",
};

/** A charter suited to a short demonstration: hour-long epochs and a 4% drawdown limit. */
function startingCharter(tickSpacing: number, quoteDecimals: number): CharterState {
  return {
    minWidth: tickSpacing * 2,
    maxWidth: tickSpacing * 200,
    maxDistance: tickSpacing * 100,
    maxSpotDeviation: 100,
    maxRanges: 3,
    maxRebalancesPerEpoch: 4,
    minRebalanceInterval: 600,
    epochLength: 3_600,
    performanceFeeBps: 1_000,
    maxDrawdownBps: 400,
    safeWidth: tickSpacing * 100,
    timelock: 86_400,
    executorBounty: 10n ** BigInt(quoteDecimals),
  };
}

/** Opens a strategy on the pool. The charter written here is the rulebook the vault enforces from then on. */
function OpenStrategyForm({
  pool,
  actor,
  actors,
}: {
  pool: PoolState;
  actor: ActorState;
  actors: readonly ActorState[];
}): ReactNode {
  const { run } = useChain();
  const quote = quoteToken(pool);
  const defaults = startingCharter(pool.key.tickSpacing, quote.decimals);
  const [name, setName] = useState("");
  const [symbol, setSymbol] = useState("");
  const [curator, setCurator] = useState(actor.address);
  const [terms, setTerms] = useState<Record<CharterKey, string>>(() => termsOf(defaults));
  const [bounty, setBounty] = useState(formatAmount(defaults.executorBounty, quote.decimals));
  const [error, setError] = useState<string | null>(null);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const charter = charterOf(terms, parseAmount(bounty, quote.decimals));
    if (!name.trim() || !symbol.trim()) {
      setError("Give the strategy a name and its share token a symbol.");
      return;
    }
    if (!charter) {
      setError("Every charter term is a whole number, zero or more, and the bounty is an amount.");
      return;
    }
    setError(null);
    void run({
      title: `Open the strategy ${name.trim()} with ${labelOf(curator, actors)} as curator`,
      calls: [createStrategy(pool.key, charter, curator, name.trim(), symbol.trim())],
    });
  };

  return (
    <form className="stack form-in-details" onSubmit={onSubmit}>
      <p className="muted">
        Anyone may open a strategy. Its charter is fixed on chain: every directive is checked against it, and a change
        needs the timelock's notice. Whoever opens it, or its curator, makes the first deposit.
      </p>
      <div className="field-grid">
        <Field label="Strategy name">
          <input
            placeholder="Careful"
            value={name}
            onChange={(event) => {
              setName(event.target.value);
            }}
          />
        </Field>
        <Field label="Share symbol">
          <input
            placeholder="CARE"
            value={symbol}
            onChange={(event) => {
              setSymbol(event.target.value);
            }}
          />
        </Field>
        <Field label="Curator">
          <select
            value={curator}
            onChange={(event) => {
              const chosen = actors.find((entry) => entry.address === event.target.value);
              if (chosen) setCurator(chosen.address);
            }}
          >
            {actors.map((entry) => (
              <option key={entry.address} value={entry.address}>
                {entry.label}
              </option>
            ))}
          </select>
        </Field>
      </div>
      <h3>The charter</h3>
      <div className="field-grid field-grid-wide">
        {CHARTER_FIELDS.map((field) => (
          <Field key={field.key} label={field.label} hint={TERM_HINTS[field.key]}>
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
          hint={`Paid per rebalance. Times the rebalances per epoch, it must fit the pool's limit of ${formatAmount(pool.maxBountyPerEpoch, quote.decimals)} ${quote.symbol}.`}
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
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <SubmitButton>Open the strategy</SubmitButton>
    </form>
  );
}
