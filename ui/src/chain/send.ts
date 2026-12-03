import { parseEventLogs, type Abi, type Address, type Hex, type TransactionReceipt } from "viem";

import { hookAbi, libraryEventsAbi, oracleAbi, poolManagerAbi, vaultAbi } from "../generated/abis";

import { publicClient, walletClient } from "./clients";

export interface Call {
  to: Address;
  data: Hex;
}

export interface LoggedEvent {
  name: string;
  args: string;
}

// The vault declares SafeModeEntered itself and so does its epochs library; one copy is kept.
const EVENTS_ABI: Abi = [...vaultAbi, ...hookAbi, ...oracleAbi, ...poolManagerAbi, ...libraryEventsAbi].filter(
  (item, index, all) =>
    item.type === "event" && all.findIndex((other) => other.type === "event" && other.name === item.name) === index,
);

// Token and claim transfers are left out: every action moves some, and the balances already show it.
const SHOWN_EVENTS = new Set([
  "PoolRegistered",
  "Initialize",
  "StrategyCreated",
  "Deposited",
  "Withdrawn",
  "Rebalanced",
  "DirectiveExecuted",
  "DirectivesCancelled",
  "SafeModeEntered",
  "EpochClosed",
  "FeeAccrued",
  "ReferencePosted",
  "Swap",
  "ModifyLiquidity",
]);

const MAX_ARGS_LENGTH = 220;

/** Sends one call as `from` and waits for it. Throws, with the revert data attached, if it fails. */
export async function sendCall(from: Address, call: Call): Promise<TransactionReceipt> {
  // A dry run first: a call that would revert is reported with its reason and is never sent.
  await publicClient.call({ account: from, to: call.to, data: call.data });
  const hash = await walletClient.sendTransaction({ account: from, to: call.to, data: call.data });
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  if (receipt.status === "reverted") {
    throw new Error(`Transaction ${hash} reverted on-chain after a clean dry run.`);
  }
  return receipt;
}

export function eventsOf(receipt: TransactionReceipt): LoggedEvent[] {
  return parseEventLogs({ abi: EVENTS_ABI, logs: receipt.logs })
    .filter((log) => SHOWN_EVENTS.has(log.eventName))
    .map((log) => ({ name: log.eventName, args: formatArgs(log.args) }));
}

function formatArgs(args: unknown): string {
  const text = JSON.stringify(args, (_key, value: unknown) => (typeof value === "bigint" ? value.toString() : value));
  return text.length > MAX_ARGS_LENGTH ? `${text.slice(0, MAX_ARGS_LENGTH)}…` : text;
}
