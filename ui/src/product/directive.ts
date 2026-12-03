import { hashTypedData, type Address, type Hex } from "viem";

import { publicClient, walletClient } from "../chain/clients";
import { formatDuration } from "../chain/units";
import { vaultAbi } from "../generated/abis";
import { deployment } from "../generated/deployment";
import type { PoolState, StrategyState } from "../state/types";

import type { Directive } from "./calls";

/** The EIP-712 types of CharterDirectives: the primary type, then the type it refers to. */
const DIRECTIVE_TYPES = {
  Directive: [
    { name: "strategyId", type: "uint256" },
    { name: "charterHash", type: "bytes32" },
    { name: "nonce", type: "uint64" },
    { name: "validAfter", type: "uint64" },
    { name: "deadline", type: "uint64" },
    { name: "triggerTickLower", type: "int24" },
    { name: "triggerTickUpper", type: "int24" },
    { name: "ranges", type: "Range[]" },
  ],
  Range: [
    { name: "tickLower", type: "int24" },
    { name: "tickUpper", type: "int24" },
    { name: "share0Bps", type: "uint16" },
    { name: "share1Bps", type: "uint16" },
  ],
} as const;

const FULL_BUDGET_BPS = 10_000;

/** A directive with a signature over it, kept until someone executes it or it is discarded. */
export interface SignedDirective {
  key: number;
  directive: Directive;
  signature: Hex;
  digest: Hex;
  signer: Address;
}

/** One of the vault's checks on a directive, judged against the state the page last read. */
export interface Check {
  label: string;
  ok: boolean;
  detail: string;
}

function typedData(directive: Directive) {
  return {
    // The vault's address and the chain bind a signature to one vault on one chain.
    domain: {
      name: "Charter",
      version: "1",
      chainId: deployment.chainId,
      verifyingContract: deployment.vault,
    },
    types: DIRECTIVE_TYPES,
    primaryType: "Directive",
    message: directive,
  } as const;
}

/**
 * Asks the node to sign `directive` as `signer` (EIP-712, `eth_signTypedData_v4`). The page holds
 * no key. Throws if the digest built here is not the one the vault computes, since a signature
 * over any other digest could never be accepted.
 */
export async function signDirective(signer: Address, directive: Directive): Promise<{ signature: Hex; digest: Hex }> {
  const data = typedData(directive);
  const digest = hashTypedData(data);
  const expected = await publicClient.readContract({
    address: deployment.vault,
    abi: vaultAbi,
    functionName: "directiveDigest",
    args: [directive],
  });
  if (digest !== expected) {
    throw new Error(
      `The directive's digest ${digest} is not the vault's ${expected}; the page and the vault disagree.`,
    );
  }
  const signature = await walletClient.signTypedData({ account: signer, ...data });
  return { signature, digest };
}

/**
 * The vault's checks on a directive, in the order `execute` applies them, judged against the last
 * snapshot. A guide for the curator: the vault's own answer, from the dry run, is what decides.
 */
export function checkDirective(directive: Directive, strategy: StrategyState, pool: PoolState, now: number): Check[] {
  const charter = strategy.charter;
  const reference = pool.reference;
  const checks: Check[] = [
    {
      label: "Strategy is not in safe mode",
      ok: !strategy.safeMode,
      detail: strategy.safeMode ? "Safe mode is on" : "Safe mode is off",
    },
    {
      label: "Signed under the current charter",
      ok: directive.charterHash === strategy.charterHash,
      detail: `Charter ${strategy.charterHash.slice(0, 10)}…`,
    },
    {
      label: "Nonce is the strategy's current one",
      ok: directive.nonce === strategy.nonce,
      detail: `Directive ${String(directive.nonce)}, strategy ${String(strategy.nonce)}`,
    },
    {
      label: "Inside its time window",
      ok: BigInt(now) >= directive.validAfter && BigInt(now) <= directive.deadline,
      detail:
        BigInt(now) > directive.deadline
          ? "The deadline has passed"
          : `Expires in ${formatDuration(Number(directive.deadline) - now)}`,
    },
    {
      label: "Rebalances left this epoch",
      ok: strategy.rebalancesThisEpoch < charter.maxRebalancesPerEpoch,
      detail: `${String(strategy.rebalancesThisEpoch)} of ${String(charter.maxRebalancesPerEpoch)} used`,
    },
    intervalCheck(strategy, now),
    referenceCheck(pool, now),
  ];
  if (!reference) return checks;

  const gap = Math.abs(pool.tick - reference.tick);
  checks.push(
    {
      label: "Pool price is close to the oracle price",
      ok: gap <= charter.maxSpotDeviation,
      detail: `${String(gap)} ticks apart, ${String(charter.maxSpotDeviation)} allowed`,
    },
    {
      label: "Oracle price is inside the trigger band",
      ok: reference.tick >= directive.triggerTickLower && reference.tick <= directive.triggerTickUpper,
      detail: `Tick ${String(reference.tick)} in ${String(directive.triggerTickLower)} to ${String(directive.triggerTickUpper)}`,
    },
    {
      label: "No more ranges than the charter allows",
      ok: directive.ranges.length <= charter.maxRanges,
      detail: `${String(directive.ranges.length)} of ${String(charter.maxRanges)}`,
    },
    ...rangeChecks(directive, strategy, pool.key.tickSpacing, reference.tick),
  );
  return checks;
}

function intervalCheck(strategy: StrategyState, now: number): Check {
  const wait = strategy.lastRebalanceAt + strategy.charter.minRebalanceInterval - now;
  const ok = strategy.lastRebalanceAt === 0 || wait <= 0;
  return {
    label: "Minimum gap since the last rebalance",
    ok,
    detail: ok ? "Passed" : `${formatDuration(wait)} still to wait`,
  };
}

/** The rule of CharterReference.usable: a closed market's last price never expires, an open market's does. */
function referenceCheck(pool: PoolState, now: number): Check {
  const label = "Oracle price is usable";
  const reference = pool.reference;
  if (!reference) return { label, ok: false, detail: "No price has been posted" };
  if (reference.status === "Unknown") return { label, ok: false, detail: "Market status is unknown" };
  const age = Math.max(now - reference.updatedAt, 0);
  if (reference.status === "Open" && age > pool.maxReferenceAge) {
    return {
      label,
      ok: false,
      detail: `Stale: ${formatDuration(age)} old, ${formatDuration(pool.maxReferenceAge)} allowed`,
    };
  }
  return { label, ok: true, detail: `Market ${reference.status.toLowerCase()}, ${formatDuration(age)} old` };
}

function rangeChecks(
  directive: Directive,
  strategy: StrategyState,
  tickSpacing: number,
  referenceTick: number,
): Check[] {
  const charter = strategy.charter;
  const ranges = directive.ranges;
  const widths = ranges.map((range) => range.tickUpper - range.tickLower);
  const distances = ranges.map((range) =>
    referenceTick < range.tickLower
      ? range.tickLower - referenceTick
      : referenceTick > range.tickUpper
        ? referenceTick - range.tickUpper
        : 0,
  );
  const budget0 = ranges.reduce((sum, range) => sum + range.share0Bps, 0);
  const budget1 = ranges.reduce((sum, range) => sum + range.share1Bps, 0);
  return [
    {
      label: "Range edges sit on the pool's tick spacing",
      ok: ranges.every((range) => range.tickLower % tickSpacing === 0 && range.tickUpper % tickSpacing === 0),
      detail: `Spacing ${String(tickSpacing)}`,
    },
    {
      label: "Range widths are within the charter",
      ok: widths.every((width) => width >= charter.minWidth && width <= charter.maxWidth),
      detail: `${widths.map(String).join(", ") || "none"} ticks; ${String(charter.minWidth)} to ${String(charter.maxWidth)} allowed`,
    },
    {
      label: "Ranges are near enough to the oracle price",
      ok: distances.every((distance) => distance <= charter.maxDistance),
      detail: `Furthest ${String(Math.max(0, ...distances))} ticks, ${String(charter.maxDistance)} allowed`,
    },
    {
      label: "Budgets use no more than all of each token",
      ok: budget0 <= FULL_BUDGET_BPS && budget1 <= FULL_BUDGET_BPS,
      detail: `${String(budget0 / 100)}% and ${String(budget1 / 100)}%`,
    },
  ];
}
