import { useState, type ReactNode, type SubmitEvent } from "react";

import { Field } from "../components/field";
import { SubmitButton } from "../components/submit-button";
import { parseAmount } from "../chain/units";
import { useChain } from "../state/chain-context";
import type { PoolState } from "../state/types";

import { swap } from "./calls";

/** Trades against the selected pool as the acting account, the way an outside trader would. */
export function TradePanel({ pool }: { pool: PoolState | null }): ReactNode {
  if (!pool) return <p className="empty">Create a pool first.</p>;
  return <TradeForm pool={pool} />;
}

function TradeForm({ pool }: { pool: PoolState }): ReactNode {
  const { run } = useChain();
  const [sellsToken0, setSellsToken0] = useState(true);
  const [amount, setAmount] = useState("");
  const sold = sellsToken0 ? pool.token0 : pool.token1;
  const bought = sellsToken0 ? pool.token1 : pool.token0;
  const amountIn = parseAmount(amount, sold.decimals);

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (amountIn === null || amountIn === 0n) return;
    void run({
      title: `Sell ${amount} ${sold.symbol} for ${bought.symbol}`,
      calls: [swap(pool.key, sellsToken0, amountIn)],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <p className="muted">
        An exact-input swap with no price limit. The hook charges the policy's fee, and reverts the swap if the policy
        halts or the oracle has no price.
      </p>
      <Field label="Direction">
        <select
          value={sellsToken0 ? "0" : "1"}
          onChange={(event) => {
            setSellsToken0(event.target.value === "0");
          }}
        >
          <option value="0">
            Sell {pool.token0.symbol} for {pool.token1.symbol}
          </option>
          <option value="1">
            Sell {pool.token1.symbol} for {pool.token0.symbol}
          </option>
        </select>
      </Field>
      <Field label={`Amount of ${sold.symbol} to sell`}>
        <input
          inputMode="decimal"
          value={amount}
          onChange={(event) => {
            setAmount(event.target.value);
          }}
        />
      </Field>
      <SubmitButton blocked={amountIn === null || amountIn === 0n}>Swap</SubmitButton>
    </form>
  );
}
