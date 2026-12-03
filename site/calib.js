const SIM = require("./sim.js");

const curators = () => [
  { key: "careful", halfWidth: 0.25, maxRebalances: 1 },
  { key: "active", halfWidth: 0.06, maxRebalances: 4 },
  { key: "chaser", halfWidth: 0.015, maxRebalances: 8, chases: true },
  { key: "you", halfWidth: 0.12, maxRebalances: 2 },
];

function pct(v) {
  return ((v - 1) * 100).toFixed(1);
}

const base = { dailyVolatility: 0.03, activity: 0.75, performanceFee: 0.1, feeWait: 0, drawdownLimit: 0.2, epochs: 12 };
const only = process.argv.slice(2).map(Number);
for (let seed = 1; seed <= 40; seed += 1) {
  if (only.length && !only.includes(seed)) continue;
  const r = SIM.run({ ...base, seed, curators: curators() });
  const last = r.snapshots[r.snapshots.length - 1];
  const frozen = Object.fromEntries(r.events.filter((e) => e.kind === "frozen").map((e) => [e.key, e.epoch]));
  const line = last
    .map((f) => f.key.slice(0, 3) + ":" + pct(f.index) + " t" + f.tier + " r" + f.rebalances + "/x" + f.refused + " c" + f.curatorEarned.toFixed(0) + " d" + (f.deposits / 1000).toFixed(0) + "k" + (frozen[f.key] ? " FRZ@" + frozen[f.key] : ""))
    .join(" | ");
  console.log(String(seed).padStart(3), line, " price", Math.min(...r.price).toFixed(0) + "-" + Math.max(...r.price).toFixed(0));
  if (only.length) {
    const w4 = SIM.run({ ...base, feeWait: 4, seed, curators: curators() });
    console.log("  wait 4:", w4.snapshots[w4.snapshots.length - 1].map((f) => f.key.slice(0, 3) + ":" + pct(f.index) + " c" + f.curatorEarned.toFixed(0)).join(" | "));
    console.log("  events:", r.events.length, r.events.slice(0, 8).map((e) => e.epoch + ":" + e.key + ":" + e.kind).join(" "));
  }
}
