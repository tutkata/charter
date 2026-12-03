import { createContext, useContext } from "react";
import type { Address } from "viem";

import type { Call, LoggedEvent } from "../chain/send";

import type { Change } from "./diff";
import type { Snapshot } from "./types";

export type ChainStatus = "connecting" | "ready" | "unreachable" | "not-deployed";

export interface ActionRequest {
  title: string;
  calls: readonly Call[];
  /** Sender. Defaults to the actor selected in the header. */
  from?: Address;
}

export interface LogEntry {
  id: number;
  title: string;
  actor: string;
  blockNumber: bigint;
  /** Null when every call went through; otherwise the contract's reason for refusing. */
  failure: string | null;
  events: LoggedEvent[];
  changes: Change[];
  gasUsed: bigint;
}

export interface ChainValue {
  status: ChainStatus;
  problem: string | null;
  snapshot: Snapshot | null;
  /** The state just before the latest action, kept so its effect can be drawn. */
  before: Snapshot | null;
  log: readonly LogEntry[];
  /** Title of the action in flight, if any. */
  busy: string | null;
  actorIndex: number;
  selectActor: (index: number) => void;
  reconnect: () => void;
  /** Sends the calls in order and records what changed. Resolves to true if all went through. */
  run: (request: ActionRequest) => Promise<boolean>;
  advanceTime: (seconds: number) => Promise<void>;
}

export const ChainContext = createContext<ChainValue | null>(null);

export function useChain(): ChainValue {
  const value = useContext(ChainContext);
  if (!value) throw new Error("useChain must be used inside <ChainProvider>.");
  return value;
}
