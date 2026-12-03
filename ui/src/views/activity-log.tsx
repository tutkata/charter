import type { ReactNode } from "react";

import { Chip } from "../components/chip";
import type { LogEntry } from "../state/chain-context";
import type { Change } from "../state/diff";

const TREND_GLYPHS: Record<Change["trend"], string> = { up: "▲", down: "▼", changed: "→" };
const TREND_WORDS: Record<Change["trend"], string> = { up: "rose", down: "fell", changed: "changed" };

/** Every action so far, newest first: who did what, whether the contracts allowed it, and what moved. */
export function ActivityLog({ entries }: { entries: readonly LogEntry[] }): ReactNode {
  if (entries.length === 0) {
    return <p className="empty">Nothing yet. Each action you send appears here with everything it changed.</p>;
  }
  return (
    <ol className="log" aria-live="polite">
      {entries.map((entry) => (
        <li key={entry.id} className="log-entry">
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
              Reason: <code>{entry.failure}</code>. Nothing was sent.
            </p>
          ) : null}

          {entry.changes.length > 0 ? (
            <ul className="changes">
              {entry.changes.map((change, index) => (
                <li key={index}>
                  <span className="change-subject">{change.subject}:</span>
                  <span>{change.field}</span>
                  <span className="change-values">
                    {change.before} <span aria-hidden="true">{TREND_GLYPHS[change.trend]}</span>
                    <span className="visually-hidden">{TREND_WORDS[change.trend]} to</span>{" "}
                    <strong>{change.after}</strong>
                  </span>
                </li>
              ))}
            </ul>
          ) : (
            <p className="muted">
              {entry.failure === null ? "No state the console shows changed." : "State is unchanged."}
            </p>
          )}

          {entry.events.length > 0 ? (
            <details>
              <summary>
                {entry.events.length} events, {entry.gasUsed.toLocaleString("en-US")} gas, block{" "}
                {String(entry.blockNumber)}
              </summary>
              <ul className="events">
                {entry.events.map((event, index) => (
                  <li key={index}>
                    {event.name} {event.args}
                  </li>
                ))}
              </ul>
            </details>
          ) : null}
        </li>
      ))}
    </ol>
  );
}
