import type { ReactNode } from "react";

export type Tone = "neutral" | "good" | "warning" | "critical";

interface ChipProps {
  tone?: Tone;
  children: ReactNode;
}

/** A status label. The dot repeats the tone, so the meaning never rests on colour alone. */
export function Chip({ tone = "neutral", children }: ChipProps): ReactNode {
  return (
    <span className="chip" data-tone={tone}>
      <span className="chip-dot" aria-hidden="true" />
      {children}
    </span>
  );
}
