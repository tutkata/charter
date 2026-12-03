import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import type { Address } from "viem";

import { publicClient, testClient } from "../chain/clients";
import { describeFailure } from "../chain/errors";
import { eventsOf, sendCall, type LoggedEvent } from "../chain/send";

import { ChainContext, type ActionRequest, type ChainStatus, type ChainValue, type LogEntry } from "./chain-context";
import { clockChange, diffSnapshots } from "./diff";
import { isDeployed, readActorAddresses, readSnapshot } from "./snapshot";
import type { Snapshot } from "./types";

const BLOCK_POLL_MS = 2_000;
const SYSTEM_ACTOR = "Anvil";

interface Outcome {
  failure: string | null;
  events: LoggedEvent[];
  gasUsed: bigint;
}

export function ChainProvider({ children }: { children: ReactNode }): ReactNode {
  const [status, setStatus] = useState<ChainStatus>("connecting");
  const [problem, setProblem] = useState<string | null>(null);
  const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
  const [before, setBefore] = useState<Snapshot | null>(null);
  const [log, setLog] = useState<LogEntry[]>([]);
  const [busy, setBusy] = useState<string | null>(null);
  const [actorIndex, setActorIndex] = useState(1);

  // Callbacks that outlive a render read the latest values from here.
  const live = useRef<{
    snapshot: Snapshot | null;
    actors: Address[];
    busy: boolean;
    actorIndex: number;
    nextId: number;
  }>({
    snapshot: null,
    actors: [],
    busy: false,
    actorIndex: 1,
    nextId: 1,
  });

  const adopt = useCallback((next: Snapshot) => {
    live.current.snapshot = next;
    setSnapshot(next);
    setStatus("ready");
    setProblem(null);
  }, []);

  const fail = useCallback((error: unknown) => {
    setStatus("unreachable");
    setProblem(describeFailure(error));
  }, []);

  const connect = useCallback(async () => {
    try {
      const actors = await readActorAddresses();
      if (!(await isDeployed())) {
        setStatus("not-deployed");
        return;
      }
      live.current.actors = actors;
      adopt(await readSnapshot(actors));
    } catch (error) {
      fail(error);
    }
  }, [adopt, fail]);

  // The first block loads the console. Later ones pick up changes made outside it, such as a
  // `cast send` from a terminal, and reconnect it after the chain comes back.
  useEffect(
    () =>
      publicClient.watchBlockNumber({
        emitOnBegin: true,
        pollingInterval: BLOCK_POLL_MS,
        onBlockNumber: () => {
          if (!live.current.busy) void connect();
        },
        onError: fail,
      }),
    [connect, fail],
  );

  /** Runs one action, then records it with the difference it made. */
  const perform = useCallback(
    async (
      title: string,
      actor: string,
      work: () => Promise<Omit<Outcome, "failure">>,
      movesClock = false,
    ): Promise<boolean> => {
      const start = live.current.snapshot;
      if (live.current.busy || !start) return false;
      live.current.busy = true;
      setBusy(title);

      let outcome: Outcome;
      try {
        outcome = { failure: null, ...(await work()) };
      } catch (error) {
        outcome = { failure: describeFailure(error), events: [], gasUsed: 0n };
      }

      try {
        const end = await readSnapshot(live.current.actors);
        const entry: LogEntry = {
          id: live.current.nextId++,
          title,
          actor,
          blockNumber: end.blockNumber,
          ...outcome,
          // Blocks carry wall-clock time, so the clock is only reported when the action set it.
          changes: [...(movesClock ? [clockChange(start, end)] : []), ...diffSnapshots(start, end)],
        };
        setBefore(start);
        adopt(end);
        setLog((entries) => [entry, ...entries]);
      } catch (error) {
        fail(error);
      } finally {
        live.current.busy = false;
        setBusy(null);
      }
      return outcome.failure === null;
    },
    [adopt, fail],
  );

  const run = useCallback(
    (request: ActionRequest): Promise<boolean> => {
      const selected = live.current.snapshot?.actors[live.current.actorIndex];
      const from = request.from ?? selected?.address;
      if (!from) return Promise.resolve(false);
      const actor = live.current.snapshot?.actors.find((candidate) => candidate.address === from)?.label ?? from;
      return perform(request.title, actor, async () => {
        const events: LoggedEvent[] = [];
        let gasUsed = 0n;
        for (const call of request.calls) {
          const receipt = await sendCall(from, call);
          events.push(...eventsOf(receipt));
          gasUsed += receipt.gasUsed;
        }
        return { events, gasUsed };
      });
    },
    [perform],
  );

  const advanceTime = useCallback(
    async (seconds: number): Promise<void> => {
      await perform(
        `Advance time by ${String(seconds)}s`,
        SYSTEM_ACTOR,
        async () => {
          await testClient.increaseTime({ seconds });
          await testClient.mine({ blocks: 1 });
          return { events: [], gasUsed: 0n };
        },
        true,
      );
    },
    [perform],
  );

  const selectActor = useCallback((index: number) => {
    live.current.actorIndex = index;
    setActorIndex(index);
  }, []);

  const reconnect = useCallback(() => {
    setStatus("connecting");
    void connect();
  }, [connect]);

  const value = useMemo<ChainValue>(
    () => ({ status, problem, snapshot, before, log, busy, actorIndex, selectActor, reconnect, run, advanceTime }),
    [status, problem, snapshot, before, log, busy, actorIndex, selectActor, reconnect, run, advanceTime],
  );

  return <ChainContext.Provider value={value}>{children}</ChainContext.Provider>;
}
