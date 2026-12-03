import { useEffect, useState, type ReactNode, type SubmitEvent } from "react";
import { formatUnits } from "viem";

import { Field } from "../../components/field";
import { SubmitButton } from "../../components/submit-button";
import { publicClient } from "../../chain/clients";
import { describeFailure } from "../../chain/errors";
import { formatAmount, formatFee, formatPrice, parseAmount, priceFromSqrt } from "../../chain/units";
import { swapRouterAbi } from "../../generated/abis";
import { deployment } from "../../generated/deployment";
import { useChain } from "../../state/chain-context";
import { baseToken, quoteToken, shapeOf } from "../../state/labels";
import type { ActorState, PoolState, TokenInfo } from "../../state/types";
import { openLimit, swapArgs, swapWithLimit, type SwapRequest } from "../calls";
import { explainFailure } from "../explain";
import { formatSignedPercent, walletBalance } from "../format";

/** What the router says a swap would do, for the request it was asked about. */
type Quote =
  | { kind: "none" }
  | { kind: "loading" }
  | { kind: "quoted"; key: string; paid: bigint; received: bigint }
  | { kind: "refused"; key: string; reason: string };

const HALF_WORD = 128n;

/** The trader's screen: swap against the pool, at the fee the hook takes from the pool's policy. */
export function TradeScreen({ pool }: { pool: PoolState }): ReactNode {
  const { snapshot, actorIndex } = useChain();
  const actor = snapshot?.actors[actorIndex];
  if (!snapshot || !actor) return null;
  return (
    <section className="card" aria-label="Swap">
      <div className="card-header">
        <h2>Swap</h2>
        <span className="label">
          Fee {pool.policy.kind === "unknown" ? "set by policy" : formatFee(pool.policy.fee)} · {actor.label}
        </span>
      </div>
      {pool.policy.kind === "adjustable" && pool.policy.halted ? (
        <p className="notice" data-tone="critical">
          The pool's policy has halted swaps. The hook refuses every swap until the policy reopens them.
        </p>
      ) : null}
      <SwapForm pool={pool} actor={actor} tokens={snapshot.tokens} />
      <Arbitrage pool={pool} actor={actor} tokens={snapshot.tokens} />
      <p className="muted">
        On every swap the Charter hook asks the pool's policy for the fee, and stops the swap if the policy halts
        trading. Fees stay in the pool for the strategies whose ranges the trade crossed. Swaps here go through Uniswap
        v4's test router.
      </p>
    </section>
  );
}

interface SwapProps {
  pool: PoolState;
  actor: ActorState;
  tokens: readonly TokenInfo[];
}

function SwapForm({ pool, actor, tokens }: SwapProps): ReactNode {
  const { snapshot, run } = useChain();
  const base = baseToken(pool);
  const quote = quoteToken(pool);
  const [sellsBase, setSellsBase] = useState(false);
  const [amount, setAmount] = useState("");
  const [quoted, setQuoted] = useState<Quote>({ kind: "none" });
  const blockNumber = snapshot?.blockNumber;

  const sold = sellsBase ? base : quote;
  const bought = sellsBase ? quote : base;
  const zeroForOne = sold.address === pool.token0.address;
  const parsed = parseAmount(amount, sold.decimals);
  const amountIn = parsed !== null && parsed > 0n ? parsed : null;
  const account = actor.address;
  const poolKey = pool.key;
  const key = `${String(zeroForOne)}-${String(amountIn)}`;

  // A dry run of the swap itself, through the hook: the fee and any halt are the real ones.
  useEffect(() => {
    if (amountIn === null) return undefined;
    let current = true;
    const request: SwapRequest = {
      key: poolKey,
      zeroForOne,
      amountIn,
      sqrtPriceLimitX96: openLimit(zeroForOne),
    };
    publicClient
      .simulateContract({
        account,
        address: deployment.swapRouter,
        abi: swapRouterAbi,
        functionName: "swap",
        args: swapArgs(request),
      })
      .then(({ result }) => {
        // A BalanceDelta packs token0's change in its upper half and token1's in its lower, from the swapper's side.
        const delta0 = result >> HALF_WORD;
        const delta1 = BigInt.asIntN(Number(HALF_WORD), result);
        const [paid, received] = zeroForOne ? [-delta0, delta1] : [-delta1, delta0];
        if (current) setQuoted({ kind: "quoted", key, paid, received });
      })
      .catch((error: unknown) => {
        if (current) setQuoted({ kind: "refused", key, reason: describeFailure(error) });
      });
    return () => {
      current = false;
    };
  }, [poolKey, zeroForOne, amountIn, account, key, blockNumber]);

  const shown: Quote =
    amountIn === null
      ? { kind: "none" }
      : quoted.kind !== "none" && quoted.kind !== "loading" && quoted.key === key
        ? quoted
        : { kind: "loading" };

  const onSubmit = (event: SubmitEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (amountIn === null) return;
    void run({
      title: `Swap ${amount} ${sold.symbol} for ${bought.symbol}`,
      calls: [swapWithLimit({ key: poolKey, zeroForOne, amountIn, sqrtPriceLimitX96: openLimit(zeroForOne) })],
    });
  };

  return (
    <form className="stack" onSubmit={onSubmit}>
      <div className="tabs" role="tablist" aria-label="Direction">
        {[false, true].map((entry) => (
          <button
            key={String(entry)}
            type="button"
            role="tab"
            className="tab"
            aria-selected={sellsBase === entry}
            onClick={() => {
              setSellsBase(entry);
            }}
          >
            {entry ? `Sell ${base.symbol}` : `Buy ${base.symbol}`}
          </button>
        ))}
      </div>
      <Field
        label={`You pay (${sold.symbol})`}
        hint={`Wallet: ${formatAmount(walletBalance(actor, tokens, sold.address), sold.decimals, 2)} ${sold.symbol}`}
      >
        <input
          inputMode="decimal"
          placeholder="0.00"
          value={amount}
          onChange={(event) => {
            setAmount(event.target.value);
          }}
        />
      </Field>
      <SwapQuote pool={pool} quote={shown} sold={sold} bought={bought} sellsBase={sellsBase} />
      <SubmitButton blocked={amountIn === null}>Swap</SubmitButton>
    </form>
  );
}

interface SwapQuoteProps {
  pool: PoolState;
  quote: Quote;
  sold: TokenInfo;
  bought: TokenInfo;
  sellsBase: boolean;
}

function SwapQuote({ pool, quote, sold, bought, sellsBase }: SwapQuoteProps): ReactNode {
  if (quote.kind === "none") return <p className="muted">Enter an amount to see the quote.</p>;
  if (quote.kind === "loading") return <p className="muted">Asking the pool…</p>;
  if (quote.kind === "refused") {
    return (
      <p className="form-error" role="alert">
        <code>{quote.reason}</code> {explainFailure(quote.reason) ?? ""}
      </p>
    );
  }
  // Display only: the rate as a decimal, in quote tokens per base token.
  const paid = Number(formatUnits(quote.paid, sold.decimals));
  const received = Number(formatUnits(quote.received, bought.decimals));
  const rate = sellsBase ? received / paid : paid / received;
  const oracle = pool.reference ? priceFromSqrt(pool.reference.sqrtPriceX96, shapeOf(pool)) : null;
  return (
    <dl className="quote" aria-live="polite">
      <div>
        <dt>You receive</dt>
        <dd>
          {formatAmount(quote.received, bought.decimals, 6)} {bought.symbol}
        </dd>
      </div>
      <div>
        <dt>Rate, fee included</dt>
        <dd>
          {formatPrice(rate)} {quoteToken(pool).symbol} per {baseToken(pool).symbol}
        </dd>
      </div>
      {oracle !== null && Number.isFinite(rate) ? (
        <div>
          <dt>Against the oracle price</dt>
          <dd>{formatSignedPercent(rate / oracle - 1)}</dd>
        </div>
      ) : null}
    </dl>
  );
}

/** One trade that takes the pool to the oracle price: what an arbitrageur does when the two drift apart. */
function Arbitrage({ pool, actor, tokens }: SwapProps): ReactNode {
  const { run, busy } = useChain();
  const reference = pool.reference;
  if (!reference || reference.sqrtPriceX96 === pool.sqrtPriceX96) return null;
  // v4 prices are token1 per token0, so selling token0 moves the price down.
  const zeroForOne = pool.sqrtPriceX96 > reference.sqrtPriceX96;
  const sold = zeroForOne ? pool.token0 : pool.token1;
  const balance = walletBalance(actor, tokens, sold.address);
  const target = formatPrice(priceFromSqrt(reference.sqrtPriceX96, shapeOf(pool)));
  return (
    <div className="row">
      <button
        type="button"
        disabled={busy !== null || balance === 0n}
        onClick={() => {
          void run({
            title: `Arbitrage: trade the pool to the oracle price of ${target}`,
            calls: [
              swapWithLimit({
                key: pool.key,
                zeroForOne,
                amountIn: balance,
                sqrtPriceLimitX96: reference.sqrtPriceX96,
              }),
            ],
          });
        }}
      >
        Trade the pool to the oracle price
      </button>
      <span className="muted">
        Sells {sold.symbol} until the pool reaches {target}, as an arbitrageur would.
      </span>
    </div>
  );
}
