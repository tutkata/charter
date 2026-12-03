import type { ReactNode } from "react";

import { Delta } from "../components/delta";
import { formatAmount } from "../chain/units";
import type { Snapshot } from "../state/types";

interface BalancesTableProps {
  snapshot: Snapshot;
  before: Snapshot | null;
  actorIndex: number;
}

/** Every actor's wallet balance of each token, with what the latest action moved. */
export function BalancesTable({ snapshot, before, actorIndex }: BalancesTableProps): ReactNode {
  return (
    <div className="table-scroll">
      <table>
        <thead>
          <tr>
            <th>Actor</th>
            {snapshot.tokens.map((token) => (
              <th key={token.address}>{token.symbol}</th>
            ))}
          </tr>
        </thead>
        <tbody>
          {snapshot.actors.map((actor, index) => (
            <tr key={actor.address} data-selected={index === actorIndex}>
              <td>
                {actor.label}
                {index === actorIndex ? <span className="muted"> (acting)</span> : null}
              </td>
              {snapshot.tokens.map((token, tokenIndex) => (
                <td key={token.address}>
                  {formatAmount(actor.balances[tokenIndex] ?? 0n, token.decimals, 2)}
                  <Delta
                    before={before?.actors[index]?.balances[tokenIndex]}
                    after={actor.balances[tokenIndex] ?? 0n}
                    decimals={token.decimals}
                  />
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
