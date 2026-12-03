import { useState, type ReactNode, type SubmitEvent } from "react";

import { createPool, mintToken, postReference, setMarketStatus, setPolicy } from "../../actions/calls";
import { DEFAULT_PRICE, DEFAULT_TICK_SPACING, pickQuote, sortTokens } from "../../actions/defaults";
import { DYNAMIC_FEE_FLAG, poolIdOf, type PoolKey } from "../../chain/pool-key";
import { formatPrice, parseAmount, parseInteger, priceFromSqrt, sqrtPriceFromPrice } from "../../chain/units";
import { deployment } from "../../generated/deployment";
import { useChain } from "../../state/chain-context";
import { baseToken, quoteToken, shapeOf } from "../../state/labels";
import { MARKET_STATUSES, type ActorState, type PoolState, type Snapshot, type StrategyState } from "../../state/types";
import { formatClock, priceInput } from "../format";

interface LocalChainProps {
  snapshot: Snapshot;
  pool: PoolState | null;
  strategy: StrategyState | null;
}

const TIME_PRESETS = [
  { label: "+10 min", seconds: 600 },
  { label: "+1 hour", seconds: 3_600 },
  { label: "+1 day", seconds: 86_400 },
];
/** Oracle moves offered as one click, in percent of the current oracle price. */
const PRICE_MOVES = [-5, -1, 1, 5];
const OPEN_STATUS = 2;
/** The deployment's first account deploys everything and is the replay oracle's relayer. */
const RELAYER_INDEX = 0;
/** A fee typed in percent with four decimals is, read as raw units, already in pips. */
const FEE_DECIMALS = 4;
const MAX_FEE_PIPS = 1_000_000n;
/** The hook's ceiling on the fee wait (CharterHook.MAX_FEE_WAIT_EPOCHS). */
const MAX_FEE_WAIT = 8;
const DEFAULT_FEE_WAIT = "1";
/** Test tokens handed out per click of the faucet, in whole tokens. */
const FAUCET_BASE = "1000";
const FAUCET_QUOTE = "100000";
/** Terms of the demonstration pool, as the scripts use them. */
const POOL_CAPACITY = "1000000";
const POOL_BOUNTY_LIMIT = "10";
const POOL_MAX_TIER = 8;
const POOL_MAX_REFERENCE_AGE = 3_600;

/**
 * Controls for what a public chain decides on its own: the clock, the oracle and the pool's policy.
 * They exist because this page is connected to a local Anvil chain, and are not part of the product.
 */
export function LocalChain({ snapshot, pool, strategy }: LocalChainProps): ReactNode {
  const [expanded, setExpanded] = useState(false);
  const relayer = snapshot.actors[RELAYER_INDEX];
  if (!relayer) return null;

  return (
    <aside className="dock" aria-label="Local chain controls">
      <div className="dock-bar">
        <div className="dock-title">
          <span className="label seal">Local chain</span>
          <span>
            Anvil · block {String(snapshot.blockNumber)} · {formatClock(snapshot.timestamp)}
          </span>
        </div>
        {pool ? (
          <>
            <TimeControls pool={pool} strategy={strategy} relayer={relayer} now={snapshot.timestamp} />
            <OracleControls key={pool.id} pool={pool} relayer={relayer} />
            <button
              type="button"
              className="button-small"
              aria-expanded={expanded}
              onClick={() => {
                setExpanded(!expanded);
              }}
            >
              {expanded ? "Less" : "Policy and faucet"}
            </button>
          </>
        ) : (
          <SetupForm snapshot={snapshot} relayer={relayer} />
        )}
      </div>
      {pool && expanded ? (
        <div className="dock-more">
          <PolicyControls key={pool.id} pool={pool} />
          <Faucet pool={pool} />
        </div>
      ) : null}
    </aside>
  );
}

interface TimeControlsProps {
  pool: PoolState;
  strategy: StrategyState | null;
  relayer: ActorState;
  now: number;
}

/** Moves Anvil's clock forward. A real oracle keeps posting as time passes, so the last price is re-posted by default. */
function TimeControls({ pool, strategy, relayer, now }: TimeControlsProps): ReactNode {
  const { advanceTime, run, busy } = useChain();
  const [keepsFresh, setKeepsFresh] = useState(true);
  const reference = pool.reference;
  const epochEnd = strategy && strategy.epochStart > 0 ? strategy.epochStart + strategy.charter.epochLength : null;
  const toEpochEnd = epochEnd !== null && epochEnd > now ? epochEnd - now : null;

  const jump = async (seconds: number): Promise<void> => {
    await advanceTime(seconds);
    if (!keepsFresh || !reference) return;
    await run({
      title: "Oracle re-posts its last price, so it stays fresh",
      from: relayer.address,
      calls: [postReference(pool.id, reference.sqrtPriceX96, MARKET_STATUSES.indexOf(reference.status))],
    });
  };

  return (
    <div className="dock-group" role="group" aria-label="Chain time">
      <span className="label">Time</span>
      {TIME_PRESETS.map((preset) => (
        <button
          key={preset.seconds}
          type="button"
          className="button-small"
          disabled={busy !== null}
          onClick={() => {
            void jump(preset.seconds);
          }}
        >
          {preset.label}
        </button>
      ))}
      {toEpochEnd !== null ? (
        <button
          type="button"
          className="button-small"
          disabled={busy !== null}
          onClick={() => {
            void jump(toEpochEnd);
          }}
        >
          To epoch end
        </button>
      ) : null}
      <label className="checkbox" title="Untick to let the oracle price go stale as time passes.">
        <input
          type="checkbox"
          checked={keepsFresh}
          onChange={(event) => {
            setKeepsFresh(event.target.checked);
          }}
        />
        Oracle keeps posting
      </label>
    </div>
  );
}

/** Posts oracle prices as the relayer, whichever account is connected. */
function OracleControls({ pool, relayer }: { pool: PoolState; relayer: ActorState }): ReactNode {
  const { run, busy } = useChain();
  const shape = shapeOf(pool);
  const current = priceFromSqrt(pool.reference?.sqrtPriceX96 ?? pool.sqrtPriceX96, shape);
  const [price, setPrice] = useState("");
  const [status, setStatus] = useState(OPEN_STATUS);
  const [error, setError] = useState<string | null>(null);
  const statusName = (MARKET_STATUSES[status] ?? "Unknown").toLowerCase();

  const post = (priceText: string): void => {
    const sqrtPrice = sqrtPriceFromPrice(priceText, shape);
    if (sqrtPrice === null) {
      setError("Enter a price above zero.");
      return;
    }
    setError(null);
    void run({
      title: `Oracle posts ${formatPrice(Number(priceText))} ${quoteToken(pool).symbol} per ${baseToken(pool).symbol}, market ${statusName}`,
      from: relayer.address,
      calls: [postReference(pool.id, sqrtPrice, status)],
    });
  };

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    post(price);
  };

  return (
    <form className="dock-group" aria-label="Oracle" onSubmit={onSubmit}>
      <span className="label">Oracle</span>
      {PRICE_MOVES.map((move) => (
        <button
          key={move}
          type="button"
          className="button-small"
          disabled={busy !== null}
          onClick={() => {
            post(priceInput(current * (1 + move / 100)));
          }}
        >
          {move > 0 ? "+" : "−"}
          {Math.abs(move)}%
        </button>
      ))}
      <input
        className="dock-input"
        inputMode="decimal"
        aria-label="Oracle price to post"
        placeholder={priceInput(current)}
        value={price}
        onChange={(event) => {
          setPrice(event.target.value);
        }}
      />
      <select
        className="dock-input"
        aria-label="Market status"
        value={status}
        onChange={(event) => {
          setStatus(Number(event.target.value));
        }}
      >
        {MARKET_STATUSES.map((name, value) => (
          <option key={name} value={value}>
            Market {name.toLowerCase()}
          </option>
        ))}
      </select>
      <button type="submit" className="button-small" disabled={busy !== null || price.trim() === ""}>
        Post price
      </button>
      <button
        type="button"
        className="button-small"
        disabled={busy !== null || !pool.reference}
        onClick={() => {
          void run({
            title: `Oracle sets the market ${statusName}, price kept`,
            from: relayer.address,
            calls: [setMarketStatus(pool.id, status)],
          });
        }}
      >
        Set status only
      </button>
      {error ? (
        <span className="form-error" role="alert">
          {error}
        </span>
      ) : null}
    </form>
  );
}

/** The pool's fee policy. Only the test policy can be changed; a static one is fixed for good. */
function PolicyControls({ pool }: { pool: PoolState }): ReactNode {
  const { run, busy } = useChain();
  const policy = pool.policy;
  const [fee, setFee] = useState(() => (policy.kind === "unknown" ? "0.30" : (policy.fee / 10_000).toFixed(2)));
  const [error, setError] = useState<string | null>(null);

  if (policy.kind !== "adjustable") {
    return <p className="muted">This pool's policy is fixed: its fee does not change and it never halts swaps.</p>;
  }

  const apply = (halted: boolean): void => {
    const pips = parseAmount(fee, FEE_DECIMALS);
    if (pips === null || pips > MAX_FEE_PIPS) {
      setError("Enter a fee between 0 and 100%.");
      return;
    }
    setError(null);
    void run({
      title: `Policy sets the swap fee to ${fee}%${halted ? " and halts swaps" : ", swaps open"}`,
      calls: [setPolicy(pool.policyAddress, Number(pips), halted)],
    });
  };

  return (
    <div className="dock-group" role="group" aria-label="Pool policy">
      <span className="label">Policy</span>
      <input
        className="dock-input"
        inputMode="decimal"
        aria-label="Swap fee in percent"
        value={fee}
        onChange={(event) => {
          setFee(event.target.value);
        }}
      />
      <span className="muted">% swap fee</span>
      <button
        type="button"
        className="button-small"
        disabled={busy !== null}
        onClick={() => {
          apply(policy.halted);
        }}
      >
        Set fee
      </button>
      <button
        type="button"
        className="button-small"
        disabled={busy !== null}
        onClick={() => {
          apply(!policy.halted);
        }}
      >
        {policy.halted ? "Reopen swaps" : "Halt swaps"}
      </button>
      {error ? (
        <span className="form-error" role="alert">
          {error}
        </span>
      ) : null}
    </div>
  );
}

/** Mints test tokens to the connected account. The deployment's tokens let anyone mint. */
function Faucet({ pool }: { pool: PoolState }): ReactNode {
  const { snapshot, actorIndex, run, busy } = useChain();
  const actor = snapshot?.actors[actorIndex];
  if (!actor) return null;
  const grants = [
    { token: baseToken(pool), amount: FAUCET_BASE },
    { token: quoteToken(pool), amount: FAUCET_QUOTE },
  ];
  return (
    <div className="dock-group" role="group" aria-label="Test token faucet">
      <span className="label">Faucet</span>
      {grants.map(({ token, amount }) => {
        const raw = parseAmount(amount, token.decimals);
        return (
          <button
            key={token.address}
            type="button"
            className="button-small"
            disabled={busy !== null || raw === null}
            onClick={() => {
              if (raw === null) return;
              void run({
                title: `Faucet mints ${Number(amount).toLocaleString("en-US")} ${token.symbol} to ${actor.label}`,
                calls: [mintToken(token.address, actor.address, raw)],
              });
            }}
          >
            +{Number(amount).toLocaleString("en-US")} {token.symbol}
          </button>
        );
      })}
      <span className="muted">to {actor.label}</span>
    </div>
  );
}

/** Creates the pool the app works on: a first oracle price, then `createPool` on the Charter hook. */
function SetupForm({ snapshot, relayer }: { snapshot: Snapshot; relayer: ActorState }): ReactNode {
  const { run, busy } = useChain();
  const [price, setPrice] = useState(DEFAULT_PRICE);
  const [feeWait, setFeeWait] = useState(DEFAULT_FEE_WAIT);
  const [error, setError] = useState<string | null>(null);

  const tokens = sortTokens(snapshot.tokens);
  if (!tokens) return <p className="muted">The deployment has no token pair.</p>;
  const [token0, token1] = tokens;
  const quote = pickQuote(token0, token1);
  const quoteIsToken0 = quote.address === token0.address;
  const base = quoteIsToken0 ? token1 : token0;

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const sqrtPrice = sqrtPriceFromPrice(price, {
      decimals0: token0.decimals,
      decimals1: token1.decimals,
      quoteIsToken0,
    });
    const feeWaitEpochs = parseInteger(feeWait, 0, MAX_FEE_WAIT);
    const baseCapacity = parseAmount(POOL_CAPACITY, quote.decimals);
    const maxBountyPerEpoch = parseAmount(POOL_BOUNTY_LIMIT, quote.decimals);
    if (sqrtPrice === null) {
      setError("Enter a starting price above zero.");
      return;
    }
    if (feeWaitEpochs === null || baseCapacity === null || maxBountyPerEpoch === null) {
      setError(`The fee wait is a whole number of closes from 0 to ${String(MAX_FEE_WAIT)}.`);
      return;
    }
    setError(null);
    const key: PoolKey = {
      currency0: token0.address,
      currency1: token1.address,
      fee: DYNAMIC_FEE_FLAG,
      tickSpacing: DEFAULT_TICK_SPACING,
      hooks: deployment.hook,
    };
    void (async () => {
      const posted = await run({
        title: `Oracle posts a first price of ${price} ${quote.symbol} per ${base.symbol}, market open`,
        from: relayer.address,
        calls: [postReference(poolIdOf(key), sqrtPrice, OPEN_STATUS)],
      });
      if (!posted) return;
      await run({
        title: `Create the ${base.symbol}/${quote.symbol} pool on the Charter hook at ${price}`,
        from: relayer.address,
        calls: [
          createPool(key, sqrtPrice, {
            policy: deployment.adjustablePolicy,
            quoteIsToken0,
            maxTier: POOL_MAX_TIER,
            maxReferenceAge: POOL_MAX_REFERENCE_AGE,
            baseCapacity,
            maxBountyPerEpoch,
            feeWaitEpochs,
          }),
        ],
      });
    })();
  };

  return (
    <form className="dock-group" aria-label="Create the pool" onSubmit={onSubmit}>
      <span className="label">New pool</span>
      <span className="muted">
        {base.symbol}/{quote.symbol} at
      </span>
      <input
        className="dock-input"
        inputMode="decimal"
        aria-label={`Starting price in ${quote.symbol} per ${base.symbol}`}
        value={price}
        onChange={(event) => {
          setPrice(event.target.value);
        }}
      />
      <span className="muted">fee wait</span>
      <input
        className="dock-input dock-input-narrow"
        inputMode="numeric"
        aria-label="Closes a gain must outlast before its performance fee is paid"
        value={feeWait}
        onChange={(event) => {
          setFeeWait(event.target.value);
        }}
      />
      <span className="muted">closes</span>
      <button type="submit" className="button-primary button-small" disabled={busy !== null}>
        Create the pool
      </button>
      {error ? (
        <span className="form-error" role="alert">
          {error}
        </span>
      ) : null}
    </form>
  );
}
