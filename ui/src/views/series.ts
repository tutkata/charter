// The chart palette has eight validated categorical slots. A strategy keeps the slot of its id
// for good, so its colour never changes; past eight, strategies share one neutral colour.
const SERIES_SLOTS = 8n;

export function seriesColor(strategyId: bigint): string {
  return strategyId <= SERIES_SLOTS ? `var(--series-${String(strategyId)})` : "var(--series-other)";
}
