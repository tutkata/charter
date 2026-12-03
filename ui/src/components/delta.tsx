import type { ReactNode } from "react";

import { formatAmount } from "../chain/units";
import { useChain } from "../state/chain-context";

interface DeltaProps {
  /** The value before the latest action. Undefined if there was nothing to compare with. */
  before: bigint | undefined;
  after: bigint;
  decimals: number;
}

/** How much a number moved in the latest action. Renders nothing if it did not move. */
export function Delta({ before, after, decimals }: DeltaProps): ReactNode {
  const { log } = useChain();
  if (before === undefined || before === after) return null;
  const rose = after > before;
  // Keyed by the action, so the entrance animation replays when the same number moves again.
  return (
    <span key={log[0]?.id ?? 0} className="delta">
      <span aria-hidden="true">{rose ? "▲" : "▼"}</span>
      <span className="visually-hidden">{rose ? "up" : "down"}</span>
      {formatAmount(rose ? after - before : before - after, decimals)}
    </span>
  );
}
