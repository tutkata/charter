import { encodeFunctionData, parseAbi, zeroHash, type Address, type Hex } from "viem";

import type { PoolKey } from "../chain/pool-key";
import type { Call } from "../chain/send";
import {
  adjustablePolicyAbi,
  hookAbi,
  liquidityRouterAbi,
  oracleAbi,
  poolManagerAbi,
  sharesAbi,
  swapRouterAbi,
  vaultAbi,
} from "../generated/abis";
import { deployment } from "../generated/deployment";
import type { CharterState } from "../state/types";

// The test tokens let anyone mint.
const MINT_ABI = parseAbi(["function mint(address to, uint256 value)"]);

// TickMath.MIN_SQRT_PRICE + 1 and MAX_SQRT_PRICE - 1: with these limits only the amount bounds a swap.
const MIN_PRICE_LIMIT = 4295128740n;
const MAX_PRICE_LIMIT = 1461446703485210103287273052203988822378723970341n;

const NO_HOOK_DATA = "0x";
/** Liquidity an outsider tries to add in the guard test. The hook rejects it whatever the size. */
const OUTSIDER_LIQUIDITY = 10n ** 15n;

export interface PoolParams {
  policy: Address;
  quoteIsToken0: boolean;
  maxTier: number;
  maxReferenceAge: number;
  baseCapacity: bigint;
  /** The most a strategy may pay executors in one epoch, in the quote token's smallest unit. */
  maxBountyPerEpoch: bigint;
  /** Closes a gain must outlast before a strategy on the pool mints its performance fee. Zero pays at once. */
  feeWaitEpochs: number;
}

export interface RangeInput {
  tickLower: number;
  tickUpper: number;
  share0Bps: number;
  share1Bps: number;
}

export function createPool(key: PoolKey, sqrtPriceX96: bigint, params: PoolParams): Call {
  return {
    to: deployment.hook,
    data: encodeFunctionData({
      abi: hookAbi,
      functionName: "createPool",
      args: [key, sqrtPriceX96, { oracle: deployment.oracle, ...params }],
    }),
  };
}

export function postReference(poolId: Hex, sqrtPriceX96: bigint, status: number): Call {
  return {
    to: deployment.oracle,
    data: encodeFunctionData({ abi: oracleAbi, functionName: "post", args: [poolId, sqrtPriceX96, status] }),
  };
}

export function setMarketStatus(poolId: Hex, status: number): Call {
  return {
    to: deployment.oracle,
    data: encodeFunctionData({ abi: oracleAbi, functionName: "setStatus", args: [poolId, status] }),
  };
}

export function setPolicy(policy: Address, feePips: number, halted: boolean): Call {
  return {
    to: policy,
    data: encodeFunctionData({ abi: adjustablePolicyAbi, functionName: "set", args: [feePips, halted] }),
  };
}

export function createStrategy(
  key: PoolKey,
  charter: CharterState,
  curator: Address,
  name: string,
  symbol: string,
): Call {
  return {
    to: deployment.vault,
    data: encodeFunctionData({
      abi: vaultAbi,
      functionName: "createStrategy",
      args: [key, charter, curator, name, symbol],
    }),
  };
}

export function seed(id: bigint, amount0: bigint, amount1: bigint, recipient: Address): Call {
  return {
    to: deployment.vault,
    data: encodeFunctionData({ abi: vaultAbi, functionName: "seed", args: [id, amount0, amount1, recipient] }),
  };
}

export function deposit(id: bigint, shares: bigint, amount0Max: bigint, amount1Max: bigint, recipient: Address): Call {
  return {
    to: deployment.vault,
    data: encodeFunctionData({
      abi: vaultAbi,
      functionName: "deposit",
      args: [id, shares, amount0Max, amount1Max, recipient],
    }),
  };
}

/** Withdraws with no minimum amounts: on a local chain nothing can trade in between. */
export function withdraw(id: bigint, shares: bigint, recipient: Address): Call {
  return {
    to: deployment.vault,
    data: encodeFunctionData({ abi: vaultAbi, functionName: "withdraw", args: [id, shares, 0n, 0n, recipient] }),
  };
}

/** Goes through the test harness, which skips the charter checks that `execute` will apply. */
export function rebalance(id: bigint, ranges: readonly RangeInput[]): Call {
  return {
    to: deployment.vault,
    data: encodeFunctionData({ abi: vaultAbi, functionName: "harnessRebalance", args: [id, ranges] }),
  };
}

/** Sells exactly `amountIn` of one token, with no price limit. */
export function swap(key: PoolKey, zeroForOne: boolean, amountIn: bigint): Call {
  return {
    to: deployment.swapRouter,
    data: encodeFunctionData({
      abi: swapRouterAbi,
      functionName: "swap",
      args: [
        key,
        { zeroForOne, amountSpecified: -amountIn, sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT },
        { takeClaims: false, settleUsingBurn: false },
        NO_HOOK_DATA,
      ],
    }),
  };
}

export function mintToken(token: Address, to: Address, amount: bigint): Call {
  return { to: token, data: encodeFunctionData({ abi: MINT_ABI, functionName: "mint", args: [to, amount] }) };
}

/** Guard test: liquidity added by anyone but the vault. The hook should refuse it. */
export function addLiquidityDirectly(key: PoolKey, tickLower: number, tickUpper: number): Call {
  return {
    to: deployment.liquidityRouter,
    data: encodeFunctionData({
      abi: liquidityRouterAbi,
      functionName: "modifyLiquidity",
      args: [key, { tickLower, tickUpper, liquidityDelta: OUTSIDER_LIQUIDITY, salt: zeroHash }, NO_HOOK_DATA],
    }),
  };
}

/** Guard test: a pool on the Charter hook initialized without `createPool`. The hook should refuse it. */
export function initializeDirectly(key: PoolKey, sqrtPriceX96: bigint): Call {
  return {
    to: deployment.poolManager,
    data: encodeFunctionData({ abi: poolManagerAbi, functionName: "initialize", args: [key, sqrtPriceX96] }),
  };
}

/** Guard test: share tokens minted by anyone but the vault. The token should refuse it. */
export function mintSharesDirectly(shares: Address, to: Address, amount: bigint): Call {
  return { to: shares, data: encodeFunctionData({ abi: sharesAbi, functionName: "mint", args: [to, amount] }) };
}
