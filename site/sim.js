// The simulation model. Pure functions, no DOM.
// A simplified model of the vault's no-swap rebalance and of CharterEpochs._close.
// It is an illustration: not contract output, and not a forecast.
const SIM = (() => {
  const POOL_FEE = 0.003; // the static policy's 0.30% swap fee
  const BAND = 0.0001; // a tier moves only outside one basis point
  const MAX_TIER = 8;
  const PROTOCOL_CUT = 0.1; // of each performance fee
  const BOUNTY = 5; // quote tokens per executed directive
  const START_VALUE = 100000; // each strategy's first deposits, in quote tokens
  const BASE_CAPACITY = 150000; // the pool's tier 0 deposit cap
  const STEPS_PER_EPOCH = 28; // a 7-day epoch in 6-hour steps
  const STEPS_PER_DAY = 4;
  const START_PRICE = 100;

  function mulberry32(seed) {
    let a = seed >>> 0;
    return () => {
      a = (a + 0x6d2b79f5) | 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function gaussian(rng) {
    let u = 0;
    while (u === 0) u = rng();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * rng());
  }

  /** Token amounts of a position at square-root price q. */
  function positionAmounts(s, q) {
    if (s.L === 0) return [0, 0];
    const c = Math.min(Math.max(q, s.a), s.b);
    return [s.L * (1 / c - 1 / s.b), s.L * (c - s.a)];
  }

  /** Everything the strategy holds: base, and quote with the swap fees it has earned. */
  function holdings(s, q) {
    const [px, py] = positionAmounts(s, q);
    return [s.x + px, s.y + py + s.fees];
  }

  function navOf(s, q) {
    const [x, y] = holdings(s, q);
    return x * q * q + y;
  }

  /** Place one range of the curator's width where the tokens already held fill it. */
  function place(s, x, y, q) {
    const w = 1 + s.halfWidth; // square-root ratio of the range's edges
    s.x = 0;
    s.y = 0;
    if (x <= 1e-12 && y <= 1e-12) {
      s.L = 0;
      return;
    }
    if (x <= 1e-12) {
      s.a = q / w;
      s.b = q;
      s.L = y / (q - s.a);
      return;
    }
    if (y <= 1e-12) {
      s.a = q;
      s.b = q * w;
      s.L = x / (1 / q - 1 / s.b);
      return;
    }
    const B = y / q - x * q;
    s.a = (-B + Math.sqrt(B * B + (4 * x * y) / w)) / (2 * x);
    s.b = s.a * w;
    s.L = y / (q - s.a);
  }

  /** The no-swap rebalance: take the position back, pay the executor, place the same tokens. */
  function rebalance(s, q) {
    const [x, y] = holdings(s, q);
    const bounty = Math.min(BOUNTY, y);
    s.bounties += bounty;
    s.fees = 0;
    place(s, x, y - bounty, q);
    s.rebalancesThisEpoch += 1;
    s.rebalances += 1;
  }

  function wantsRebalance(s, q) {
    if (s.L === 0) return true;
    const half = Math.log(1 + s.halfWidth);
    if (q >= s.b || q <= s.a) {
      // Out of range. A chaser follows at once; the others wait until the price has moved
      // on by half a range width, so they do not pay a bounty at every step of a trend.
      const beyond = q >= s.b ? Math.log(q / s.b) : Math.log(s.a / q);
      return s.chases || beyond > half;
    }
    if (!s.chases) return false;
    // In range, a chaser still re-centres once the price has drifted halfway to an edge.
    return Math.abs(Math.log(q / Math.sqrt(s.a * s.b))) > 0.5 * half;
  }

  /** CharterEpochs._close, in floating point. */
  function close(s, q, p) {
    const [x, y] = holdings(s, q);
    const nav = x * q * q + y;
    const hodl = s.startX * q * q + s.startY;
    const excess = hodl > 0 ? (nav * s.startSupply) / s.supply / hodl : 1;
    let index = s.index * excess;
    let lasting = index;
    for (let i = 0; i < p.feeWait; i += 1) lasting = Math.min(lasting, s.closes[i]);
    let cut = 0;
    if (lasting > s.highWaterMark) {
      cut = (lasting - s.highWaterMark) * p.performanceFee;
      const feeShares = (s.supply * cut) / (index - cut);
      const net = index - cut;
      s.highWaterMark = (lasting * net) / index;
      if (p.feeWait !== 0) {
        s.peak = (s.peak * net) / index;
        for (let i = 0; i < p.feeWait; i += 1) s.closes[i] = (s.closes[i] * net) / index;
      }
      index = net;
      s.supply += feeShares;
      s.curatorShares += feeShares * (1 - PROTOCOL_CUT);
    }
    if (p.feeWait !== 0) s.closes[s.epoch % p.feeWait] = index;
    if (index > s.peak) s.peak = index;
    s.index = index;
    const tierBefore = s.tier;
    if (excess >= 1 + BAND) s.tier = Math.min(s.tier + 1, MAX_TIER);
    else if (excess + BAND <= 1) s.tier = Math.max(s.tier - 1, 0);
    s.epoch += 1;
    s.rebalancesThisEpoch = 0;
    s.startX = x;
    s.startY = y;
    s.startSupply = s.supply;
    return { excess, index, cut, tierBefore };
  }

  /** Deposits and withdrawals are in kind and pro rata, so every amount scales together. */
  function scale(s, g) {
    s.x *= g;
    s.y *= g;
    s.L *= g;
    s.fees *= g;
    s.startX *= g;
    s.startY *= g;
    // Depositors mint or burn the difference; fee shares stay with the curator and treasury.
    s.supply *= g;
    s.startSupply *= g;
  }

  function newStrategy(c, q) {
    const s = {
      key: c.key,
      halfWidth: c.halfWidth,
      maxRebalances: c.maxRebalances,
      chases: Boolean(c.chases),
      x: 0,
      y: 0,
      L: 0,
      a: 0,
      b: 0,
      fees: 0,
      supply: START_VALUE,
      startSupply: START_VALUE,
      curatorShares: 0,
      index: 1,
      highWaterMark: 1,
      peak: 1,
      closes: [0, 0, 0, 0, 0, 0, 0, 0], // a slot is 0 until a close fills it, as in the vault
      tier: 0,
      epoch: 0,
      rebalancesThisEpoch: 0,
      refusedThisEpoch: 0,
      rebalances: 0,
      refused: 0,
      bounties: 0,
      safeMode: false,
      exited: false,
      exitIndex: 1,
      curatorValue: 0,
    };
    // The first deposit: half of its value in each token, placed in the curator's range.
    const base = START_VALUE / 2 / (q * q);
    place(s, base, START_VALUE / 2, q);
    s.startX = base;
    s.startY = START_VALUE / 2;
    return s;
  }

  /**
   * Run the whole scenario. `p`: seed, dailyVolatility, activity (the pool's daily
   * uninformed volume as a multiple of its starting deposits), performanceFee, feeWait,
   * drawdownLimit, epochs, curators[{key, halfWidth, maxRebalances, chases}].
   */
  function run(p) {
    const rng = mulberry32(p.seed);
    const sigma = p.dailyVolatility / Math.sqrt(STEPS_PER_DAY);
    const steps = p.epochs * STEPS_PER_EPOCH;
    let q = Math.sqrt(START_PRICE);
    const strategies = p.curators.map((c) => newStrategy(c, q));
    const noisePerStep = (p.activity * START_VALUE * strategies.length) / STEPS_PER_DAY;

    const price = [START_PRICE];
    const series = strategies.map((s) => ({
      key: s.key,
      live: [1], // the index as it would read if the epoch were marked now
      lower: [s.a * s.a],
      upper: [s.b * s.b],
    }));
    const events = [];
    const snapshot = () =>
      strategies.map((s) => {
        const value = s.exited ? 0 : navOf(s, q);
        return {
          key: s.key,
          index: s.exited ? s.exitIndex : s.index,
          tier: s.tier,
          capacity: BASE_CAPACITY * 2 ** s.tier,
          deposits: value,
          rebalances: s.rebalances,
          refused: s.refused,
          bounties: s.bounties,
          curatorEarned: s.exited ? s.curatorValue : (s.curatorShares / s.supply) * value,
          safeMode: s.safeMode,
        };
      });
    const snapshots = [snapshot()]; // the start, then one per closed epoch

    // Safe mode. What depositors do next is this model's assumption: they all leave at once,
    // which the vault always allows.
    const freeze = (s, index, step, epoch) => {
      events.push({ step, epoch, key: s.key, kind: "frozen", value: 1 - index / s.peak, index });
      s.safeMode = true;
      s.exited = true;
      s.exitIndex = index;
      s.curatorValue = (s.curatorShares / s.supply) * navOf(s, q);
    };

    for (let t = 1; t <= steps; t += 1) {
      const q0 = q;
      q = q0 * Math.exp(0.5 * (sigma * gaussian(rng) - 0.5 * sigma * sigma));
      const live = strategies.filter((s) => !s.exited);

      // Swap fees. Arbitrage moves the price through each range it crosses; uninformed
      // trades are shared by the liquidity in range at the new price.
      let active = 0;
      for (const s of live) {
        if (s.L === 0) continue;
        const lo = Math.min(Math.max(Math.min(q0, q), s.a), s.b);
        const hi = Math.min(Math.max(Math.max(q0, q), s.a), s.b);
        s.fees += POOL_FEE * s.L * (hi - lo);
        if (q > s.a && q < s.b) active += s.L;
      }
      for (const s of live) {
        if (s.L !== 0 && q > s.a && q < s.b) s.fees += (POOL_FEE * noisePerStep * s.L) / active;
      }

      // Directives. The charter's rate limit refuses the ones over it.
      for (const s of live) {
        if (!wantsRebalance(s, q)) continue;
        if (s.rebalancesThisEpoch >= s.maxRebalances) {
          s.refused += 1;
          s.refusedThisEpoch += 1;
          continue;
        }
        rebalance(s, q);
      }

      const closing = t % STEPS_PER_EPOCH === 0;
      const epoch = Math.ceil(t / STEPS_PER_EPOCH);
      strategies.forEach((s, i) => {
        const out = series[i];
        const gone = () => {
          out.lower.push(null);
          out.upper.push(null);
        };
        if (s.exited) {
          out.live.push(null);
          gone();
          return;
        }
        if (!closing) {
          const hodl = s.startX * q * q + s.startY;
          const index = s.index * (navOf(s, q) / hodl);
          out.live.push(index);
          // Anyone may `poke` between closes; it applies the same drawdown test.
          if (index < s.peak * (1 - p.drawdownLimit)) {
            freeze(s, index, t, epoch);
            gone();
            return;
          }
          out.lower.push(s.L === 0 ? null : s.a * s.a);
          out.upper.push(s.L === 0 ? null : s.b * s.b);
          return;
        }

        const result = close(s, q, p);
        out.live.push(result.index);
        if (s.refusedThisEpoch > 0) {
          events.push({ step: t, epoch, key: s.key, kind: "refused", value: s.refusedThisEpoch });
          s.refusedThisEpoch = 0;
        }
        if (result.cut > 0) events.push({ step: t, epoch, key: s.key, kind: "fee", value: result.cut / (result.index + result.cut) });
        if (s.tier !== result.tierBefore) {
          events.push({ step: t, epoch, key: s.key, kind: s.tier > result.tierBefore ? "tierUp" : "tierDown", value: s.tier });
        }
        if (result.index < s.peak * (1 - p.drawdownLimit)) {
          freeze(s, result.index, t, epoch);
          gone();
          return;
        }
        // Deposits follow the record: an assumption of this model, not a rule of the vault.
        const value = navOf(s, q);
        const capacity = BASE_CAPACITY * 2 ** s.tier;
        if (result.excess >= 1 + BAND && value < capacity) scale(s, Math.min(1.25, capacity / value));
        else if (result.excess + BAND <= 1) scale(s, 0.9);
        out.lower.push(s.L === 0 ? null : s.a * s.a);
        out.upper.push(s.L === 0 ? null : s.b * s.b);
      });
      price.push(q * q);
      if (closing) snapshots.push(snapshot());
    }

    return { price, series, events, snapshots, steps, stepsPerEpoch: STEPS_PER_EPOCH };
  }

  return { run, STEPS_PER_EPOCH, STEPS_PER_DAY, BASE_CAPACITY, START_VALUE, BOUNTY, POOL_FEE, PROTOCOL_CUT, MAX_TIER };
})();

if (typeof module !== "undefined") module.exports = SIM;
