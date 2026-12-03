import type { ReactNode } from "react";

import { Chip, type Tone } from "../components/chip";
import {
  formatAmount,
  formatDuration,
  formatFee,
  formatLiquidity,
  formatPrice,
  priceFromSqrt,
  type PairShape,
} from "../chain/units";
import { baseToken, quoteToken, shapeOf } from "../state/labels";
import type { MarketStatus, PoolState } from "../state/types";

interface PoolSummaryProps {
  pool: PoolState;
  /** Chain time, to age the reference. */
  now: number;
}

const STATUS_TONES: Record<MarketStatus, Tone> = { Open: "good", Closed: "neutral", Unknown: "warning" };

/** The pool's headline numbers: where it trades, where the oracle says it should, and what a swap costs. */
export function PoolSummary({ pool, now }: PoolSummaryProps): ReactNode {
  const shape = shapeOf(pool);
  const quote = quoteToken(pool);
  const unit = `${quote.symbol} per ${baseToken(pool).symbol}`;
  const reference = pool.reference;
  const age = reference ? Math.max(now - reference.updatedAt, 0) : 0;
  // The vault treats an open-market price older than this as unusable; a closed market's last price never expires.
  const stale = reference?.status === "Open" && age > pool.maxReferenceAge;

  return (
    <div className="tiles">
      <div className="tile">
        <span className="tile-label">Pool price</span>
        <span className="tile-value">{formatPrice(priceFromSqrt(pool.sqrtPriceX96, shape))}</span>
        <span className="tile-note">
          {unit}, tick {pool.tick}
        </span>
      </div>

      <div className="tile">
        <span className="tile-label">Oracle reference</span>
        <span className="tile-value">
          {reference ? formatPrice(priceFromSqrt(reference.sqrtPriceX96, shape)) : "Not posted"}
        </span>
        {reference ? (
          <span className="tile-note">
            <Chip tone={STATUS_TONES[reference.status]}>{reference.status}</Chip>
            {stale ? <Chip tone="critical">Stale</Chip> : null}
            updated {formatDuration(age)} ago
          </span>
        ) : (
          <span className="tile-note">Swaps and deposits revert until a price is posted.</span>
        )}
      </div>

      <div className="tile">
        <span className="tile-label">Pool against reference</span>
        <span className="tile-value">
          {reference ? gapPercent(pool.sqrtPriceX96, reference.sqrtPriceX96, shape) : "–"}
        </span>
        <span className="tile-note">
          {reference ? `${String(Math.abs(pool.tick - reference.tick))} ticks apart` : "No reference to compare with."}
        </span>
      </div>

      <div className="tile">
        <span className="tile-label">Swap fee</span>
        <span className="tile-value">{pool.policy.kind === "unknown" ? "–" : formatFee(pool.policy.fee)}</span>
        <span className="tile-note">
          {pool.policy.kind === "adjustable"
            ? "Adjustable test policy"
            : pool.policy.kind === "static"
              ? "Static policy"
              : "Unknown policy"}
          {pool.policy.kind === "adjustable" && pool.policy.halted ? <Chip tone="critical">Swaps halted</Chip> : null}
        </span>
      </div>

      <div className="tile">
        <span className="tile-label">Liquidity in range</span>
        <span className="tile-value">{formatLiquidity(pool.liquidity)}</span>
        <span className="tile-note">At the pool price, all strategies.</span>
      </div>

      <div className="tile">
        <span className="tile-label">Base capacity</span>
        <span className="tile-value">{formatAmount(pool.baseCapacity, quote.decimals, 0)}</span>
        <span className="tile-note">
          {quote.symbol} per strategy at tier 0, up to tier {pool.maxTier}
        </span>
      </div>

      <div className="tile">
        <span className="tile-label">Bounty limit</span>
        <span className="tile-value">{formatAmount(pool.maxBountyPerEpoch, quote.decimals)}</span>
        <span className="tile-note">{quote.symbol} per strategy per epoch, paid to executors</span>
      </div>

      <div className="tile">
        <span className="tile-label">Fee wait</span>
        <span className="tile-value">{pool.feeWaitEpochs === 0 ? "None" : String(pool.feeWaitEpochs)}</span>
        <span className="tile-note">
          {pool.feeWaitEpochs === 0
            ? "A performance fee is paid at the close that earns it"
            : "Closes a gain must outlast before its performance fee is paid"}
        </span>
      </div>
    </div>
  );
}

/** Display only: how far the pool price sits above or below the reference, in percent. */
function gapPercent(poolSqrtPrice: bigint, referenceSqrtPrice: bigint, shape: PairShape): string {
  const gap = (priceFromSqrt(poolSqrtPrice, shape) / priceFromSqrt(referenceSqrtPrice, shape) - 1) * 100;
  const rounded = gap.toFixed(2);
  // Avoids a signed zero such as "-0.00%".
  if (Number(rounded) === 0) return "0.00%";
  return `${gap > 0 ? "+" : ""}${rounded}%`;
}
