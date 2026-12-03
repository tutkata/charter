import { useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { SHARE_DECIMALS, parseAmount } from "../chain/units";
import { useChain } from "../state/chain-context";
import type { PoolState, StrategyState } from "../state/types";

import { addLiquidityDirectly, initializeDirectly, mintSharesDirectly, mintToken } from "./calls";
import { PRESET_HALF_WIDTH, rangeAround } from "./defaults";

interface GuardsPanelProps {
  pool: PoolState | null;
  strategy: StrategyState | null;
}

const ONE_SHARE = 10n ** BigInt(SHARE_DECIMALS);

/** Calls the contracts are built to refuse, plus a faucet for the test tokens. */
export function GuardsPanel({ pool, strategy }: GuardsPanelProps): ReactNode {
  const { snapshot, actorIndex, run, busy } = useChain();
  const actor = snapshot?.actors[actorIndex];
  if (!actor) return null;
  const locked = busy !== null;

  return (
    <div className="stack">
      <h3>Should revert</h3>
      <p className="muted">Each of these is refused by design. The log shows the contract's reason.</p>
      <div className="stack">
        <button
          type="button"
          disabled={locked || !pool}
          onClick={() => {
            if (!pool) return;
            const range = rangeAround(pool.tick, pool.key.tickSpacing, PRESET_HALF_WIDTH);
            void run({
              title: "Add liquidity to the pool from outside the vault",
              calls: [addLiquidityDirectly(pool.key, range.tickLower, range.tickUpper)],
            });
          }}
        >
          Add liquidity from outside the vault
        </button>
        <button
          type="button"
          disabled={locked || !pool}
          onClick={() => {
            if (!pool) return;
            // A tick spacing no Charter pool uses, so the key is new and only the hook's rule can refuse it.
            const unregistered = { ...pool.key, tickSpacing: pool.key.tickSpacing + 1 };
            void run({
              title: "Initialize a pool on the hook without createPool",
              calls: [initializeDirectly(unregistered, pool.sqrtPriceX96)],
            });
          }}
        >
          Initialize a pool without createPool
        </button>
        <button
          type="button"
          disabled={locked || !strategy}
          onClick={() => {
            if (!strategy) return;
            void run({
              title: `Mint ${strategy.symbol} shares directly`,
              calls: [mintSharesDirectly(strategy.shares, actor.address, ONE_SHARE)],
            });
          }}
        >
          Mint share tokens directly
        </button>
      </div>
      {!pool ? <p className="muted">Create a pool to enable the first two.</p> : null}
      <Faucet />
    </div>
  );
}

function Faucet(): ReactNode {
  const { snapshot, actorIndex, run } = useChain();
  const [tokenIndex, setTokenIndex] = useState(0);
  const [amount, setAmount] = useState("1000");
  const token = snapshot?.tokens[tokenIndex];
  const actor = snapshot?.actors[actorIndex];
  const raw = token ? parseAmount(amount, token.decimals) : null;

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (!token || !actor || raw === null || raw === 0n) return;
    void run({
      title: `Mint ${amount} ${token.symbol} to ${actor.label}`,
      calls: [mintToken(token.address, actor.address, raw)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <h3>Faucet</h3>
      <p className="muted">The test tokens let anyone mint. Tokens go to the acting account.</p>
      <div className="field-grid">
        <Field label="Token">
          <select
            value={tokenIndex}
            onChange={(event) => {
              setTokenIndex(Number(event.target.value));
            }}
          >
            {(snapshot?.tokens ?? []).map((option, index) => (
              <option key={option.address} value={index}>
                {option.symbol}
              </option>
            ))}
          </select>
        </Field>
        <Field label="Amount">
          <input
            inputMode="decimal"
            value={amount}
            onChange={(event) => {
              setAmount(event.target.value);
            }}
          />
        </Field>
      </div>
      <SubmitButton blocked={raw === null || raw === 0n} primary={false}>
        Mint
      </SubmitButton>
    </form>
  );
}
