import type { ReactNode } from "react";

import { Chip } from "../../components/chip";
import type { LogEntry } from "../../state/chain-context";
import type { Change } from "../../state/diff";
import { explainFailure } from "../explain";

const TREND_GLYPHS: Record<Change["trend"], string> = { up: "▲", down: "▼", changed: "→" };
const TREND_WORDS: Record<Change["trend"], string> = { up: "rose", down: "fell", changed: "changed" };
/** Changes listed beside the forms before the reader is sent to the full list. */
const SHOWN_CHANGES = 8;

/** The outcome of the latest transaction, kept beside the forms so it is seen without scrolling. */
export function LatestEffect({ entry }: { entry: LogEntry | undefined }): ReactNode {
  if (!entry) return null;
  const hidden = entry.changes.length - SHOWN_CHANGES;
  return (
    <section className="card effect" key={entry.id} aria-label="Latest transaction" aria-live="polite">
      <div className="card-header">
        <h2>What just happened</h2>
        <Outcome entry={entry} />
      </div>
      <p className="effect-title">{entry.title}</p>
      <Refusal entry={entry} />
      <Changes changes={entry.changes.slice(0, SHOWN_CHANGES)} />
      {entry.failure === null && entry.changes.length === 0 ? (
        <p className="muted">It went through, and none of the figures shown on this page moved.</p>
      ) : null}
      {hidden > 0 ? <p className="muted">And {hidden} more under Activity.</p> : null}
    </section>
  );
}

/** Every transaction sent from the page, newest first: who sent it, whether the contracts allowed it, what moved. */
export function ActivityFeed({ entries }: { entries: readonly LogEntry[] }): ReactNode {
  return (
    <section className="card" aria-label="Activity">
      <h2>Activity</h2>
      {entries.length === 0 ? (
        <p className="empty">Nothing yet. Every transaction appears here with everything it changed on chain.</p>
      ) : (
        <ol className="log">
          {entries.map((entry) => (
            <li key={entry.id} className="log-entry">
              <div className="card-header">
                <span className="log-title">{entry.title}</span>
                <Outcome entry={entry} />
              </div>
              <Refusal entry={entry} />
              <Changes changes={entry.changes} />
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
      )}
    </section>
  );
}

function Outcome({ entry }: { entry: LogEntry }): ReactNode {
  return (
    <span className="row">
      <Chip>{entry.actor}</Chip>
      {entry.failure === null ? <Chip tone="good">Confirmed</Chip> : <Chip tone="critical">Refused</Chip>}
    </span>
  );
}

/** Why the contracts refused, in their own word and in plain ones. A refused call is never sent. */
function Refusal({ entry }: { entry: LogEntry }): ReactNode {
  if (entry.failure === null) return null;
  const meaning = explainFailure(entry.failure);
  return (
    <p className="form-error">
      <code>{entry.failure}</code>
      {meaning ? ` ${meaning}` : ""} Nothing was sent and nothing changed.
    </p>
  );
}

function Changes({ changes }: { changes: readonly Change[] }): ReactNode {
  if (changes.length === 0) return null;
  return (
    <ul className="changes">
      {changes.map((change, index) => (
        <li key={index}>
          <span className="change-subject">{change.subject}</span>
          <span>{change.field}</span>
          <span className="change-values">
            {change.before} <span aria-hidden="true">{TREND_GLYPHS[change.trend]}</span>
            <span className="visually-hidden">{TREND_WORDS[change.trend]} to</span> <strong>{change.after}</strong>
          </span>
        </li>
      ))}
    </ul>
  );
}
