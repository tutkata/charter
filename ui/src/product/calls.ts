import { encodeFunctionData, type Address, type Hex } from "viem";

import type { RangeInput } from "../actions/calls";
import type { PoolKey } from "../chain/pool-key";
import type { Call } from "../chain/send";
import { swapRouterAbi, vaultAbi } from "../generated/abis";
import { deployment } from "../generated/deployment";

/** A rebalance instruction a curator signs, in the shape of the vault's `Directive` struct. */
export interface Directive {
  strategyId: bigint;
  charterHash: Hex;
  nonce: bigint;
  validAfter: bigint;
  deadline: bigint;
  triggerTickLower: number;
  triggerTickUpper: number;
  ranges: readonly RangeInput[];
}

const NO_HOOK_DATA = "0x";
// TickMath.MIN_SQRT_PRICE + 1 and MAX_SQRT_PRICE - 1: with these limits only the amount bounds a swap.
const MIN_PRICE_LIMIT = 4295128740n;
const MAX_PRICE_LIMIT = 1461446703485210103287273052203988822378723970341n;

/** The price limit that never stops a swap in the given direction. */
export function openLimit(zeroForOne: boolean): bigint {
  return zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT;
}

function vaultCall(data: Hex): Call {
  return { to: deployment.vault, data };
}

/** Runs a signed directive. Anyone may send it; the sender earns the charter's bounty. */
export function execute(directive: Directive, signature: Hex): Call {
  return vaultCall(encodeFunctionData({ abi: vaultAbi, functionName: "execute", args: [directive, signature] }));
}

/** Voids every directive signed under the strategy's current nonce. Curator only. */
export function cancel(id: bigint): Call {
  return vaultCall(encodeFunctionData({ abi: vaultAbi, functionName: "cancel", args: [id] }));
}

/** Puts the strategy into safe mode at once. Curator only, and nothing reopens it yet. */
export function freeze(id: bigint): Call {
  return vaultCall(encodeFunctionData({ abi: vaultAbi, functionName: "freeze", args: [id] }));
}

/** Closes the strategy's epoch once it has run its length. Anyone may send it. */
export function checkpoint(id: bigint): Call {
  return vaultCall(encodeFunctionData({ abi: vaultAbi, functionName: "checkpoint", args: [id] }));
}

/** Tests the strategy's drawdown limit on live values. Anyone may send it. */
export function poke(id: bigint): Call {
  return vaultCall(encodeFunctionData({ abi: vaultAbi, functionName: "poke", args: [id] }));
}

/** The arguments of a withdrawal that must pay at least the given amounts. */
export interface Withdrawal {
  id: bigint;
  shares: bigint;
  amount0Min: bigint;
  amount1Min: bigint;
  recipient: Address;
}

export function withdrawAtLeast(withdrawal: Withdrawal): Call {
  const { id, shares, amount0Min, amount1Min, recipient } = withdrawal;
  return vaultCall(
    encodeFunctionData({
      abi: vaultAbi,
      functionName: "withdraw",
      args: [id, shares, amount0Min, amount1Min, recipient],
    }),
  );
}

/** The arguments of an exact-input swap through v4's test router, as `swapArgs` builds them. */
export interface SwapRequest {
  key: PoolKey;
  zeroForOne: boolean;
  /** The most of the sold token to spend. */
  amountIn: bigint;
  /** The swap stops when the pool reaches this price, even if `amountIn` is not spent. */
  sqrtPriceLimitX96: bigint;
}

/** The router call's arguments, shared by the quote (a simulation) and the transaction. */
export function swapArgs(request: SwapRequest) {
  return [
    request.key,
    {
      zeroForOne: request.zeroForOne,
      amountSpecified: -request.amountIn,
      sqrtPriceLimitX96: request.sqrtPriceLimitX96,
    },
    { takeClaims: false, settleUsingBurn: false },
    NO_HOOK_DATA,
  ] as const;
}

export function swapWithLimit(request: SwapRequest): Call {
  return {
    to: deployment.swapRouter,
    data: encodeFunctionData({ abi: swapRouterAbi, functionName: "swap", args: swapArgs(request) }),
  };
}
