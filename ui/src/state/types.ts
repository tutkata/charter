import type { Address, Hex, ReadContractReturnType } from "viem";

import type { PoolKey } from "../chain/pool-key";
import type { vaultAbi } from "../generated/abis";

export interface TokenInfo {
  address: Address;
  symbol: string;
  decimals: number;
}

/** Index is the on-chain enum value of `MarketStatus`. */
export const MARKET_STATUSES = ["Unknown", "Closed", "Open"] as const;
export type MarketStatus = (typeof MARKET_STATUSES)[number];

export interface ReferenceState {
  sqrtPriceX96: bigint;
  tick: number;
  status: MarketStatus;
  updatedAt: number;
  lastOpenAt: number;
}

export type PolicyState =
  { kind: "adjustable"; fee: number; halted: boolean } | { kind: "static"; fee: number } | { kind: "unknown" };

export interface PoolState {
  id: Hex;
  key: PoolKey;
  token0: TokenInfo;
  token1: TokenInfo;
  quoteIsToken0: boolean;
  maxTier: number;
  maxReferenceAge: number;
  baseCapacity: bigint;
  /** The most a strategy on this pool may pay executors in one epoch, in the quote token. */
  maxBountyPerEpoch: bigint;
  /** Closes a gain must outlast before a strategy on this pool mints its performance fee. */
  feeWaitEpochs: number;
  policyAddress: Address;
  policy: PolicyState;
  sqrtPriceX96: bigint;
  tick: number;
  /** Liquidity in range at the current price. */
  liquidity: bigint;
  /** Null until the oracle has posted a first price for this pool. */
  reference: ReferenceState | null;
}

export interface PositionState {
  tickLower: number;
  tickUpper: number;
  liquidity: bigint;
}

export type CharterState = ReadContractReturnType<typeof vaultAbi, "charterOf">;

export type NavState = { ok: true; value: bigint } | { ok: false; reason: string };

/** One closed epoch of a strategy's track record, as the vault logged it. Indexes are 1e18-scaled. */
export interface EpochRecord {
  /** The epoch's number, counted from 1. */
  epoch: number;
  closedAt: number;
  refSqrtPriceX96: bigint;
  /** One share in whole quote tokens, before any fee shares. */
  navPerShare: bigint;
  /** The start-of-epoch inventory behind one share, at the same price. */
  hodlPerShare: bigint;
  /** This epoch alone: value per share over holding's value per share. */
  excess: bigint;
  /** Cumulative, net of performance fees paid and in escrow. */
  excessIndex: bigint;
  /** Shares paid to the curator and the protocol at this close. */
  feeShares: bigint;
  rebalances: number;
  tier: number;
}

export interface StrategyState {
  id: bigint;
  poolId: Hex;
  name: string;
  symbol: string;
  shares: Address;
  curator: Address;
  /** Who opened the strategy. They or the curator make its first deposit. */
  creator: Address;
  /** Hash of the charter directives must be signed under. */
  charterHash: Hex;
  /** The nonce the next directive must carry. */
  nonce: bigint;
  /** When a directive last ran; 0 if none has. */
  lastRebalanceAt: number;
  /** When the current epoch began; 0 until the first deposit. */
  epochStart: number;
  rebalancesThisEpoch: number;
  /** Epochs closed so far. */
  epoch: number;
  /** Cumulative return over holding, 1e18-scaled; 0 until the first deposit. */
  excessIndex: bigint;
  highWaterMark: bigint;
  peakIndex: bigint;
  /** Shares the vault holds for a performance fee that is earned so far and not yet due. */
  feeEscrow: bigint;
  /** What the current epoch began with: holding this inventory is the benchmark. */
  start0: bigint;
  start1: bigint;
  /** Share supply at that moment; 0 until the first deposit. */
  startSupply: bigint;
  /** Closed epochs, oldest first. */
  records: EpochRecord[];
  idle0: bigint;
  idle1: bigint;
  tier: number;
  safeMode: boolean;
  charter: CharterState;
  positions: PositionState[];
  supply: bigint;
  /** Idle plus positions at the pool's current price, uncollected fees excluded. */
  total0: bigint;
  total1: bigint;
  capacity: bigint;
  /** Value at the oracle reference, or why the vault cannot mark it right now. */
  nav: NavState;
  /** Shares held by each actor, in the order of `Snapshot.actors`. */
  holdings: bigint[];
}

export interface ActorState {
  address: Address;
  label: string;
  /** Balance of each token, in the order of `Snapshot.tokens`. */
  balances: bigint[];
}

export interface Snapshot {
  blockNumber: bigint;
  timestamp: number;
  tokens: TokenInfo[];
  pools: PoolState[];
  strategies: StrategyState[];
  actors: ActorState[];
}
