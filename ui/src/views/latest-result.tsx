import type { ReactNode } from "react";

import { Chip } from "../components/chip";
import type { LogEntry } from "../state/chain-context";

/** Changes listed here before the reader is sent to the full log. */
const SHOWN_CHANGES = 6;

/** The outcome of the most recent action, kept beside the forms so it is seen without scrolling. */
export function LatestResult({ entry }: { entry: LogEntry | undefined }): ReactNode {
  if (!entry) {
    return <p className="empty">Send an action to see its result here.</p>;
  }
  const hidden = entry.changes.length - SHOWN_CHANGES;
  return (
    <div className="stack" key={entry.id} aria-live="polite">
      <div className="card-header">
        <span className="log-title">
          {entry.id}. {entry.title}
        </span>
        <span className="row">
          <Chip>{entry.actor}</Chip>
          {entry.failure === null ? <Chip tone="good">Succeeded</Chip> : <Chip tone="critical">Reverted</Chip>}
        </span>
      </div>
      {entry.failure !== null ? (
        <p className="form-error">
          Reason: <code>{entry.failure}</code>
        </p>
      ) : null}
      {entry.changes.length > 0 ? (
        <ul className="changes">
          {entry.changes.slice(0, SHOWN_CHANGES).map((change, index) => (
            <li key={index}>
              <span className="change-subject">{change.subject}:</span>
              <span>{change.field}</span>
              <span className="change-values">
                {change.before} to <strong>{change.after}</strong>
              </span>
            </li>
          ))}
        </ul>
      ) : null}
      {hidden > 0 ? <p className="muted">And {hidden} more in the activity log.</p> : null}
    </div>
  );
}
