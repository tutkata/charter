import { publicClient } from "../chain/clients";
import { DYNAMIC_FEE_FLAG, poolIdOf, type PoolKey } from "../chain/pool-key";
import { parseAmount, sqrtPriceFromPrice } from "../chain/units";
import { stateViewAbi } from "../generated/abis";
import { deployment } from "../generated/deployment";
import type { ActionRequest } from "../state/chain-context";
import type { Snapshot } from "../state/types";

import { createPool, createStrategy, postReference, rebalance, seed } from "./calls";
import {
  DEFAULT_BOUNTY_LIMIT,
  DEFAULT_FEE_WAIT,
  DEFAULT_PRICE,
  DEFAULT_TICK_SPACING,
  PRESET_HALF_WIDTH,
  defaultCharter,
  pickQuote,
  rangeAround,
  sortTokens,
} from "./defaults";

const MARKET_OPEN = 2;
const DEPLOYER = 0;
const ALICE = 1;
const CURATOR = 3;
/** Seed sizes in whole tokens: equal value at the starting price of 100. */
const SEED_BASE = "500";
const SEED_QUOTE = "50000";
const CAPACITY_QUOTE = "1000000";

type Run = (request: ActionRequest) => Promise<boolean>;

/**
 * Builds a working setup one action at a time, each sent by the actor who would send it:
 * a first oracle price, a pool, a strategy, a first deposit and one range. Stops at the first refusal.
 */
export async function quickStart(snapshot: Snapshot, run: Run): Promise<void> {
  const tokens = sortTokens(snapshot.tokens);
  const deployer = snapshot.actors[DEPLOYER];
  const alice = snapshot.actors[ALICE];
  const curator = snapshot.actors[CURATOR];
  if (!tokens || !deployer || !alice || !curator) return;

  const [token0, token1] = tokens;
  const quote = pickQuote(token0, token1);
  const quoteIsToken0 = quote.address === token0.address;
  const base = quoteIsToken0 ? token1 : token0;
  const sqrtPrice = sqrtPriceFromPrice(DEFAULT_PRICE, {
    decimals0: token0.decimals,
    decimals1: token1.decimals,
    quoteIsToken0,
  });
  const capacity = parseAmount(CAPACITY_QUOTE, quote.decimals);
  const bountyLimit = parseAmount(DEFAULT_BOUNTY_LIMIT, quote.decimals);
  const seedBase = parseAmount(SEED_BASE, base.decimals);
  const seedQuote = parseAmount(SEED_QUOTE, quote.decimals);
  if (sqrtPrice === null || capacity === null || bountyLimit === null || seedBase === null || seedQuote === null) {
    return;
  }

  const key: PoolKey = {
    currency0: token0.address,
    currency1: token1.address,
    fee: DYNAMIC_FEE_FLAG,
    tickSpacing: DEFAULT_TICK_SPACING,
    hooks: deployment.hook,
  };
  const poolId = poolIdOf(key);
  const strategyId = BigInt(snapshot.strategies.length + 1);

  const posted = await run({
    title: `Post the first reference price: ${DEFAULT_PRICE}, market open`,
    from: deployer.address,
    calls: [postReference(poolId, sqrtPrice, MARKET_OPEN)],
  });
  if (!posted) return;

  const created = await run({
    title: `Create the ${base.symbol}/${quote.symbol} pool at ${DEFAULT_PRICE}`,
    from: deployer.address,
    calls: [
      createPool(key, sqrtPrice, {
        policy: deployment.adjustablePolicy,
        quoteIsToken0,
        maxTier: 8,
        maxReferenceAge: 3_600,
        baseCapacity: capacity,
        maxBountyPerEpoch: bountyLimit,
        feeWaitEpochs: DEFAULT_FEE_WAIT,
      }),
    ],
  });
  if (!created) return;

  const opened = await run({
    title: "Create the strategy Careful",
    // Only a strategy's creator or its curator may make its first deposit, and Alice makes it below.
    from: alice.address,
    calls: [
      createStrategy(key, defaultCharter(DEFAULT_TICK_SPACING, quote.decimals), curator.address, "Careful", "CARE"),
    ],
  });
  if (!opened) return;

  const seeded = await run({
    title: `Seed it with ${SEED_BASE} ${base.symbol} and ${SEED_QUOTE} ${quote.symbol}`,
    from: alice.address,
    calls: [
      seed(strategyId, quoteIsToken0 ? seedQuote : seedBase, quoteIsToken0 ? seedBase : seedQuote, alice.address),
    ],
  });
  if (!seeded) return;

  const slot0 = await publicClient.readContract({
    address: deployment.stateView,
    abi: stateViewAbi,
    functionName: "getSlot0",
    args: [poolId],
  });
  await run({
    title: "Place everything in one range around the price",
    from: curator.address,
    calls: [rebalance(strategyId, [rangeAround(slot0[1], DEFAULT_TICK_SPACING, PRESET_HALF_WIDTH)])],
  });
}
