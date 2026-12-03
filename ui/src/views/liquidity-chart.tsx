import { useEffect, useMemo, useRef, useState, type KeyboardEvent, type PointerEvent, type ReactNode } from "react";

import { alignDown, formatLiquidity, formatPrice, priceFromSqrt, priceFromTick } from "../chain/units";
import { baseToken, quoteToken, shapeOf, strategyLabel } from "../state/labels";
import type { PoolState, StrategyState } from "../state/types";

import { seriesColor } from "./series";

interface PoolView {
  pool: PoolState;
  /** Strategies on this pool, in id order. */
  strategies: readonly StrategyState[];
}

/** A span of ticks, such as a range that is proposed and not yet placed. */
export interface TickSpan {
  tickLower: number;
  tickUpper: number;
}

/** A span of ticks shaded behind the liquidity, with the name the legend gives it. */
export interface ChartZone extends TickSpan {
  label: string;
}

interface LiquidityChartProps extends PoolView {
  /** The same pool just before the latest action, if it existed then. */
  before: PoolView | null;
  /** Draws this strategy at full strength and the others faded. */
  selectedId?: bigint | null;
  /** Shaded behind the liquidity, such as a charter's tolerance around the reference. */
  zone?: ChartZone | null;
  /** Ranges that are proposed and not yet placed, drawn as dashed outlines. */
  proposed?: readonly TickSpan[];
}

const NO_SPANS: readonly TickSpan[] = [];

/** Liquidity over tick intervals: `ticks` are the interval edges, `levels[s][i]` is series s in interval i. */
interface Profile {
  ticks: number[];
  levels: number[][];
}

const HEIGHT = 300;
const MARGIN = { top: 48, right: 16, bottom: 46, left: 64 };
const FALLBACK_WIDTH = 720;
const X_TICK_COUNT = 5;
const Y_GRID_FRACTIONS = [1 / 3, 2 / 3, 1];
const POOL_LABEL_Y = 14;
const REFERENCE_LABEL_Y = 30;
const TOOLTIP_WIDTH = 190;

export function LiquidityChart({
  pool,
  strategies,
  before,
  selectedId = null,
  zone = null,
  proposed = NO_SPANS,
}: LiquidityChartProps): ReactNode {
  const [frame, width] = useWidth();
  const [focus, setFocus] = useState<number | null>(null);

  const shape = shapeOf(pool);
  const domain = useMemo(
    () => tickDomain(pool, strategies, before, zone ? [...proposed, zone] : proposed),
    [pool, strategies, before, zone, proposed],
  );
  const profile = useMemo(() => buildProfile(strategies, domain), [strategies, domain]);
  const ghost = useMemo(() => (before ? buildProfile(before.strategies, domain) : null), [before, domain]);

  const totals = totalsOf(profile);
  const ghostTotals = ghost ? totalsOf(ghost) : [];
  const peak = Math.max(...totals, ...ghostTotals, 0);
  const plotWidth = Math.max(width - MARGIN.left - MARGIN.right, 80);
  const baseline = HEIGHT - MARGIN.bottom;
  // With token0 as quote the price falls as ticks rise, so the tick axis is mirrored: price
  // always increases to the right.
  const mirrored = shape.quoteIsToken0;
  const along = (fraction: number): number => (mirrored ? 1 - fraction : fraction);
  const x = (tick: number): number => MARGIN.left + along((tick - domain[0]) / (domain[1] - domain[0])) * plotWidth;
  const y = (value: number): number => baseline - (peak === 0 ? 0 : (value / (peak * 1.1)) * (baseline - MARGIN.top));

  const intervalCount = profile.ticks.length - 1;
  const focused = focus !== null && focus < intervalCount ? focus : null;
  const ghostChanged = ghost !== null && ghostTotals.some((total) => total > 0) && !sameProfile(ghost, profile);
  const poolMoved = before !== null && before.pool.tick !== pool.tick;

  const onPointerMove = (event: PointerEvent<SVGSVGElement>): void => {
    const bounds = event.currentTarget.getBoundingClientRect();
    const tick = domain[0] + along((event.clientX - bounds.left - MARGIN.left) / plotWidth) * (domain[1] - domain[0]);
    setFocus(intervalAt(profile.ticks, tick));
  };

  const onKeyDown = (event: KeyboardEvent<SVGSVGElement>): void => {
    const current = focused ?? intervalAt(profile.ticks, pool.tick) ?? 0;
    const towardsRight = mirrored ? -1 : 1;
    const move = (step: number): number => Math.min(Math.max(current + step, 0), intervalCount - 1);
    if (event.key === "ArrowLeft") setFocus(move(-towardsRight));
    else if (event.key === "ArrowRight") setFocus(move(towardsRight));
    else if (event.key === "Escape") setFocus(null);
    else return;
    event.preventDefault();
  };

  const poolPrice = formatPrice(priceFromSqrt(pool.sqrtPriceX96, shape));
  const referencePrice = pool.reference ? formatPrice(priceFromSqrt(pool.reference.sqrtPriceX96, shape)) : null;
  const pair = `${quoteToken(pool).symbol} per ${baseToken(pool).symbol}`;
  const hasLiquidity = peak > 0 && totals.some((total) => total > 0);

  return (
    <div className="stack">
      <div className="legend">
        {strategies.map((strategy) => (
          <span key={strategy.id}>
            <span className="swatch" style={{ background: seriesColor(strategy.id) }} />
            {strategyLabel(strategy)}
          </span>
        ))}
        {ghostChanged || poolMoved ? (
          <span>
            <span className="line-key" style={{ background: "var(--text-muted)" }} />
            Before the last action
          </span>
        ) : null}
        {zone ? (
          <span>
            <span className="swatch chart-zone-key" />
            {zone.label}
          </span>
        ) : null}
        {proposed.length > 0 ? (
          <span>
            <span className="swatch chart-proposed-key" />
            Proposed, not yet placed
          </span>
        ) : null}
      </div>

      <div className="chart" ref={frame}>
        <svg
          height={HEIGHT}
          role="img"
          tabIndex={0}
          aria-label={`Liquidity by price for ${String(strategies.length)} strategies. Pool price ${poolPrice}${
            referencePrice ? `, reference price ${referencePrice}` : ""
          } ${pair}. Use the arrow keys to read each price interval.`}
          onPointerMove={onPointerMove}
          onPointerLeave={() => {
            setFocus(null);
          }}
          onFocus={() => {
            setFocus(intervalAt(profile.ticks, pool.tick));
          }}
          onBlur={() => {
            setFocus(null);
          }}
          onKeyDown={onKeyDown}
        >
          {Y_GRID_FRACTIONS.map((fraction) => (
            <g key={fraction}>
              <line
                className="chart-grid"
                x1={MARGIN.left}
                x2={MARGIN.left + plotWidth}
                y1={y(peak * fraction)}
                y2={y(peak * fraction)}
              />
              {peak > 0 ? (
                <text className="chart-label" x={MARGIN.left - 8} y={y(peak * fraction) + 4} textAnchor="end">
                  {formatLiquidity(BigInt(Math.round(peak * fraction)))}
                </text>
              ) : null}
            </g>
          ))}

          {focused !== null ? (
            <rect
              x={Math.min(x(profile.ticks[focused] ?? domain[0]), x(profile.ticks[focused + 1] ?? domain[1]))}
              y={MARGIN.top}
              width={Math.abs(x(profile.ticks[focused + 1] ?? domain[1]) - x(profile.ticks[focused] ?? domain[0]))}
              height={baseline - MARGIN.top}
              fill="var(--surface-sunken)"
            />
          ) : null}

          {zone ? (
            <rect
              className="chart-zone"
              x={Math.min(x(zone.tickLower), x(zone.tickUpper))}
              y={MARGIN.top}
              width={Math.abs(x(zone.tickUpper) - x(zone.tickLower))}
              height={baseline - MARGIN.top}
            />
          ) : null}

          {strategies.map((strategy, series) => (
            <g key={strategy.id} data-dim={selectedId !== null && strategy.id !== selectedId}>
              <path className="chart-band" d={bandPath(profile, series, x, y)} fill={seriesColor(strategy.id)} />
              <path
                className="chart-band-top"
                d={outlinePath(profile, series, x, y)}
                stroke={seriesColor(strategy.id)}
              />
            </g>
          ))}

          {proposed.map((span, index) => (
            <rect
              key={index}
              className="chart-proposed"
              x={Math.min(x(span.tickLower), x(span.tickUpper))}
              y={MARGIN.top + 6}
              width={Math.abs(x(span.tickUpper) - x(span.tickLower))}
              height={baseline - MARGIN.top - 6}
            />
          ))}

          {ghost && ghostChanged ? <path className="chart-ghost" d={totalOutlinePath(ghost, x, y)} /> : null}

          <line className="chart-axis" x1={MARGIN.left} x2={MARGIN.left + plotWidth} y1={baseline} y2={baseline} />
          {xTicks(domain).map((tick) => (
            <text key={tick} className="chart-label" x={x(tick)} y={baseline + 16} textAnchor="middle">
              {formatPrice(priceFromTick(tick, shape), 4)}
            </text>
          ))}
          <text className="chart-axis-title" x={MARGIN.left + plotWidth / 2} y={HEIGHT - 6} textAnchor="middle">
            Price ({pair})
          </text>
          <text className="chart-axis-title" x={MARGIN.left - 8} y={MARGIN.top - 8} textAnchor="end">
            Liquidity
          </text>

          {poolMoved ? (
            <g className="chart-marker" style={{ transform: `translateX(${String(x(before.pool.tick))}px)` }}>
              <line className="chart-marker-line" data-kind="before" y1={MARGIN.top} y2={baseline} />
            </g>
          ) : null}

          {pool.reference ? (
            <g className="chart-marker" style={{ transform: `translateX(${String(x(pool.reference.tick))}px)` }}>
              <line className="chart-marker-line" data-kind="reference" y1={REFERENCE_LABEL_Y + 6} y2={baseline} />
              <rect
                className="chart-marker-shape"
                x={-5}
                y={REFERENCE_LABEL_Y + 1}
                width={10}
                height={10}
                transform={`rotate(45 0 ${String(REFERENCE_LABEL_Y + 6)})`}
              />
              <MarkerLabel x={x(pool.reference.tick)} y={REFERENCE_LABEL_Y} width={width}>
                Reference {referencePrice}
              </MarkerLabel>
            </g>
          ) : null}

          <g className="chart-marker" style={{ transform: `translateX(${String(x(pool.tick))}px)` }}>
            <line className="chart-marker-line" data-kind="pool" y1={POOL_LABEL_Y + 6} y2={baseline} />
            <MarkerLabel x={x(pool.tick)} y={POOL_LABEL_Y} width={width}>
              Pool {poolPrice}
            </MarkerLabel>
          </g>
        </svg>

        {!hasLiquidity ? (
          <p className="muted" style={{ position: "absolute", left: MARGIN.left + 12, top: MARGIN.top + 24 }}>
            No liquidity in ranges yet. Seed a strategy, then rebalance it into ranges.
          </p>
        ) : null}

        {focused !== null ? (
          <IntervalTooltip
            pool={pool}
            strategies={strategies}
            profile={profile}
            interval={focused}
            left={Math.min(
              Math.max(
                Math.min(x(profile.ticks[focused] ?? domain[0]), x(profile.ticks[focused + 1] ?? domain[1])) + 12,
                0,
              ),
              Math.max(width - TOOLTIP_WIDTH, 0),
            )}
          />
        ) : null}
      </div>

      <details>
        <summary>Show ranges as a table</summary>
        <RangesTable pool={pool} strategies={strategies} />
      </details>
    </div>
  );
}

interface MarkerLabelProps {
  x: number;
  y: number;
  width: number;
  children: ReactNode;
}

/** A marker's label sits beside its line, on whichever side has room. */
function MarkerLabel({ x, y, width, children }: MarkerLabelProps): ReactNode {
  const onRight = x < width * 0.6;
  return (
    <text className="chart-marker-label" x={onRight ? 8 : -8} y={y + 4} textAnchor={onRight ? "start" : "end"}>
      {children}
    </text>
  );
}

interface IntervalTooltipProps extends PoolView {
  profile: Profile;
  interval: number;
  left: number;
}

function IntervalTooltip({ pool, strategies, profile, interval, left }: IntervalTooltipProps): ReactNode {
  const from = profile.ticks[interval];
  const to = profile.ticks[interval + 1];
  if (from === undefined || to === undefined) return null;
  const shape = shapeOf(pool);
  const prices = [priceFromTick(from, shape), priceFromTick(to, shape)].sort((a, b) => a - b);
  const rows = strategies
    .map((strategy, series) => ({ strategy, liquidity: profile.levels[series]?.[interval] ?? 0 }))
    .filter((row) => row.liquidity > 0);
  return (
    <div className="chart-tooltip" style={{ left, width: TOOLTIP_WIDTH }}>
      <div className="chart-tooltip-row">
        <span>Price</span>
        <strong>
          {formatPrice(prices[0] ?? 0, 5)} to {formatPrice(prices[1] ?? 0, 5)}
        </strong>
      </div>
      <div className="chart-tooltip-row">
        <span>Ticks</span>
        <strong>
          {from} to {to}
        </strong>
      </div>
      {rows.length === 0 ? <div className="muted">No liquidity here</div> : null}
      {rows.map(({ strategy, liquidity }) => (
        <div className="chart-tooltip-row" key={strategy.id}>
          <span>
            <span className="line-key" style={{ background: seriesColor(strategy.id) }} />
            {strategyLabel(strategy)}
          </span>
          <strong>{formatLiquidity(BigInt(Math.round(liquidity)))}</strong>
        </div>
      ))}
    </div>
  );
}

function RangesTable({ pool, strategies }: PoolView): ReactNode {
  const shape = shapeOf(pool);
  const rows = strategies.flatMap((strategy) => strategy.positions.map((position) => ({ strategy, position })));
  if (rows.length === 0) return <p className="muted">No ranges.</p>;
  return (
    <div className="table-scroll">
      <table>
        <thead>
          <tr>
            <th>Strategy</th>
            <th>Lower tick</th>
            <th>Upper tick</th>
            <th>Price range</th>
            <th>Liquidity</th>
          </tr>
        </thead>
        <tbody>
          {rows.map(({ strategy, position }, index) => {
            const prices = [priceFromTick(position.tickLower, shape), priceFromTick(position.tickUpper, shape)].sort(
              (a, b) => a - b,
            );
            return (
              <tr key={`${String(strategy.id)}-${String(index)}`}>
                <td>{strategyLabel(strategy)}</td>
                <td>{position.tickLower}</td>
                <td>{position.tickUpper}</td>
                <td>
                  {formatPrice(prices[0] ?? 0, 5)} to {formatPrice(prices[1] ?? 0, 5)}
                </td>
                <td>{formatLiquidity(position.liquidity)}</td>
              </tr>
            );
          })}
        </tbody>
      </table>
    </div>
  );
}

/** Tracks the rendered width of the chart's frame, so the plot can be laid out in real pixels. */
function useWidth(): [(node: HTMLDivElement | null) => void, number] {
  const [node, setNode] = useState<HTMLDivElement | null>(null);
  const [width, setWidth] = useState(FALLBACK_WIDTH);
  const observer = useRef<ResizeObserver | null>(null);

  useEffect(() => {
    if (!node) return undefined;
    observer.current = new ResizeObserver((entries) => {
      const measured = entries[0]?.contentRect.width;
      if (measured !== undefined && measured > 0) setWidth(measured);
    });
    observer.current.observe(node);
    return () => {
      observer.current?.disconnect();
    };
  }, [node]);

  return [setNode, width];
}

/** The tick window to draw: every range, both prices, what was there before and any extra spans, with some air. */
function tickDomain(
  pool: PoolState,
  strategies: readonly StrategyState[],
  before: PoolView | null,
  spans: readonly TickSpan[],
): [number, number] {
  const spacing = pool.key.tickSpacing;
  const points = [pool.tick];
  if (pool.reference) points.push(pool.reference.tick);
  for (const span of spans) points.push(span.tickLower, span.tickUpper);
  for (const view of [{ pool, strategies }, ...(before ? [before] : [])]) {
    points.push(view.pool.tick);
    for (const strategy of view.strategies) {
      for (const position of strategy.positions) points.push(position.tickLower, position.tickUpper);
    }
  }
  const low = Math.min(...points);
  const high = Math.max(...points);
  const padding = Math.max(spacing * 6, Math.round((high - low) * 0.12));
  return [alignDown(low - padding, spacing), alignDown(high + padding, spacing) + spacing];
}

function buildProfile(strategies: readonly StrategyState[], domain: readonly [number, number]): Profile {
  const edges = new Set<number>(domain);
  for (const strategy of strategies) {
    for (const position of strategy.positions) {
      edges.add(clamp(position.tickLower, domain));
      edges.add(clamp(position.tickUpper, domain));
    }
  }
  const ticks = [...edges].sort((a, b) => a - b);
  const levels = strategies.map((strategy) =>
    ticks.slice(0, -1).map((from, index) => {
      const to = ticks[index + 1] ?? from;
      return (
        strategy.positions
          .filter((position) => position.tickLower <= from && position.tickUpper >= to)
          // Display only: liquidity as a float is exact enough to set a bar's height.
          .reduce((sum, position) => sum + Number(position.liquidity), 0)
      );
    }),
  );
  return { ticks, levels };
}

function clamp(tick: number, domain: readonly [number, number]): number {
  return Math.min(Math.max(tick, domain[0]), domain[1]);
}

function totalsOf(profile: Profile): number[] {
  return profile.ticks
    .slice(0, -1)
    .map((_, interval) => profile.levels.reduce((sum, level) => sum + (level[interval] ?? 0), 0));
}

function sameProfile(a: Profile, b: Profile): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

function intervalAt(ticks: readonly number[], tick: number): number | null {
  for (let index = 0; index < ticks.length - 1; index += 1) {
    const from = ticks[index];
    const to = ticks[index + 1];
    if (from !== undefined && to !== undefined && tick >= from && tick < to) return index;
  }
  return null;
}

function xTicks(domain: readonly [number, number]): number[] {
  const step = (domain[1] - domain[0]) / (X_TICK_COUNT + 1);
  return Array.from({ length: X_TICK_COUNT }, (_, index) => Math.round(domain[0] + step * (index + 1)));
}

type Scale = (value: number) => number;

/** Height of everything stacked below a series in one interval. */
function floorOf(profile: Profile, series: number, interval: number): number {
  return profile.levels.slice(0, series).reduce((sum, level) => sum + (level[interval] ?? 0), 0);
}

/** The filled area of one series: its stacked band across every interval. */
function bandPath(profile: Profile, series: number, x: Scale, y: Scale): string {
  const level = profile.levels[series] ?? [];
  const parts: string[] = [];
  level.forEach((value, interval) => {
    if (value === 0) return;
    const left = x(profile.ticks[interval] ?? 0);
    const right = x(profile.ticks[interval + 1] ?? 0);
    const bottom = y(floorOf(profile, series, interval));
    const top = y(floorOf(profile, series, interval) + value);
    parts.push(`M${String(left)},${String(bottom)}V${String(top)}H${String(right)}V${String(bottom)}Z`);
  });
  return parts.join("");
}

/** The top and sides of one series, drawn as a line so stacked bands stay distinct. */
function outlinePath(profile: Profile, series: number, x: Scale, y: Scale): string {
  const level = profile.levels[series] ?? [];
  return stepOutline(
    profile.ticks,
    level.map((value, interval) =>
      value === 0
        ? null
        : { bottom: floorOf(profile, series, interval), top: floorOf(profile, series, interval) + value },
    ),
    x,
    y,
  );
}

function totalOutlinePath(profile: Profile, x: Scale, y: Scale): string {
  return stepOutline(
    profile.ticks,
    totalsOf(profile).map((total) => (total === 0 ? null : { bottom: 0, top: total })),
    x,
    y,
  );
}

/** Traces each run of occupied intervals: up its left side, along the steps of its top, down its right. */
function stepOutline(
  ticks: readonly number[],
  blocks: readonly ({ bottom: number; top: number } | null)[],
  x: Scale,
  y: Scale,
): string {
  let path = "";
  blocks.forEach((block, interval) => {
    if (!block) return;
    const previous = interval > 0 ? blocks[interval - 1] : null;
    const next = blocks[interval + 1] ?? null;
    const left = String(x(ticks[interval] ?? 0));
    const right = String(x(ticks[interval + 1] ?? 0));
    path += previous ? `V${String(y(block.top))}` : `M${left},${String(y(block.bottom))}V${String(y(block.top))}`;
    path += `H${right}`;
    if (!next) path += `V${String(y(block.bottom))}`;
  });
  return path;
}
