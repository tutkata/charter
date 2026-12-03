import { BaseError, ContractFunctionRevertedError, decodeErrorResult, isHex, type Abi, type Hex } from "viem";

import {
  adjustablePolicyAbi,
  hookAbi,
  libraryErrorsAbi,
  liquidityRouterAbi,
  oracleAbi,
  poolManagerAbi,
  sharesAbi,
  staticPolicyAbi,
  swapRouterAbi,
  vaultAbi,
} from "../generated/abis";

const ERRORS_ABI: Abi = [
  ...vaultAbi,
  ...hookAbi,
  ...oracleAbi,
  ...adjustablePolicyAbi,
  ...staticPolicyAbi,
  ...sharesAbi,
  ...poolManagerAbi,
  ...swapRouterAbi,
  ...liquidityRouterAbi,
  // Errors raised inside v4's libraries, among them the WrappedError the PoolManager puts
  // around a revert from a hook callback.
  ...libraryErrorsAbi,
].filter((item) => item.type === "error");

/** Turns a failed call into the contract's own reason, such as `CapacityExceeded()`. */
export function describeFailure(error: unknown): string {
  const data = revertDataOf(error);
  if (data !== null && data !== "0x") return describeRevertData(data);
  if (error instanceof BaseError) return error.shortMessage;
  return error instanceof Error ? error.message : String(error);
}

function describeRevertData(data: Hex): string {
  let decoded;
  try {
    decoded = decodeErrorResult({ abi: ERRORS_ABI, data });
  } catch {
    return `Unrecognised error ${data.slice(0, 10)}`;
  }
  const args = decoded.args ?? [];
  if (decoded.errorName === "WrappedError") {
    const reason = args[2];
    return `Hook callback reverted: ${isHex(reason) ? describeRevertData(reason) : "no reason given"}`;
  }
  return `${decoded.errorName}(${args.map(formatArgument).join(", ")})`;
}

function formatArgument(value: unknown): string {
  return typeof value === "string" ? `"${value}"` : String(value);
}

function revertDataOf(error: unknown): Hex | null {
  if (!(error instanceof BaseError)) return null;
  // A failed contract read keeps the revert bytes on viem's own error.
  const reverted = error.walk((cause) => cause instanceof ContractFunctionRevertedError);
  if (reverted instanceof ContractFunctionRevertedError && reverted.raw) return reverted.raw;
  // A failed call or transaction keeps them on the node's error object, directly or one level down.
  const carrier = error.walk((cause) => hasData(cause));
  if (!hasData(carrier)) return null;
  if (isHex(carrier.data)) return carrier.data;
  if (hasData(carrier.data) && isHex(carrier.data.data)) return carrier.data.data;
  return null;
}

function hasData(value: unknown): value is { data: unknown } {
  return typeof value === "object" && value !== null && "data" in value;
}
