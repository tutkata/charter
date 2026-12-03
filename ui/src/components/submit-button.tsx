import type { ReactNode } from "react";

import { useChain } from "../state/chain-context";

interface SubmitButtonProps {
  children: ReactNode;
  /** Set when the form cannot be sent as it stands. */
  blocked?: boolean;
  primary?: boolean;
}

/** A form's send button. Locked while any action is in flight, so two cannot interleave. */
export function SubmitButton({ children, blocked = false, primary = true }: SubmitButtonProps): ReactNode {
  const { busy } = useChain();
  const disabled = blocked || busy !== null;
  return (
    <button
      type="submit"
      className={primary ? "button-primary" : undefined}
      disabled={disabled}
      aria-disabled={disabled}
    >
      {children}
    </button>
  );
}
