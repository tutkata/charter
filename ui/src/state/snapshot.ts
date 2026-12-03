import { BaseError, ContractFunctionRevertedError, erc20Abi, isAddressEqual, type Address, type Hex } from "viem";

import { ACTOR_LABELS, publicClient, walletClient } from "../chain/clients";
import { describeFailure } from "../chain/errors";
import type { PoolKey } from "../chain/pool-key";
import {
  adjustablePolicyAbi,
  hookAbi,
  libraryEventsAbi,
  oracleAbi,
  poolManagerAbi,
  sharesAbi,
  stateViewAbi,
  staticPolicyAbi,
  vaultAbi,
} from "../generated/abis";
import { deployment } from "../generated/deployment";

import {
  MARKET_STATUSES,
  type ActorState,
  type EpochRecord,
  type NavState,
  type PolicyState,
  type PoolState,
  type ReferenceState,
  type Snapshot,
  type StrategyState,
  type TokenInfo,
} from "./types";

// Token and share metadata never changes once deployed.
const tokenCache = new Map<Address, TokenInfo>();
const shareNameCache = new Map<Address, { name: string; symbol: string }>();

/** Anvil's unlocked accounts that the deployment funded, in order. */
export async function readActorAddresses(): Promise<Address[]> {
  const accounts = await walletClient.getAddresses();
  return accounts.slice(0, ACTOR_LABELS.length);
}

/** True if the generated addresses point at a live deployment on the connected chain. */
export async function isDeployed(): Promise<boolean> {
  const code = await publicClient.getCode({ address: deployment.vault });
  return code !== undefined && code !== "0x";
}

/** Reads everything the UI shows, all at one block so the numbers agree with each other. */
export async function readSnapshot(actorAddresses: readonly Address[]): Promise<Snapshot> {
  const block = await publicClient.getBlock();
  const blockNumber = block.number;

  const [tokens, records, initializations, strategyCount] = await Promise.all([
    Promise.all(deployment.tokens.map(readToken)),
    readRecords(blockNumber),
    publicClient.getContractEvents({
      address: deployment.poolManager,
      abi: poolManagerAbi,
      eventName: "Initialize",
      fromBlock: 0n,
      toBlock: blockNumber,
      strict: true,
    }),
    publicClient.readContract({ address: deployment.vault, abi: vaultAbi, functionName: "strategyCount", blockNumber }),
  ]);

  const charterPools = initializations.filter((log) => isAddressEqual(log.args.hooks, deployment.hook));
  const strategyIds = Array.from({ length: Number(strategyCount) }, (_, index) => BigInt(index + 1));

  const [pools, strategies, actors] = await Promise.all([
    Promise.all(
      charterPools.map((log) => {
        const { id, currency0, currency1, fee, tickSpacing, hooks } = log.args;
        return readPool(id, { currency0, currency1, fee, tickSpacing, hooks }, blockNumber);
      }),
    ),
    Promise.all(strategyIds.map((id) => readStrategy(id, actorAddresses, records.get(id) ?? [], blockNumber))),
    Promise.all(actorAddresses.map((address, index) => readActor(address, index, tokens, blockNumber))),
  ]);

  return { blockNumber, timestamp: Number(block.timestamp), tokens, pools, strategies, actors };
}

async function readToken(address: Address): Promise<TokenInfo> {
  const cached = tokenCache.get(address);
  if (cached) return cached;
  const [symbol, decimals] = await Promise.all([
    publicClient.readContract({ address, abi: erc20Abi, functionName: "symbol" }),
    publicClient.readContract({ address, abi: erc20Abi, functionName: "decimals" }),
  ]);
  const token = { address, symbol, decimals };
  tokenCache.set(address, token);
  return token;
}

async function readPool(id: Hex, key: PoolKey, blockNumber: bigint): Promise<PoolState> {
  const [token0, token1, slot0, liquidity, config, reference] = await Promise.all([
    readToken(key.currency0),
    readToken(key.currency1),
    publicClient.readContract({
      address: deployment.stateView,
      abi: stateViewAbi,
      functionName: "getSlot0",
      args: [id],
      blockNumber,
    }),
    publicClient.readContract({
      address: deployment.stateView,
      abi: stateViewAbi,
      functionName: "getLiquidity",
      args: [id],
      blockNumber,
    }),
    publicClient.readContract({
      address: deployment.hook,
      abi: hookAbi,
      functionName: "poolConfig",
      args: [id],
      blockNumber,
    }),
    readReference(id, blockNumber),
  ]);
  return {
    id,
    key,
    token0,
    token1,
    quoteIsToken0: config.quoteIsToken0,
    maxTier: config.maxTier,
    maxReferenceAge: config.maxReferenceAge,
    baseCapacity: config.baseCapacity,
    maxBountyPerEpoch: config.maxBountyPerEpoch,
    feeWaitEpochs: config.feeWaitEpochs,
    policyAddress: config.policy,
    policy: await readPolicy(config.policy, blockNumber),
    sqrtPriceX96: slot0[0],
    tick: slot0[1],
    liquidity,
    reference,
  };
}

/** The oracle reverts until a first price is posted for the pool; that state is shown, not an error. */
async function readReference(id: Hex, blockNumber: bigint): Promise<ReferenceState | null> {
  try {
    const reference = await publicClient.readContract({
      address: deployment.oracle,
      abi: oracleAbi,
      functionName: "getReference",
      args: [id],
      blockNumber,
    });
    return {
      sqrtPriceX96: reference.sqrtPriceX96,
      tick: reference.tick,
      status: MARKET_STATUSES[reference.status] ?? "Unknown",
      updatedAt: Number(reference.updatedAt),
      lastOpenAt: Number(reference.lastOpenAt),
    };
  } catch (error) {
    if (isContractRevert(error)) return null;
    throw error;
  }
}

async function readPolicy(policy: Address, blockNumber: bigint): Promise<PolicyState> {
  if (isAddressEqual(policy, deployment.adjustablePolicy)) {
    const [fee, halted] = await Promise.all([
      publicClient.readContract({ address: policy, abi: adjustablePolicyAbi, functionName: "fee", blockNumber }),
      publicClient.readContract({ address: policy, abi: adjustablePolicyAbi, functionName: "halted", blockNumber }),
    ]);
    return { kind: "adjustable", fee, halted };
  }
  if (isAddressEqual(policy, deployment.staticPolicy)) {
    const fee = await publicClient.readContract({
      address: policy,
      abi: staticPolicyAbi,
      functionName: "fee",
      blockNumber,
    });
    return { kind: "static", fee };
  }
  return { kind: "unknown" };
}

/** Every epoch any strategy has closed, by strategy id, oldest first. The vault logs them; it stores none. */
async function readRecords(blockNumber: bigint): Promise<Map<bigint, EpochRecord[]>> {
  const closes = await publicClient.getContractEvents({
    address: deployment.vault,
    abi: libraryEventsAbi,
    eventName: "EpochClosed",
    fromBlock: 0n,
    toBlock: blockNumber,
    strict: true,
  });
  const byStrategy = new Map<bigint, EpochRecord[]>();
  for (const { args } of closes) {
    const { record } = args;
    const entry: EpochRecord = {
      epoch: args.epoch,
      closedAt: Number(record.closedAt),
      refSqrtPriceX96: record.refSqrtPriceX96,
      navPerShare: record.navPerShare,
      hodlPerShare: record.hodlPerShare,
      excess: args.excess,
      excessIndex: record.excessIndex,
      feeShares: record.feeShares,
      rebalances: record.rebalances,
      tier: record.tier,
    };
    byStrategy.set(args.id, [...(byStrategy.get(args.id) ?? []), entry]);
  }
  return byStrategy;
}

async function readStrategy(
  id: bigint,
  actors: readonly Address[],
  records: EpochRecord[],
  blockNumber: bigint,
): Promise<StrategyState> {
  const vault = { address: deployment.vault, abi: vaultAbi, blockNumber } as const;
  const [strategy, charter, positions, capacity, totals, nav] = await Promise.all([
    publicClient.readContract({ ...vault, functionName: "strategy", args: [id] }),
    publicClient.readContract({ ...vault, functionName: "charterOf", args: [id] }),
    publicClient.readContract({ ...vault, functionName: "positionsOf", args: [id] }),
    publicClient.readContract({ ...vault, functionName: "capacityOf", args: [id] }),
    publicClient.readContract({ ...vault, functionName: "totalAmounts", args: [id] }),
    readNav(id, blockNumber),
  ]);
  const shares = { address: strategy.shares, abi: sharesAbi, blockNumber } as const;
  const [meta, supply, holdings] = await Promise.all([
    readShareName(strategy.shares),
    publicClient.readContract({ ...shares, functionName: "totalSupply" }),
    Promise.all(
      actors.map((actor) => publicClient.readContract({ ...shares, functionName: "balanceOf", args: [actor] })),
    ),
  ]);
  return {
    id,
    poolId: strategy.poolId,
    name: meta.name,
    symbol: meta.symbol,
    shares: strategy.shares,
    curator: strategy.curator,
    creator: strategy.creator,
    charterHash: strategy.charterHash,
    nonce: strategy.nonce,
    lastRebalanceAt: Number(strategy.lastRebalanceAt),
    epochStart: Number(strategy.epochStart),
    rebalancesThisEpoch: strategy.rebalancesThisEpoch,
    epoch: strategy.epoch,
    excessIndex: strategy.excessIndex,
    highWaterMark: strategy.highWaterMark,
    peakIndex: strategy.peakIndex,
    feeEscrow: strategy.feeEscrow,
    start0: strategy.start0,
    start1: strategy.start1,
    startSupply: strategy.startSupply,
    records,
    idle0: strategy.idle0,
    idle1: strategy.idle1,
    tier: strategy.tier,
    safeMode: strategy.safeMode,
    charter,
    positions: positions.map((position) => ({ ...position })),
    supply,
    total0: totals[0],
    total1: totals[1],
    capacity,
    nav,
    holdings,
  };
}

/** The vault refuses to mark a strategy when the reference is missing or stale; the reason is kept. */
async function readNav(id: bigint, blockNumber: bigint): Promise<NavState> {
  try {
    const value = await publicClient.readContract({
      address: deployment.vault,
      abi: vaultAbi,
      functionName: "navOf",
      args: [id],
      blockNumber,
    });
    return { ok: true, value };
  } catch (error) {
    if (isContractRevert(error)) return { ok: false, reason: describeFailure(error) };
    throw error;
  }
}

async function readShareName(shares: Address): Promise<{ name: string; symbol: string }> {
  const cached = shareNameCache.get(shares);
  if (cached) return cached;
  const [name, symbol] = await Promise.all([
    publicClient.readContract({ address: shares, abi: sharesAbi, functionName: "name" }),
    publicClient.readContract({ address: shares, abi: sharesAbi, functionName: "symbol" }),
  ]);
  const meta = { name, symbol };
  shareNameCache.set(shares, meta);
  return meta;
}

async function readActor(
  address: Address,
  index: number,
  tokens: readonly TokenInfo[],
  blockNumber: bigint,
): Promise<ActorState> {
  const balances = await Promise.all(
    tokens.map((token) =>
      publicClient.readContract({
        address: token.address,
        abi: erc20Abi,
        functionName: "balanceOf",
        args: [address],
        blockNumber,
      }),
    ),
  );
  return { address, label: ACTOR_LABELS[index] ?? `Account ${String(index)}`, balances };
}

function isContractRevert(error: unknown): boolean {
  return (
    error instanceof BaseError &&
    error.walk((cause) => cause instanceof ContractFunctionRevertedError) instanceof ContractFunctionRevertedError
  );
}
