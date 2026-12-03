# Charter: Architecture Design

Repository copy written 25 November 2026 from the living design document
(https://claude.ai/artifact/HBgt8CRSUQG91YfwwcgMtw). Gaps found after it was written are
listed in [`HANDOFF.md`](HANDOFF.md), section 5, and are not yet folded in here.

## Summary and scope

Charter is a Uniswap v4 hook system that lets a curator direct pooled LP capital without
ever holding it or trading it. Depositors hold shares in a curator's strategy. The
curator's only power is to say where the strategy's liquidity sits, and every instruction
is checked on-chain against the strategy's charter before it runs.

Three terms carry the design. A **charter** is a strategy's on-chain rulebook: range
bounds, rate limits, fee terms and a timelock. A **directive** is a rebalance instruction
the curator signs off-chain under that charter. A **record** is the per-epoch performance
entry the vault writes for each strategy.

| Area | In the hookathon build | Deferred |
| --- | --- | --- |
| Custody | Vault-owned positions; the hook rejects liquidity from anyone else | Native ETH pools |
| Curator control | EIP-712 signed directives, executable by anyone for a bounty | Curator swaps of inventory (excluded by design) |
| Rules | Per-strategy charter with range bounds, rate limits, fee terms and timelock | Governance votes |
| Accountability | Epoch record against HODL, high-watermark performance fee set aside in escrow and paid once its gain has lasted, capacity tiers, safe mode | Clawback of a fee already paid; fee escrow kept by level |
| Exits | Always-open in-kind withdrawal; migration between strategies on one pool | Cross-pool migration |
| Stock module | Market-hours pool policy on one stock/USDC pool, fed by a replayed price feed | Live Chainlink or Pyth equity feed, multi-stock baskets, overnight and session tokens |
| Demo | Scripted scenario on a local chain and a public testnet | A full web app |

## Key design decisions

Thirteen choices fix the shape of the system. Three of them change what was described at
registration, and are marked.

| # | Decision | Why | Alternative rejected |
| --- | --- | --- | --- |
| 1 | Curators place liquidity and never swap. A rebalance redeploys the tokens the strategy already holds; whatever does not fit stays idle or goes into a single-sided range. | The trust claim becomes one sentence. There is no swap to sandwich and no rebalance cost to bound. | Swapping on rebalance with an oracle slippage bound. |
| 2 | Custody sits in a vault contract. The hook only gates liquidity and prices swaps. | Keeps the hook small and under the 24 KB code limit, with one custody surface to review. | All logic inside the hook contract. |
| 3 | Many strategies share one pool. Positions are told apart by a salt equal to the strategy id. | Curators compete for the same order flow, so records are comparable. Depth is not split, and migration stays inside the pool. | One pool per strategy. |
| 4 | **Changed.** The swap fee is a pool-level policy, not a curator lever. | A v4 pool charges one fee per swap, so curators sharing a pool cannot each set it. | A fee setting inside each directive. |
| 5 | **Changed.** Shares are plain ERC-20, minted and redeemed in kind and pro rata. | ERC-4626 is single-asset; a two-token LP share cannot comply without swapping. In-kind exits need no oracle. | Single-asset ERC-4626 deposits. |
| 6 | Performance is marked at the oracle reference price, with positions valued as if the pool sat at that price. | This is the lowest defensible mark, and moving the pool price cannot raise it. | NAV from the pool's own TWAP. |
| 7 | The benchmark is HODL of the strategy's own start-of-epoch inventory. | It isolates market-making skill (fees minus adverse selection) from market direction. | A full-range LP benchmark, whose fee income cannot be computed on-chain. |
| 8 | **Changed.** No vote to fire a curator. Exit, migration and safe mode do that job. | A share-weighted vote invites deposit-and-vote attacks and adds little when exit is always open. | Share-weighted curator removal. |
| 9 | The capacity schedule belongs to the pool, not the charter. | A curator must not be able to grant themselves capacity. | Capacity limits written by the curator. |
| 10 | The limit on executor bounties belongs to the pool, not the charter. | The curator sets the bounty and may execute their own directives, so a bounty only the charter bounds is a way to pay themselves from depositors' tokens. | A bounty bounded by the charter's own rate limit alone. |
| 11 | The protocol's cut of performance fees is set by an owner, in a contract outside the vault. The vault holds the cut to 20% itself. | The owner asked for a cut that can change. Outside the vault the role costs it no code and has no reach into it: the owner can redirect part of a curator's fee and nothing else. | A cut fixed at deployment; an owner role inside the vault. |
| 12 | A pool can make a gain outlast up to eight closes before its performance fee is paid, and then pays only on the part that stayed. The pool creator sets the wait. | A fee paid at the close that earns it pays for luck: in a toy model a curator with no skill collects about 1% of the strategy a year at 2% weekly volatility, and more the wilder the strategy. The curator is the one paid, so the wait is not theirs to set. | A wait set by the curator, or one constant for every strategy. Escrowed fee shares were set against the wait on 30 November as the same pay with more machinery; decision 13 adds an escrow for another reason, and the wait now decides when it is paid. |
| 13 | **Changed 3 December.** The performance fee is set aside in escrow at every mark (each deposit, `poke` and close) and paid at a close once its gain has lasted. Escrow for a gain given back is burned. | Minted at the close, the fee diluted every share alike, so a deposit made after a gain paid part of the fee on it (a review finding). With the fee set aside first, a later share is priced net of it. | Paying the fee at each deposit and `poke`: exact only with no fee wait, and a curator collects on a mid-epoch high. Recording the fault as a known limit. Escrow kept in layers by level, which is more exact and not built. |

## System overview

Charter is two core contracts around the Uniswap v4 PoolManager: a vault that holds and
checks everything, and a hook that keeps other liquidity out and sets the swap fee.

```mermaid
flowchart TD
    Depositor -->|deposit, withdraw, migrate| Vault[CharterVault]
    Curator -->|signed directive| Executor
    Executor -->|execute| Vault
    Trader -->|swap| PM[Uniswap v4 PoolManager]
    Vault -->|liquidity, claims| PM
    PM -->|callbacks| Hook[CharterHook]
    Vault -->|mint, burn| Shares[CharterShares]
    Vault -->|reads price| Oracle[Reference oracle]
    Vault -->|checks ranges| Policy[Pool policy]
    Hook -->|asks fee| Policy
    Hook -->|reads price| Oracle
```

People act on the vault or trade on the pool. The vault is the only liquidity provider the
hook admits, and both read the same reference price.

| Contract | Responsibility |
| --- | --- |
| `CharterVault` | Strategies, share accounting, positions and idle balances. Deposits, withdrawals and migration. Verifies and executes directives. Closes epochs, mints fees, runs safe mode and charter timelocks. |
| `CharterVaultViews` | Every view and getter of the vault. The vault creates it and forwards to it, by `delegatecall`, any call it does not implement, so readers call the vault's address. It has only `view` and `pure` functions. |
| `CharterHook` | Creates pools with their oracle, policy, capacity schedule and bounty limit. Rejects liquidity that is not from the vault. Returns the policy's fee on each swap and reverts halted swaps. |
| `CharterShares` | Minimal ERC-20, one per strategy. Only the vault mints and burns. |
| `CharterSharesFactory` | Deploys share tokens, which keeps their creation code out of the vault. |
| `CharterMath` | Linked library for liquidity fitting, valuation and uncollected fees. |
| `CharterDirectives` | Linked library holding the EIP-712 digest and every check a directive must pass. |
| `CharterEpochs` | Linked library for the track record: the mark, the performance fee, capacity tiers and the drawdown limit. |
| `CharterProtocolFee` | The protocol's cut of performance fees and the owner who may set it. Holds no funds. |
| Pool policy | `StaticPolicy` or `MarketHoursPolicy`. View logic only; holds no funds. |
| Reference oracle | One adapter per feed type. `ReplayOracle` in this build. |

**Roles.** A depositor holds shares. A curator creates a strategy and signs directives. An
executor submits them. A pool creator calls the hook's `createPool` and picks the pool's
oracle, policy, capacity schedule and bounty limit, which cannot change afterwards. None of
these roles needs permission. The one privileged role is the owner of `CharterProtocolFee`,
who sets the protocol's cut of performance fees, up to 20%, and can do nothing else.

**Hook permissions.** The hook uses three callbacks: `beforeInitialize` (pools created
through `createPool` only), `beforeAddLiquidity` (vault only) and `beforeSwap` (fee and
halts). It returns no deltas. Its address is mined so its low bits match these flags, as
v4 requires.

**Code size.** Measured on 3 December, the vault is 17.3 KB of the 24 KB limit with
deposits, withdrawals, directives and the epoch record in place. Liquidity math, directive
checks and epoch accounting sit in linked libraries, share deployment in a factory, the
protocol's fee setting in its own contract and the views in a contract of their own, so the
vault keeps only custody and entry points.

**Views.** The vault's eleven views and nine getters are in `CharterVaultViews`, which is 6.0 KB.
The vault creates that contract in its constructor, from its own arguments, and its fallback
forwards to it by `delegatecall` any call the vault does not implement. Readers call the
vault's address as if the functions were its own. The views contract has only `view` and
`pure` functions, which the compiler holds to changing no state, and a test reads its ABI
and fails if any other kind is added. Its address is fixed at deployment. `CharterVaultBase`
declares the storage both contracts use, so they cannot disagree about its layout. A read
costs one `delegatecall` more than it would from the vault itself.

## Data model

Four structures define the system: the charter, the directive, the strategy state and the
epoch record. The definitions live in `src/libraries/CharterTypes.sol`.

The charter is set when a strategy is created and can only change through the timelock.

```solidity
struct Charter {
    // Range bounds, in ticks
    uint24 minWidth;              // narrowest range a directive may set
    uint24 maxWidth;              // widest range
    uint24 maxDistance;           // nearest range edge must lie within this of the reference tick
    uint24 maxSpotDeviation;      // pool tick must lie within this of the reference tick at execution
    uint8  maxRanges;             // ranges per directive, hard cap 4
    // Rate limits
    uint16 maxRebalancesPerEpoch;
    uint32 minRebalanceInterval;  // seconds
    // Accounting
    uint32 epochLength;           // seconds
    uint16 performanceFeeBps;     // share of excess return above the high-water mark
    uint16 maxDrawdownBps;        // excess-index drawdown that triggers safe mode
    // Safety and change control
    uint24 safeWidth;             // half-width of the safe-mode range
    uint32 timelock;              // delay on any charter change, seconds
    uint128 executorBounty;       // paid per executed directive, in the quote token
}
```

A directive names target ranges and the share of each token's inventory to place in each.

```solidity
struct Range {
    int24  tickLower;
    int24  tickUpper;
    uint16 share0Bps;   // share of the strategy's token0 inventory budgeted to this range
    uint16 share1Bps;   // share of its token1 inventory
}

struct Directive {
    uint256 strategyId;
    bytes32 charterHash;        // the charter the curator signed under
    uint64  nonce;              // must equal the strategy's current nonce
    uint64  validAfter;
    uint64  deadline;
    int24   triggerTickLower;   // executable only while the reference tick is inside this band
    int24   triggerTickUpper;
    Range[] ranges;
}
```

Strategy state lives in the vault, keyed by strategy id.

| Group | Fields | Notes |
| --- | --- | --- |
| Identity | `poolId`, `curator`, `shares` | `shares` is the strategy's ERC-20 token |
| Rules | `charter`, `charterHash`, `pendingCharterHash`, `pendingEta` | The hash binds directives to one rule set |
| Liquidity | `positions[]` of `(tickLower, tickUpper, liquidity)`, at most 4 | Owned by the vault in the PoolManager, salt = strategy id |
| Idle | `idle0`, `idle1` | Held as ERC-6909 claims in the PoolManager |
| Directive | `nonce`, `lastRebalanceAt`, `rebalancesThisEpoch` | |
| Epoch | `epoch`, `epochStart`, `start0`, `start1`, `startSupply` | What the epoch began with, and the share supply it belonged to |
| Record | `excessIndex`, `highWaterMark`, `peakIndex`, `recentCloses`, `tier`, `safeMode` | Indexes are 1e18-scaled and start at 1e18 with the first deposit. `recentCloses` holds the index at the closes inside the pool's fee wait |
| Fee escrow | `feeEscrow`, `accrualMark` | Shares the vault holds for a performance fee not yet paid, and the index they are set aside up to |

Each closed epoch writes one record and emits it as an event, which is what a leaderboard
reads.

```solidity
struct Record {
    uint64  closedAt;
    uint160 refSqrtPriceX96;   // reference price used for the mark
    uint128 navPerShare;       // one share in whole quote tokens, 1e18-scaled, before fee shares
    uint128 hodlPerShare;      // the start-of-epoch inventory behind one share, at the same price
    uint128 excessIndex;       // cumulative, net of performance fees paid and in escrow
    uint128 feeShares;         // shares paid to the curator and protocol out of the fee escrow
    uint16  rebalances;
    uint8   tier;
}
```

Pool configuration is fixed when a pool is created through the hook.

```solidity
struct PoolConfig {
    IReferenceOracle oracle;
    IPoolPolicy      policy;
    bool             quoteIsToken0;    // which currency the record is denominated in
    uint8            quoteDecimals;    // read from the quote token at creation
    uint8            maxTier;          // capacity doubles per tier up to this
    uint8            feeWaitEpochs;    // closes a gain must outlast before its fee is paid; 0 pays at once
    uint32           maxReferenceAge;  // seconds a reference may age while the market is open
    uint128          baseCapacity;     // tier 0 deposit cap, in the quote token
    uint128          maxBountyPerEpoch; // most a strategy may pay executors in one epoch, in the quote token
}
```

## Deposits and withdrawals

A share is a pro-rata claim on a strategy's positions and idle balances, and both
directions move tokens in kind. Minting needs no price, and redeeming touches neither the
oracle nor the hook.

**First deposit.** The account that opened the strategy, or its curator, calls `seed` with
any amounts of the two tokens worth at least one whole quote token. They start as idle
inventory. Shares minted equal the deposit's value at the reference price, in 18 decimals,
and the worth of 1,000 of the quote token's smallest units is locked: 1,000 share units on
an 18-decimal quote token and 1e15 on a 6-decimal one. This is the only mint that reads the
oracle price.

The first deposit fixes two things for everyone after it: the token mix every later
deposit must match, and the inventory the first epoch is measured against. That is why it
is not open to any caller or allowed at any size. Before 3 December it was both, and a
stranger's deposit of one unit could freeze a new strategy for good (see the security
analysis).

**Later deposits.** The caller names the shares to mint and the maximum of each token to
pay. The deposit begins with a mark, which sets the performance fee on any gain so far
aside in escrow (see the performance fee, below), so that `S` here already counts it. The
vault then collects pending fees into idle, so new shares cannot dilute them, and adds the
same fraction to every position and to both idle balances:

```text
dL_i    = ceil(L_i    * s / S)      for each position i
dIdle_k = ceil(idle_k * s / S)      for each token k
```

Rounding goes against the depositor. Because the depositor contributes exactly their
share of everything, the mint is neutral at any pool price, and a deposit followed by a
withdrawal returns no more than was paid.

**Capacity check.** A deposit reverts if the strategy is in safe mode or if its NAV after
the deposit would exceed its capacity tier. This check and the deposit's mark read the
oracle, so deposits pause when the reference is unavailable or stale.

**Withdrawals.** The caller burns `s` shares and receives `floor(L_i * s / S)` of each
position plus `floor(idle_k * s / S)` of each idle balance, with minimum amounts as
slippage protection. The path reads no oracle and has no pause. The hook implements no
remove-liquidity callback, so nothing in Charter can block it. Safe mode, a stale oracle,
a closed market and a pending charter change all leave it open.

The cost of that guarantee is that an exiting depositor receives whatever token mix the
strategy holds at that moment, not a single asset.

**Token movement.** A deposit pulls ERC-20 tokens from the depositor straight into the
PoolManager. Idle balances stay there as ERC-6909 claims owned by the vault, so rebalances
and migrations move no ERC-20 tokens at all. Fee-on-transfer and rebasing tokens are not
supported.

## Directive execution

Anyone can call `execute(directive, signature)`; the vault runs the directive only if
every check below passes, and otherwise reverts with a named reason. There is no keeper
role and no schedule to front-run.

1. **Strategy state.** The strategy is not in safe mode, and `directive.charterHash`
   equals the strategy's current charter hash.
2. **Signature.** The EIP-712 signature recovers to the curator. Contract curators are
   supported through ERC-1271. The domain binds chain id and vault address.
3. **Freshness.** `directive.nonce` equals the strategy's nonce, and the current time lies
   between `validAfter` and `deadline`.
4. **Rate limits.** Fewer than `maxRebalancesPerEpoch` directives have run this epoch, and
   `minRebalanceInterval` has passed since the last one. An epoch ends only when
   `checkpoint` closes it, and the count starts again there. Time alone does not reset it.
5. **Price sanity.** The oracle reference is usable, and the pool tick lies within
   `maxSpotDeviation` of the reference tick. This blocks execution at a manipulated pool
   price.
6. **Trigger.** The reference tick lies inside the directive's trigger band, edges
   included. The pool tick is not used, because a trader can nudge it.
7. **Range bounds.** There are at most `maxRanges` ranges. Each is aligned to tick
   spacing, between `minWidth` and `maxWidth` wide, and no further than `maxDistance` from
   the reference tick: a range that holds the reference is at distance zero, and any other
   is measured to its nearer edge. The token budgets sum to at most 100% each. A directive
   with no ranges is allowed and pulls everything back to idle.
8. **Pool policy.** The pool's policy module accepts the ranges. The market-hours policy,
   for example, requires wider ranges while the market is closed.
9. **Rebalance.** In one PoolManager unlock, the vault removes every position, which also
   collects fees. It pays the executor bounty, then mints each new range with the
   liquidity its token budgets allow at the current pool price. Anything left over stays
   idle.
10. **Bookkeeping.** The nonce increments, the new positions are stored, and a
    `DirectiveExecuted` event records ranges, liquidity, both ticks and the executor.

**One of many.** A curator can sign several directives under the same nonce, each with a
different trigger band, such as one layout if price rises past a level and another if it
falls. The first to execute voids the rest. The curator can also void all outstanding
directives by calling `cancel`, which bumps the nonce.

**No swaps.** A range that spans the current price needs both tokens in a fixed ratio, so
it uses the scarcer token fully and leaves some of the other. The curator can budget that
remainder to a single-sided range, which works as a resting order that rebuilds balance as
traders cross it. Inventory changes only when traders swap against the positions.

**Bounty.** The executor receives `executorBounty` in the quote token once the positions
are removed, or whatever the strategy then holds if that is less. It shows up in the
record as a cost. The curator sets the bounty and may execute their own directives, so
the pool bounds it: the vault accepts a charter only if `executorBounty` times
`maxRebalancesPerEpoch` is at most the pool's `maxBountyPerEpoch`, and refuses an epoch
of zero length. Bounties therefore take at most that amount from a strategy in each
epoch. An epoch lasts at least `epochLength` and ends at a checkpoint, so two epochs'
worth can be spent back to back across one. The limit is an amount, not a share: on a
strategy that holds little more than the limit, bounties can still take most of its
quote tokens.

**What a hostile curator can still do.** A curator can choose poor ranges inside the
bounds. The width and distance limits cap how much damage one rebalance can do, the
record exposes it, and the drawdown limit stops it.

## Track record

Once an epoch has run its length, anyone can call `checkpoint(strategyId)` to close it. The
call measures the strategy against holding its own start-of-epoch inventory, and that single
number drives the performance fee, the capacity tier and safe mode. The arithmetic lives in
the linked library `CharterEpochs`.

**Epochs.** A strategy's first epoch starts with its first deposit. An epoch can be closed
once `epochLength` has passed, and the next one starts at that moment, so an epoch lasts at
least `epochLength` and as much longer as it takes someone to call. A checkpoint needs a
usable reference and the pool policy's consent (`canCheckpoint`); while either is missing
the epoch stays open and the rebalance count is not reset.

**The mark.** The vault computes the strategy's token amounts as if the pool sat at the
oracle reference price `P`. With `a0` and `a1` the idle balances, those position amounts
and the fees the positions have earned, `S` the share supply, and `h0`, `h1`, `S0` the same
amounts and the supply as they stood when the epoch began (token1 as quote):

```text
nav  = a0 * P + a1
hodl = h0 * P + h1
```

Fees are counted where they lie and not collected. The arithmetic is the PoolManager's own,
the same that `previewDeposit` uses, and it needs no unlock; the fees reach idle with the
next deposit, withdrawal or rebalance.

**Why value positions at the reference price.** A position's real token mix depends on the
pool's current price, which anyone can move for a block. Valuing it at the mix it would
hold with the pool at the reference price gives the value left after arbitrage. That is
the lowest defensible mark, and pushing the pool price cannot raise it.

**Excess return and index.**

```text
x   = (nav / S) / (hodl / S0)     excess return for the epoch
E_t = E_(t-1) * x                 cumulative index, starts at 1
```

Deposits and withdrawals are in kind, so they change `nav` and `S` in proportion and leave
`x` alone but for rounding. The amounts and the supply are stored whole, not per share,
because a per-share amount of a 6-decimal token would carry too few digits. `x` above 1
means fees earned exceeded what the positions lost to price movement and bounties. A
strategy that only held its tokens scores 1, within a few units of rounding. Divisions
round down, against the curator.

**Dust is not scored.** The comparison is per share, so its precision is that of the
starting inventory scaled to the shares now at issue: `hodl * S / S0`. Once every holder
has left, that is what the locked shares hold, about 1,000 units, and a ratio of a few
units is rounding. An epoch is scored only while that amount is worth one whole quote
token; otherwise `x` is 1, which moves no fee, tier or drawdown test. The deposit that
finds a strategy in that state starts the comparison again from what the strategy then
holds. A real loss is still measured: it leaves the shares at issue, so `S / S0` stays
near 1 and the loss shows in `nav`. The rule is `CharterLimits.isMeasured`, used by the mark
and by `deposit`.

**Performance fee.** The fee applies only to the index above the high-water mark `H`, at
rate `phi` from the charter. It is paid in shares, so the curator is paid in the strategy
itself. It is set aside when a gain is measured and paid when the gain has lasted.

*Setting it aside.* Every mark starts by accruing the fee: `checkpoint`, `poke`, and the
mark each `deposit` begins with. The vault keeps an accrual mark `W`, the index the fee is
already set aside up to, with `W >= H`. Above it, the fee on the gain since is minted to the
vault itself, into the strategy's fee escrow `e`:

```text
c      = phi * (E - W)                when E > W
minted = S * c / (E - c)              shares, to the vault
E      = E - c                        the index is per share, with the escrow in the supply
W      = E
```

A share minted afterwards is priced with the escrow in the supply, so it does not pay for a
gain made before it existed. Before 3 December the fee was minted at the close and diluted
every share alike, so a deposit made after a gain paid part of the fee on it.

Minting changes what a share is worth without the strategy gaining or losing. So `H`, the
peak, the closes kept and the stored index are restated by `(E - c) / E`, and the epoch's
starting supply `S0` is scaled with the supply, which leaves the epoch's result `x` as it
was. Every stored index is therefore what a holder can redeem: per share, with the escrow
counted in the supply.

*Giving it back.* If a later mark finds the index below `W`, part of the gain the escrow was
for has gone. The escrow keeps what the gain still standing would have earned, and the rest
is burned:

```text
t(y)   = phi * (y - H) / (y - phi * (y - H))     fee shares per share for a gain up to y
kept   = e * t(E) / t(W)                          nothing when E <= H
burned = e - kept
W      = E
```

Burning lifts every share by `S / (S - burned)`, and the record is restated by that factor.
A fall of less than one part in 10^9 is rounding and burns nothing.

*Paying it.* A close pays the escrow whose gain has lasted to the curator and the protocol,
by transfer from the vault: nothing is minted then, and no index moves. Without a fee wait
that is all of it, and `H` rises to the close. With one mark at the close and none before
it, the shares paid are `S * c / (E - c)` for `c = phi * (E - H)`: the rule as it stood
before 3 December, number for number. A curator who loses ground earns nothing until the
index passes its old mark.

**Fee wait.** A fee paid at the close that earns it is a one-way bet: the gain pays the
curator and a loss that follows is the depositors' alone. A pool can therefore set
`feeWaitEpochs`, from 0 to 8. With a wait of `K`, a close pays the escrow only up to the
lowest of this close and the `K` closes before it:

```text
L    = min(E_t, E_(t-1), ..., E_(t-K))    the level the gain has held
paid = e * t(L) / t(W)                    when L > H, else 0; all of e once L reaches W
H    = L
```

What is not paid stays in escrow until its gain has lasted in its turn. A gain given back
inside the wait is never paid for: the mark that finds it gone burns its escrow. One partly
given back is paid for in the part that stayed, and ground regained is paid for once it has
lasted. With `K = 0` every close pays the whole escrow. Nothing can be paid before a
strategy has closed `K` epochs. The wait belongs to the pool, like the capacity schedule and
the bounty limit, because the curator is the one it restrains.

During the wait the index a strategy shows is already net of the fee in escrow. Before
3 December it was shown before the fee until the fee was minted.

**What the escrow does not settle.** Each of these has a `test_limit_` test in
`test/CharterFeeAccrual.t.sol` or is measured in the tests named.

- *A mark is what sets a fee aside, and a withdrawal makes none*, because it must never wait
  on an oracle. A holder who leaves after a gain and before any mark pays no fee on the
  gain since the last mark. Anyone may `poke`, and the curator has the reason to; nothing
  closes this while exit stays ungated.
- *The escrow is one pool for every share*, not an account for each holder. When a marked
  gain is given back, what is kept is in proportion to how far the index still stands above
  `H`, whoever the gain belonged to. If shares joined partway up, the escrow keeps too
  much: at most a quarter of the fee on the whole run above `H`, when the deposit is large,
  comes halfway up, and the run falls back to where it came in. In the test, 3.01 is paid
  where 2 was due; the late depositor and the first holder each pay 0.51 too much. Minted
  at the close, as before, that fee was 4, so the late depositor is better off and the first
  holder is worse off by the 0.51. A curator with capital of their own could arrange it.
  Settling it needs the escrow kept in layers by level, which is not built.
- *What a burn gives back goes to every share*, those that joined after the gain included
  and holders who have left excluded.
- *Escrow shares gain and lose with the strategy.* A fee set aside in two marks is a little
  larger than the same fee set aside in one, by what the first part gained in between: in
  the fee-wait test, 0.2% of the fee on a gain lost and regained.
- *A deposit's mark runs whenever the reference is usable*, even while the pool's policy
  forbids a checkpoint, as on a closed market. It closes nothing and tests nothing, and
  what it sets aside on a closed market's last price the next mark corrects. Deposits
  therefore pause exactly when they did before.

The toy model behind this choice draws each weekly excess return independently, with no
skill at all. It is not a market model, and it was run on the rule as it stood before
3 December; the escrow pays on the same levels and the figures were not run again. In it a 10% fee pays such a curator 0.98% of the
strategy a year at 2% weekly volatility with no wait, 0.67% with a wait of four and 0.52%
with a wait of eight. A curator with an edge of 0.2% a week loses less: 1.57%, 1.19% and
0.98%. The wait narrows the pay for luck; it does not remove it.

**Protocol cut.** A part of the fee shares goes to the protocol's treasury and the rest to
the curator. The cut and the treasury are set by the owner of `CharterProtocolFee`, a small
contract outside the vault. The vault holds the cut to 20% whatever that contract reports.
A change applies from the next checkpoint of every strategy, with no notice. It comes out
of the curator's fee and never out of depositors, and the owner has no other power.

**Capacity tiers.** An epoch that beats holding by a basis point or more raises the
strategy one tier, and one that trails it by as much lowers it, between 0 and the pool's
`maxTier`. Inside that band the tier stays, so rounding cannot move it. Capacity is
`baseCapacity * 2^tier`. It limits new deposits only; it never forces anyone out.

**Drawdown.** If the index falls more than `maxDrawdownBps` below its highest close, the
strategy enters safe mode. Anyone can also call `poke(strategyId)` between checkpoints to
run the same test on live values, so a breach does not wait for the epoch to end. A poke
writes nothing else: it does not close the epoch or move the index.

**Gaming the record.** Wash trading through one's own ranges does raise fees earned, but
the curator pays every unit of those fees and gets back only the performance-fee share of
them. It can buy a tier promotion at a real cost, and that cost lands with depositors. The
cost is small: one basis point of the strategy per tier, and nothing at all for a curator
who holds every share. Tiers therefore slow a new strategy down by one doubling per epoch;
they do not prove skill. Checkpoint timing gives little room, since anyone can close an
epoch the moment it has run out.

**What is not on-chain.** Each record is emitted as an event (`EpochClosed`) and not stored;
the vault keeps only the running index, mark, peak and tier. Time in range and a
fee-inclusive passive-LP comparison are derived off-chain from events. Computing them in
the hook would need per-tick accounting that v4 core no longer provides.

## Safe mode, charter changes and migration

These three mechanisms are what a depositor relies on when a curator underperforms or
wants to change the rules. None of them needs a vote, and none can delay a withdrawal.

### Safe mode

| Aspect | Behaviour |
| --- | --- |
| Trigger | The excess index falls more than `maxDrawdownBps` below its peak, found at a checkpoint or by anyone calling `poke`. The curator can also enter it at once by calling `freeze`, the answer to a leaked key. |
| Curator | Directives are rejected. |
| Deposits | Rejected, so capacity is frozen. |
| Liquidity | Anyone may call `applySafeLayout`, which moves all liquidity into one range centred on the reference tick with half-width `safeWidth`. The usual price-sanity check applies and nothing is swapped. |
| Exits | Withdrawals and migration out stay open. |
| Reopening | The curator calls `proposeReopen`; after the charter's timelock, `reopen` restores directives. The high-water mark is kept, so no fee accrues until losses are recovered. |

The safe layout is part of the charter, so depositors know in advance what the fallback
looks like.

### Charter changes

The curator calls `proposeCharter(strategyId, newCharter)`, which records the new hash and
an effective time of now plus the current timelock. After that time anyone can call
`applyCharter`; the curator can cancel before then. Handing the strategy to a new curator
address goes through the same path.

Applying a charter changes the charter hash, which voids every outstanding directive.
Because withdrawals are always open, the timelock is the depositor's notice period. The
vault enforces hard limits on any charter: a minimum timelock, a maximum performance fee,
a minimum epoch length, at most 4 ranges, and the pool's limit on bounties per epoch.

### Migration

`migrate(fromId, toId, shares, minSharesOut)` moves a depositor between two strategies on
the same pool in one transaction.

1. The vault burns the shares in the source strategy and removes the matching fraction of
   its positions and idle balances. The tokens stay inside the PoolManager as amounts owed
   to the vault.
2. It computes the most shares of the target strategy those amounts can mint at the
   target's current mix, adds them to the target's positions and idle balances, and mints
   the shares.
3. It sends any remainder to the depositor.

Nothing is swapped and no approval is needed. The target's capacity and safe-mode checks
apply. If the two strategies hold different token mixes, the remainder can be a large part
of the position, and the depositor receives it as tokens.

A strategy upgrade is the same operation: the curator opens a second strategy under a new
charter and depositors move when they choose.

## Pool policy and the market-hours module

Each pool has one policy module, fixed at creation, that sets the swap fee and can add
rules for directives. The core never depends on what kind of asset the pool trades; the
policy does.

```solidity
enum MarketStatus { Unknown, Closed, Open }

struct Reference {
    uint160 sqrtPriceX96;   // reference price in pool token order
    int24   tick;
    MarketStatus status;
    uint64  updatedAt;      // time of the price
    uint64  lastOpenAt;     // last time the market was seen open
}

interface IPoolPolicy {
    function swapFee(PoolKey calldata key, bool zeroForOne, int24 poolTick, Reference calldata ref)
        external view returns (uint24 feePips, bool halt);

    function checkDirective(PoolKey calldata key, Range[] calldata ranges, Reference calldata ref)
        external view returns (bool ok);

    function canCheckpoint(Reference calldata ref) external view returns (bool);
}
```

In `beforeSwap` the hook reads the reference, asks the policy for the fee, reverts if the
policy halts, and returns the fee with v4's override flag. Pools are created with the
dynamic-fee flag for this reason.

Two modules ship in the build. `StaticPolicy` charges a fixed fee and adds no rules; it is
the baseline for tests and ordinary pairs. `MarketHoursPolicy` is the stock module.

### MarketHoursPolicy

A tokenized stock trades all week while its reference market is open about 32.5 hours of
168. The module treats those as different regimes.

| Regime | Detected by | Swap fee | Directive rule | Checkpoint |
| --- | --- | --- | --- | --- |
| Session | Status Open and a fresh reference | `sessionFee` plus deviation capture | Charter bounds | Allowed |
| Closed | Status Closed | `closedFee + closedSlope * hoursSinceClose`, capped at `maxFee`. Swaps that would start beyond `closedBand` from the last close revert. | Minimum width multiplied by `closedWidthMultiplier` | Not allowed |
| Reopen | First fresh Open reference after Closed | Session fee; deviation capture now applies to the overnight gap | Charter bounds | Allowed |
| Unknown or stale | Status Unknown, or Open with a reference older than `maxStaleness` | Halt, or the closed-regime fee, per configuration | Rejected | Not allowed |

**Deviation capture.** When the pool price differs from the reference, the next trader who
moves it back is an arbitrageur taking value from LPs. The module charges that trade more,
in proportion to the gap it closes. With `d` the gap in ticks on the side the swap
corrects and `c` the capture rate between 0 and 1:

```text
fee = min(sessionFee + c * 100 * max(0, d), maxFee)     in pips; one tick is about 100 pips
```

Swaps that move the price away from the reference pay only the base fee. With `c` below 1
the first unit of a correcting trade is still profitable, so the pool keeps converging in
steps while LPs keep part of the gap. At the Monday open this is what turns the weekend
gap from a pure loss into shared revenue.

**Closed hours.** With no live reference, the pool is doing price discovery and LPs carry
gap risk that grows with time. The fee rises with hours since the close to price that,
wider ranges are required, and a band around the last close stops trading at prices far
from it.

**Limits.** The values of `c`, the slope and the band are parameters to tune by simulation
against recorded price paths; the build ships with starting values, not optimised ones.
The feeds reviewed publish Open, Closed and Unknown only, so the module cannot mirror an
exchange trading halt as such. The oracle-ordering problem in `HANDOFF.md` must be handled
in this module.

## Reference oracle adapters

The core reads prices through one small interface, and the hookathon build drives it with
a replayed feed. Live equity feeds exist but are not wired in, for the reasons in the
table.

```solidity
interface IReferenceOracle {
    // `reference` is a reserved word in Solidity, hence the name.
    function getReference(PoolId id) external view returns (Reference memory);
}
```

An adapter returns the price as `sqrtPriceX96` in the pool's token order, with decimals
already adjusted, so the core never handles feed formats.

| Adapter | Source | Market status | In the build |
| --- | --- | --- | --- |
| `ReplayOracle` | Prices and status posted by a relayer key, replaying a recorded week for one stock | Explicit | Yes. Used in tests and the demo, where it compresses a weekend into minutes. |
| `ChainlinkFeedOracle` | A Chainlink push price feed (`AggregatorV3`) | Inferred from staleness only | If time allows. Suits crypto pairs under `StaticPolicy`. |
| Chainlink Data Streams, [v10 schema](https://docs.chain.link/data-streams/reference/report-schema-v10) | Signed reports verified on-chain | `marketStatus`: 0 Unknown, 1 Closed, 2 Open | No. Verifier availability on the candidate testnets is unconfirmed. |
| [Pyth Core](https://docs.pyth.network/price-feeds/contract-addresses/evm) | Prices stored on-chain after a pull update | Not confirmed on-chain | No. Listed on Robinhood Chain, its testnet and Base Sepolia, but not on Unichain. |

**What was checked.** The Chainlink v10 schema carries `price` (the last traded price from
the equity market), `marketStatus`, `tokenizedPrice`, and the corporate-action fields
`currentMultiplier`, `newMultiplier` and `activationDateTime`. Its `price` does not update
at weekends, and it has no halted state. Chainlink's
[v8 page](https://docs.chain.link/data-streams/reference/report-schema-v8) recommends a
newer v11 schema for US equities, with separate pre-market, regular, post-market and
overnight statuses; that schema has not been reviewed yet.

**Consequences for the design.** `Reference.status` maps directly onto the Chainlink
status codes. Corporate actions belong in the adapter, which applies the feed's multiplier
before returning a price. A production adapter is a contained piece of work after the
hookathon and does not change the core.

## Security analysis

The design removes theft by the curator outright and bounds, but does not remove, losses
from bad placement and oracle failure. The table lists each threat with what stops it and
what remains.

| Threat | Mitigation | What remains |
| --- | --- | --- |
| Curator takes or trades depositor funds | The curator has no transfer or swap path; the only curator action is a signed set of ranges. | Implementation bugs. |
| Curator places liquidity where an accomplice can pick it off | Width and distance bounds, the reference anchor, rate limits, and the drawdown limit. | Losses up to `maxDrawdownBps` before safe mode trips. |
| Executor manipulates the pool price around a rebalance | No swap inside a rebalance; the pool tick must be within `maxSpotDeviation` of the reference. | Value at risk scales with that tolerance. |
| Pool price moved to inflate a record or a fee | Positions are marked at the reference price as if the pool sat there. | Trust in the oracle. |
| Wash trading to earn fees or a tier | The curator pays all the fees and recovers only the performance-fee share. | A tier can be bought for a basis point of the strategy, paid to depositors, and for nothing by a curator who holds every share. |
| Curator paid for a gain that is then given back | On a pool with a fee wait, the fee waits in escrow and is paid only on the level a gain has held for the whole wait; escrow for a gain given back is burned. | A pool may set no wait. With one, pay still rises with volatility: the toy model's no-skill curator keeps about two thirds of the fee at a wait of four. |
| A deposit made after a gain pays part of the fee on it | Every deposit begins with a mark that sets the fee on the gain so far aside in escrow, and the new shares are priced with the escrow in the supply. | The escrow is one pool, not an account for each holder. When a marked run-up is given back after shares joined partway up, it keeps up to a quarter of the fee on the run, and every holder pays it. |
| A holder steps out before a close and back in after it, to pay no fee | A mark sets the fee aside, and a holder who leaves after one leaves the fee behind. Anyone may `poke`. | A holder who leaves before any mark pays no fee on the gain since the last one. Nothing closes this while exit stays ungated. |
| Oracle stale, wrong or malicious | Staleness checks pause deposits, directives and checkpoints. Withdrawals never read it. The oracle is fixed per pool. | A wrong price misstates a record and misprices a first deposit. Depositors must judge the pool's oracle. |
| Share inflation by the first depositor | Locked minimum shares and an oracle-priced first mint. | None known. |
| A stranger makes the first deposit, to fix the token mix or to make the first epoch's benchmark a few units | Only the strategy's creator or curator may call `seed`, and it must be worth one whole quote token. | A creator who is not the curator can still seed a poor mix; the curator can open another strategy. |
| A strategy every holder has left reads as a total loss or a huge gain | The locked shares are worth 1,000 quote units on any quote token, so something is always left to deposit against. An epoch is scored only while the inventory it began with, scaled to the shares now at issue, is worth one whole quote token; otherwise it counts as level, and the next deposit starts the comparison again. | A strategy worth less than one quote token has no record. A quote token with fewer than 6 decimals still leaves coarse dust. |
| Rounding drift | Round up on deposit, down on withdrawal. | Dust stays in the strategy. |
| Reentrancy and callback abuse | The unlock callback accepts only the PoolManager; state-changing entry points take a transient reentrancy lock. | Tokens with transfer hooks are unsupported. |
| Code reached through the vault's fallback | It forwards only to the views contract, which the vault's constructor creates and nothing can replace. That contract has only `view` and `pure` functions; a test fails if another kind is added. | The guarantee is the compiler's rule that such functions change no state. |
| Third parties adding liquidity to the pool | `beforeAddLiquidity` reverts unless the sender is the vault. | None. |
| Replayed or stale directives | Nonce, deadline, charter hash, chain id and vault address are all signed. | A curator's leaked key can issue in-bounds directives until the curator calls `freeze`, which stops them at once. |
| The protocol's owner raising its cut | The vault holds the cut to 20% of the fee shares, and the owner's contract can touch nothing else. | The change applies at once, so a curator can lose up to a fifth of a fee they had counted on. |
| Bounty drain, including a curator executing their own directives | A charter's bounty times its rebalances per epoch may not exceed the pool's `maxBountyPerEpoch`, which the pool creator fixes. | Up to that amount per epoch, visible in the record. It is an amount, so it weighs most on a small strategy. |
| One curator narrowing ranges to take fees from others in the pool | `minWidth`, and policy rules on width. | This is competition between curators, not an attack. |

### Known limitations

- **Inventory drift.** Without swaps a strategy can end up holding mostly one token after
  a trend, and it rebalances only as traders cross its ranges.
- **In-kind exits.** Depositors receive both tokens in the strategy's current mix.
- **Oracle required.** Every pool needs a reference price, which rules out pairs with no
  feed.
- **Complexity.** Vault-held liquidity on v4 has failed before: Bunni closed after an
  $8.4M exploit in 2025. The build keeps to v4's own liquidity math, uses no custom curve,
  and is unaudited.
- **Asset-specific behaviour.** Transfer-restricted stock tokens, dividend handling and
  corporate actions differ by issuer and are not handled in the core.
- **Regulation.** A pooled, curator-managed position in tokenized securities raises fund
  and adviser questions in most jurisdictions. The design does not address them.

See `HANDOFF.md` section 5 for gaps found after this analysis was written.

## Test plan and demo scenario

Tests run in Foundry against a real v4 PoolManager deployed in the test harness, at four
levels. The demo is the scenario test, replayed with narration.

| Level | What it covers |
| --- | --- |
| Unit | Hook gating; deposit and withdrawal amounts; each directive check and its revert reason; EIP-712 digests; checkpoint arithmetic against hand-computed cases; fee-share minting; tiers; safe mode; charter timelock; migration. |
| Fuzz | A deposit then withdrawal never returns more than was paid. Other holders' share value never falls when someone deposits or withdraws. Random in-bounds directives always execute; random out-of-bounds ones always revert. |
| Invariant | Stored position liquidity equals the PoolManager's. The sum of strategies' idle balances never exceeds the vault's claims. A withdrawal never reverts for a strategy with supply, in any mode. |
| Scenario | The weekend run below, end to end, with assertions on every record. |

### Demo scenario: one weekend, two curators

1. A stock/USDC pool opens under `MarketHoursPolicy`. Two curators create strategies with
   the same charter bounds, and depositors fund both.
2. Friday session: traders swap at the session fee, and both strategies earn.
3. The reckless curator signs a directive narrower than `minWidth`. An executor submits it
   and it reverts with the reason on screen.
4. Friday close: the replay oracle flips to Closed. The fee starts rising with hours since
   close, and the careful curator's pre-signed wide-range directive executes.
5. Weekend: the pool price drifts with thin trading inside the closed band.
6. Monday open: the oracle prints a gap. The first arbitrage swap pays the
   deviation-capture fee, and LPs keep part of the gap.
7. Checkpoint: the careful strategy records `x` above 1, mints fee shares and moves up a
   tier. The reckless one records a loss.
8. A second bad epoch pushes the reckless strategy past its drawdown limit. Anyone calls
   `poke`, safe mode starts, and its directives now revert.
9. A depositor migrates from the reckless strategy to the careful one in one transaction,
   and the leaderboard shows both records.

## Build schedule and open questions

Both are kept current in [`HANDOFF.md`](HANDOFF.md), sections 2 and 6.
