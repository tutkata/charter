import { useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { DYNAMIC_FEE_FLAG } from "../chain/pool-key";
import { parseAmount, parseInteger, sqrtPriceFromPrice } from "../chain/units";
import { deployment } from "../generated/deployment";
import { useChain } from "../state/chain-context";

import { createPool } from "./calls";
import {
  DEFAULT_BOUNTY_LIMIT,
  DEFAULT_FEE_WAIT,
  DEFAULT_PRICE,
  DEFAULT_TICK_SPACING,
  pickQuote,
  sortTokens,
} from "./defaults";

const TICK_SPACINGS = [10, 60, 200];
/** The hook's own ceiling on capacity tiers (CharterHook.MAX_TIER). */
const MAX_TIER = 16;
/** The hook's ceiling on the fee wait (CharterHook.MAX_FEE_WAIT_EPOCHS). */
const MAX_FEE_WAIT = 8;
const MAX_UINT32 = 2 ** 32 - 1;

/** Creates a pool through the Charter hook, which fixes its oracle, policy, capacity, bounty limit and fee wait for good. */
export function PoolPanel(): ReactNode {
  const { snapshot, run } = useChain();
  const [spacing, setSpacing] = useState(String(DEFAULT_TICK_SPACING));
  const [price, setPrice] = useState(DEFAULT_PRICE);
  const [quoteChoice, setQuoteChoice] = useState<string | null>(null);
  const [policy, setPolicy] = useState<"adjustable" | "static">("adjustable");
  const [capacity, setCapacity] = useState("1000000");
  const [maxTier, setMaxTier] = useState("8");
  const [maxAge, setMaxAge] = useState("3600");
  const [bountyLimit, setBountyLimit] = useState(DEFAULT_BOUNTY_LIMIT);
  const [feeWait, setFeeWait] = useState(String(DEFAULT_FEE_WAIT));
  const [error, setError] = useState<string | null>(null);

  const tokens = snapshot ? sortTokens(snapshot.tokens) : null;
  if (!tokens) return <p className="empty">The deployment has no token pair.</p>;
  const [token0, token1] = tokens;
  const quote = [token0, token1].find((token) => token.address === quoteChoice) ?? pickQuote(token0, token1);
  const quoteIsToken0 = quote.address === token0.address;
  const base = quoteIsToken0 ? token1 : token0;

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    const sqrtPrice = sqrtPriceFromPrice(price, {
      decimals0: token0.decimals,
      decimals1: token1.decimals,
      quoteIsToken0,
    });
    const baseCapacity = parseAmount(capacity, quote.decimals);
    const tier = parseInteger(maxTier, 0, MAX_TIER);
    const age = parseInteger(maxAge, 1, MAX_UINT32);
    const maxBountyPerEpoch = parseAmount(bountyLimit, quote.decimals);
    const feeWaitEpochs = parseInteger(feeWait, 0, MAX_FEE_WAIT);
    if (sqrtPrice === null) {
      setError("Enter a starting price above zero.");
      return;
    }
    if (baseCapacity === null || baseCapacity === 0n) {
      setError(`Enter a capacity in ${quote.symbol} above zero.`);
      return;
    }
    if (tier === null) {
      setError(`The highest tier is a whole number from 0 to ${String(MAX_TIER)}.`);
      return;
    }
    if (age === null) {
      setError("The reference age limit is a whole number of seconds, at least 1.");
      return;
    }
    if (maxBountyPerEpoch === null) {
      setError(`Enter a bounty limit in ${quote.symbol}. Zero allows no bounty.`);
      return;
    }
    if (feeWaitEpochs === null) {
      setError(`The fee wait is a whole number of closes from 0 to ${String(MAX_FEE_WAIT)}.`);
      return;
    }
    setError(null);
    void run({
      title: `Create the ${base.symbol}/${quote.symbol} pool at ${price}, spacing ${spacing}`,
      calls: [
        createPool(
          {
            currency0: token0.address,
            currency1: token1.address,
            fee: DYNAMIC_FEE_FLAG,
            tickSpacing: Number(spacing),
            hooks: deployment.hook,
          },
          sqrtPrice,
          {
            policy: policy === "adjustable" ? deployment.adjustablePolicy : deployment.staticPolicy,
            quoteIsToken0,
            maxTier: tier,
            maxReferenceAge: age,
            baseCapacity,
            maxBountyPerEpoch,
            feeWaitEpochs,
          },
        ),
      ],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <p className="muted">
        Anyone may create a pool. Its oracle, policy, capacity schedule, bounty limit and fee wait are fixed at
        creation. One pool exists per tick spacing for this pair.
      </p>
      <div className="field-grid">
        <Field label="Quote token">
          <select
            value={quote.address}
            onChange={(event) => {
              setQuoteChoice(event.target.value);
            }}
          >
            <option value={token0.address}>{token0.symbol}</option>
            <option value={token1.address}>{token1.symbol}</option>
          </select>
        </Field>
        <Field label="Tick spacing">
          <select
            value={spacing}
            onChange={(event) => {
              setSpacing(event.target.value);
            }}
          >
            {TICK_SPACINGS.map((option) => (
              <option key={option}>{option}</option>
            ))}
          </select>
        </Field>
      </div>
      <Field label={`Starting price (${quote.symbol} per ${base.symbol})`}>
        <input
          inputMode="decimal"
          value={price}
          onChange={(event) => {
            setPrice(event.target.value);
          }}
        />
      </Field>
      <Field
        label="Fee policy"
        hint="The adjustable policy is a test contract: its fee and halt switch can be changed afterwards."
      >
        <select
          value={policy}
          onChange={(event) => {
            setPolicy(event.target.value === "static" ? "static" : "adjustable");
          }}
        >
          <option value="adjustable">Adjustable test policy</option>
          <option value="static">Static policy, 0.30%</option>
        </select>
      </Field>
      <div className="field-grid">
        <Field label={`Base capacity (${quote.symbol})`}>
          <input
            inputMode="decimal"
            value={capacity}
            onChange={(event) => {
              setCapacity(event.target.value);
            }}
          />
        </Field>
        <Field label="Highest tier">
          <input
            inputMode="numeric"
            value={maxTier}
            onChange={(event) => {
              setMaxTier(event.target.value);
            }}
          />
        </Field>
        <Field label="Reference age limit (s)">
          <input
            inputMode="numeric"
            value={maxAge}
            onChange={(event) => {
              setMaxAge(event.target.value);
            }}
          />
        </Field>
      </div>
      <Field
        label={`Bounty limit per epoch (${quote.symbol})`}
        hint="The most a strategy may pay executors in one epoch: a charter's bounty times its rebalances per epoch must fit."
      >
        <input
          inputMode="decimal"
          value={bountyLimit}
          onChange={(event) => {
            setBountyLimit(event.target.value);
          }}
        />
      </Field>
      <Field
        label="Fee wait (closes)"
        hint="A gain earns its performance fee only once it has outlasted this many closes, and only on the part that stayed. Zero pays at the close that earns it."
      >
        <input
          inputMode="numeric"
          value={feeWait}
          onChange={(event) => {
            setFeeWait(event.target.value);
          }}
        />
      </Field>
      {error ? (
        <p className="form-error" role="alert">
          {error}
        </p>
      ) : null}
      <SubmitButton>Create pool</SubmitButton>
    </form>
  );
}
