# Handoff

Written 25 November 2026 to move this project from a planning session into a coding
session. It records what exists, what to build next, what is known to be wrong or
missing, and which decisions are still the owner's (Alex).

The design is specified in [`ARCHITECTURE.md`](ARCHITECTURE.md). Two living documents sit
outside the repository and are the human-facing versions:

- Architecture design: https://claude.ai/artifact/HBgt8CRSUQG91YfwwcgMtw
- Whitepaper: https://claude.ai/artifact/52uzwyko9W4uZsbENdQHeY

`ARCHITECTURE.md` was written from the first on 25 November. If the two disagree, ask.

## 1. Where things stand

Built and tested (279 passing tests in 18 suites: unit, fuzz and invariant):

- `CharterHook`: `createPool` (fixes oracle, policy, capacity schedule and bounty limit,
  and initializes the pool), vault-only `beforeAddLiquidity`, policy-driven fee and halt in `beforeSwap`,
  rejection of pools initialized any other way.
- `CharterVault`: `createStrategy` with charter validation (the pool's bounty limit
  included), `seed` (first deposit, priced
  at the oracle reference), `deposit` and `withdraw` (in kind, pro rata, with fees
  collected to idle first), `previewDeposit` (the exact token cost of a mint in the current
  state, uncollected fees included), the capacity check, and the internal no-swap rebalance
  (`_doRebalance`: remove all positions, pay the bounty, re-place by budget, remainder
  idle).
- Signed directives: `execute` (EIP-712, ECDSA or ERC-1271 curators, every charter check,
  the executor's bounty), `cancel`, and the curator's instant `freeze` into safe mode.
- The epoch record: `checkpoint` (closes an epoch: excess return over holding, the
  high-water-mark performance fee paid in shares, the protocol's cut, capacity tiers, the
  drawdown limit) and `poke` (the drawdown test, at any time). Both set the performance fee
  aside first; see the fee escrow, below.
- `CharterProtocolFee`: the protocol's cut of performance fees and the owner who sets it.
- Evidence on real trades (`test/CharterEvidence.t.sol`, 30 November): two curators on one
  pool through signed directives, an arbitrageur and traders, with the record paying one,
  freezing the other and letting its depositor out; that pushing the pool price cannot
  lower a record or freeze a strategy; that a wash trade costs the curator about eleven
  times what it returns; and the limit that a curator holding every share buys a tier for
  1% of the swap fees. The scenario is scripted to show each mechanism. It is not evidence
  that wide ranges beat narrow ones.
- The fee wait (30 November): a pool's `feeWaitEpochs`, 0 to 8, fixed at `createPool`. A
  gain on that pool earns its performance fee only once it has outlasted that many closes,
  and only on the part that stayed. Zero pays at the close that earns it. The rule is in
  `CharterEpochs._close`; the strategy keeps the closes in `recentCloses`. Tests are in
  `test/CharterFeeWait.t.sol`, with a pool that has no wait as the control, and one of the
  two invariant suites runs with a wait of four. Twelve deliberate breakages of the rule, run on
  private copies, each failed the tests named for it; that was the rule as first built,
  before the escrow. On 3 December twenty breakages of the escrow (the mint, the burn, each
  restatement, the close, the deposit's mark and the quote) were run the same way against
  the four test files that cover the fee, and each failed at least one test. So did the
  twelve breakages of the first-deposit and dust rules. While building the wait one fault was found
  and fixed: a fee paid after the wait lowered the index below a peak set before the fee,
  which would have read as a drawdown, so the peak is restated net of the fee as well.
- `script/DemoScenario.s.sol` (3 December) plays the evidence test's two-curator scenario on a
  `DeployTestnet` deployment, in steps: `open`, `rise`, `close`, `fall`, `close`, `leave`,
  then `close` once per epoch. One account sends everything; the curators only sign, with
  public demo keys by default. Played in full on a local chain, not yet on a public one.
  Playing it showed that once every depositor had left a strategy, a checkpoint measured
  the few units that remained, and with a 6-decimal quote token their value rounded to
  zero, so the index fell to zero for good. That is fixed in the contracts (3 December,
  below); the script still skips closing a strategy nobody is in.
- The first deposit and emptied strategies (3 December, after the review in section 5):
  only a strategy's creator or curator may make its first deposit, it must be worth one
  whole quote token, and the locked shares are worth 1,000 units of the quote token
  whatever its decimals. A strategy that holds too little to compare (`CharterLimits.
  isMeasured`) closes its epochs level, and the next deposit starts the comparison again.
  Tests are in `test/CharterFirstDeposit.t.sol`. `Strategy` gained a `creator` field, so
  the vault's ABI changed.
- The fee escrow (3 December, the owner's answer to the review's third finding): the
  performance fee is no longer minted at the close. Every mark (each `deposit`, `poke` and
  `checkpoint`) mints the fee on the gain since the last mark to the vault itself, as
  escrow; a mark that finds a gain given back burns the escrow that was for it; and a close
  pays the curator the escrow whose gain has lasted, which with a fee wait is the part up
  to the lowest close inside the wait. A share minted after a gain is priced with the
  escrow in the supply, so it pays no fee on that gain: in the test a deposit of ten times
  the strategy, made after a 10% gain, loses nothing at the close, where it would have paid
  200 of a 220 fee. `withdraw` is untouched and reads no oracle. With one mark at the close
  and none before, a pool with no wait pays the numbers it paid before. The arithmetic is
  in `CharterEpochs` (`_due`, `_accrue`, `_restate`, `_close`) and `ARCHITECTURE.md`,
  "Performance fee"; the tests are `test/CharterFeeAccrual.t.sol`. `Strategy` gained
  `accrualMark` and `feeEscrow`, `previewDeposit` now needs a usable reference, and
  `CharterEpochs.mark` takes a `Step` and emits `FeeAccrued`, so the ABI changed. What it
  does not settle is in section 5.
- `CharterVaultViews`: the vault's eleven views and nine getters, which the vault creates and
  serves at its own address through its fallback. `CharterVaultBase` declares the storage
  the two share and `CharterLimits` the limits both use.
- `CharterMath`, `CharterDirectives`, `CharterEpochs` (linked libraries) and
  `CharterReference` (inlined), `CharterShares` + `CharterSharesFactory`, `StaticPolicy`,
  `ReplayOracle`, `TransientLock`.
- The app (`ui/src/product`, 3 December, served at `/` against Anvil through
  `script/DeployLocal.s.sol`): a screen each for depositors, curators and traders beside a
  view of the pool and the selected strategy. It uses the real entry points: `seed`,
  `deposit`, `withdraw`, signed directives (`execute`, `cancel`), `freeze`, `checkpoint`,
  `poke` and swaps. Every flow was run through the page on a local chain. It has no wallet
  connection, so it does not run against a public network, and it has no unit tests.
- The local test console (`ui/`, at `/console.html`), which drives the hook and the vault's
  deposits, withdrawals and harness rebalances, and shows what each action changes. It
  does not cover `execute`, `cancel`, `freeze`, `checkpoint` or `poke`; the app does. It is
  a development tool.

Not built yet, in dependency order:

1. Safe mode (`applySafeLayout`, `proposeReopen`, `reopen`).
2. Charter timelock (`proposeCharter`, `applyCharter`, cancel).
3. Migration (`migrate`).
4. `MarketHoursPolicy`.
5. Testnet deployment and the demo. The deployment script and a scenario test exist
   (`script/DeployTestnet.s.sol`, `test/CharterEvidence.t.sol`).

Safe mode is entered by the curator's `freeze` or by the drawdown limit, and nothing
leaves it yet. `CharterVaultHarness` still runs a rebalance without a directive, for tests
and the console.

## 2. Schedule

| Date | Work | State |
| --- | --- | --- |
| 24 Nov | Design docs, scaffold, hook, vault deposits and withdrawals | Done |
| 25-26 Nov | Close test gaps (section 5), deposit preview, then directives | Test gaps and preview done 25 Nov; directives next |
| 27 Nov | Directives and charter checks finished | Done 25 Nov; per-pool bounty limit added 27 Nov |
| 28-29 Nov | Record, fees, tiers, safe mode | Record, fees and tiers done 27 Nov; safe mode next |
| 30 Nov | Migration, charter timelock | |
| 1 Dec | Market-hours policy, replay scenario | |
| 2 Dec | Testnet deploy, demo recording, README | |
| 3 Dec | Submission | |
| 11 Dec | Demo Day | |

The riskiest arithmetic (rebalance, checkpoint) comes before the stock module on purpose.
If time runs short, ship the market-hours policy with session and closed regimes only and
drop any web page in favour of a recorded walkthrough of the scenario test.

## 3. Signed directives, the epoch record and the next task

`execute(Directive calldata d, bytes calldata signature)` is callable by anyone. The
checks live in the linked library `CharterDirectives` and run in the order the architecture
lists, each with its own error. Both changes the owner confirmed on 25 November are in:
the trigger band reads the reference tick, and the curator has an instant `freeze`.

Choices made while building it, which the owner may want to revisit:

- **Rate-limit epoch.** `maxRebalancesPerEpoch` counts within an epoch, and an epoch ends
  only when `checkpoint` closes it. Time alone does not reset the count.
- **Range distance.** A range that holds the reference tick is at distance zero; any other
  is measured to its nearer edge. The architecture's wording ("nearest edge within
  `maxDistance`") could also be read to reject a range that holds the reference when both
  its edges are far, which only differs when `maxWidth` is more than twice `maxDistance`.
- **Trigger band** edges are inside the band.
- **No ranges** is a valid directive: it pulls the strategy back to idle.
- **The same range twice** in one directive is allowed. The vault stores two positions for
  what the PoolManager holds as one, and the accounting and `previewDeposit` handle it.
- **Bounty.** Paid in the quote token after the positions are removed, capped at what the
  strategy then holds.
- **Bounty limit (the owner chose a per-pool cap on 27 November).** Each pool fixes
  `maxBountyPerEpoch` at `createPool`. `_validateCharter` refuses a charter whose
  `executorBounty * maxRebalancesPerEpoch` exceeds it, with `BountyAboveLimit`. The
  product is capped, not the bounty alone, because the rebalance count is the curator's
  to set too and goes up to 65,535. A zero-length epoch is refused as well, since it
  would restart the count on every call. A limit of zero is allowed and means no
  bounty. The hook does not bound the limit itself: like the oracle and the policy it
  is the pool creator's choice, public and permanent.
- **Freeze** is one-way until `proposeReopen` and `reopen` exist.
- **Errors.** The directive errors are declared in `CharterDirectives`, not in the vault,
  so they are missing from the vault's ABI. A client needs the library's ABI to decode them.

### The epoch record (built 27 November)

`checkpoint(id)` and `poke(id)` are callable by anyone. The arithmetic is in the linked
library `CharterEpochs` and follows `ARCHITECTURE.md`, "Track record". The owner made two
decisions on 27 November: the protocol's cut is settable by an owner, and capacity tiers
move only outside a fixed band of one basis point.

Choices made while building it, which the owner may want to revisit:

- **Where the owner role lives.** In `CharterProtocolFee`, a 0.7 KB contract outside the
  vault, which the vault holds as an immutable. Inside the vault the role cost about
  570 bytes. The owner can set the cut (at most 20%) and the treasury, and hand the role
  on; the vault's library holds the cut to 20% whatever that contract reports. A change
  applies from the next checkpoint with no notice, and the role passes in one step.
- **Epochs end at a checkpoint, not on a clock.** The first epoch starts at `seed`. An
  epoch can be closed once `epochLength` has passed, and the next starts at that moment,
  so a late checkpoint makes a long epoch and never a burst of short ones. While the
  reference is unusable or the policy forbids a mark (a closed market under
  `MarketHoursPolicy`), the epoch stays open and the rebalance count is not reset.
- **Fees are counted, not collected.** The mark adds the fees the positions have earned,
  computed as `previewDeposit` computes them, and moves no tokens. Collecting them needs a
  PoolManager unlock, which cost the vault about 450 bytes more. `navOf` still leaves
  uncollected fees out, so it can read lower than the nav a record was struck at.
- **Totals, not per-share amounts.** The start-of-epoch inventory is stored as two amounts
  and the supply they belonged to. Per-share amounts of a 6-decimal token would carry about
  six digits.
- **Rounding** goes against the curator at every step: the excess return, the fee and the
  fee shares all round down.
- **The record is an event.** `EpochClosed` carries the `Record`; the vault stores only the
  running index, high-water mark, peak, tier and epoch number.
- **Safe mode does not stop the record.** A frozen strategy's epochs still close, and a fee
  is still due if its index passes the mark.
- **A strategy with nothing left** (drained by bounties) closes its epochs at a level
  score, and an index that would not fit 128 bits stops at the ceiling. Neither reverts.
- **`checkpoint` and `poke` share one call into the library**, and `msg.sig` tells them
  apart. Written as two calls they compiled to two copies, 260 bytes more.

**Next task: safe mode.** `applySafeLayout`, `proposeReopen` and `reopen`, as specified in
`ARCHITECTURE.md` under "Safe mode". `peakIndex` is stored apart from `highWaterMark` for
this: a reopening should measure the drawdown afresh and keep the mark. The vault has
about 7.2 KB of code size left. The logic still belongs in a linked library, and any new
view in `CharterVaultViews`.

## 4. Decisions already made

Details and rejected alternatives are in `ARCHITECTURE.md`, "Key design decisions".

1. Curators place liquidity and never swap.
2. Custody in a vault; the hook only gates liquidity and prices swaps.
3. Many strategies share one pool; positions are separated by salt.
4. The swap fee is a pool-level policy, not a curator lever.
5. Shares are plain ERC-20, in kind and pro rata (not ERC-4626).
6. Performance is marked at the oracle reference price, as-if composition.
7. The benchmark is HODL of the strategy's own start-of-epoch inventory.
8. No vote to fire a curator; exit, migration and safe mode instead.
9. The capacity schedule belongs to the pool, not the charter.
10. The limit on executor bounties belongs to the pool, not the charter.
11. The protocol's cut of performance fees is set by an owner, outside the vault, and the
    vault holds it to 20%.

12. A pool can make a gain outlast up to eight closes before its performance fee is paid.
    The pool creator sets the wait; the owner chose this over escrowed fee shares and over
    a wait set by the curator or fixed for every strategy (30 November).
13. The performance fee is set aside in escrow at every deposit, `poke` and close, and paid
    at a close (3 December). The owner chose this over paying the fee at each deposit and
    `poke`, and over recording the late-deposit fault as a known limit. Decision 12 stands:
    the wait now decides when the escrow is paid.

Decisions 4, 5 and 8 differ from the description submitted at registration, which said
curators set the fee within a band and described ERC-4626 shares.

Scope for the hookathon: the trust layer above plus a market-hours policy demonstrated on
one stock/USDC pool with a replayed price feed. Multi-stock baskets and overnight/session
tokens ("Isolated Exposure Tokens", a third-party concept) are deliberately out of scope.
An independent review of the wider idea scored the trust layer as the novel, buildable
part and advised cutting the rest.

## 5. Known gaps

### Design gaps not yet written into the architecture

| Gap | Why it matters | Suggested handling |
| --- | --- | --- |
| Pool squatting | A v4 pool is unique per pair, fee flag, tick spacing and hook. Creation is permissionless and config is permanent, so the first creator fixes the oracle, policy, capacity schedule and bounty limit. | **Owner decision.** Either restrict `createPool` to an owner for the hookathon and say so, or keep it permissionless and document it. |
| Oracle update ordering | With a pull oracle a trader chooses when the update lands: trade against the stale reference at the base fee, then post the update, avoiding the gap surcharge. | Design it into `MarketHoursPolicy`: require a reference fresh to the block (or a tight age) in the session regime. Metric documents the same problem under "Freshness and ordering". |
| Compromised curator key | Rotating the curator is timelocked, so a stolen key can issue in-bounds directives for days. | Built: the curator's instant `freeze`. A thief holding the key cannot be stopped from freezing either, which is harmless. |
| Triggers and timing | Any executor picks the moment within the validity window. | The trigger now reads the reference tick, which a trader cannot nudge. Executor timing is still to be documented. |
| Curator incentives | No stake; a curator can run several strategies and promote the lucky one. On a pool with no fee wait the fee pays for good epochs and bad ones cost the curator nothing. A fee wait narrows that and does not close it: in the toy model a no-skill curator still keeps about two thirds of the fee at a wait of four. | Document as a limitation. A curator bond is a later extension. |
| Upkeep | `checkpoint`, `poke` and `applySafeLayout` rely on someone calling them, and nothing pays the caller. A curator has a reason to checkpoint a good epoch and none to checkpoint a bad one, which then simply runs on. | Document. Consider a small bounty later. |
| Tiers are cheap to buy | A tier needs an epoch one basis point ahead of holding. A curator can pay that in fees to their own depositors, and pays nothing if they hold every share. | Document: a tier is one doubling per epoch at most, not proof of skill. A higher or per-pool band is a later option. |
| The protocol owner acts without notice | A change to the cut applies at the next checkpoint. It can take up to a fifth of a fee a curator had counted on. | Document. A timelock on the fee contract is a later option, and it would not touch the vault. |

### Review findings (3 December)

The contracts were read by twelve review agents following a public Solidity audit method
(one pass, no compile step, `DeployTestnet.s.sol` not in scope). It is not an audit. Four
findings passed the method's threshold and each was reproduced by a test on a private
copy. Three are fixed, the third with a limit of its own, and the fourth is bounded and
cannot be closed.

| Finding | State |
| --- | --- |
| Anyone could make a strategy's first deposit, with one unit. It froze a new strategy for a few billionths of a token, and a small bounty then read as a total loss. | Fixed: creator or curator only, one whole quote token at least. |
| The locked shares were worth a billionth of a quote unit on a 6-decimal quote, so an emptied strategy read as a total loss or a gain of a billion times. | Fixed: locked shares scale with the quote token's decimals, and dust is not scored. |
| **The performance fee is charged to shares minted after the gain.** The fee is minted at the close by diluting every share alike, so a depositor who joins after a gain and before the close pays a share of a fee on a gain they never had. A curator can make the gain themselves (a donation to their own strategy, which they get back as a holder). Measured at a 10% fee: a late depositor lost 1,800 of 20,000 where the fair fee was 1.8. | Fixed for the late depositor: the fee is set aside in escrow at every mark, and a deposit begins with one. In `test_deposit_afterAGain_paysNoFeeOnIt` a deposit of ten times the strategy, made after a 10% gain, pays nothing where it would have paid 200. **A limit remains** (below, and question 8). |
| **The fee can be stepped around.** A holder who withdraws before a close and deposits after it pays no fee on the epoch's gain, and the fee shares minted are smaller by their part. | **Bounded, not closed.** A holder who leaves after a mark leaves the fee behind in escrow and the curator is still paid (`test_withdraw_afterAMark_leavesTheFeeBehind`). One who leaves before any mark pays no fee on the gain since the last one (`test_limit_withdrawBeforeAnyMark_paysNoFee`). Anyone may `poke`; nothing closes it while exit stays ungated. |

What the escrow does not settle. It is one pool for every share, not an account for each
holder. When a marked gain is given back, the escrow kept is in proportion to how far the
index still stands above the high-water mark, whoever the gain belonged to. If shares
joined partway up a run that then falls back, it keeps too much, and every holder pays for
it. `test_limit_runUpGivenBack_isPartlyPaidForByEveryHolder` measures it: 3.01 is paid
where 2 was due, and the late depositor and the first holder each pay 0.51 too much. Under
the old rule that fee was 4, 2 from each, so the late depositor is better off and **the
first holder is worse off by the 0.51**. The most it can be is a quarter of the fee on the
whole run above the mark, and a curator with capital of their own could arrange it by
depositing partway up. Two smaller effects: what a burn gives back goes to every share,
later ones included; and escrow shares gain and lose with the strategy, so a fee set aside
in two marks is a little larger than in one (0.2% of the fee in the fee-wait test of a
gain lost and regained). `ARCHITECTURE.md`, "What the escrow does not settle", has each.

Below the threshold and not reproduced, each worth a look before real funds: the drawdown
limit is not checked inside `execute`, only at `checkpoint` and `poke`; `StaticPolicy`
allows a mark while a market is closed; the bounty is paid between removing and placing,
at the pre-rebalance holdings; the bounty limit is per epoch while the curator sets the
epoch's length; an empty pool's price moves for free, which matters to `previewDeposit`
and not to the mark; `maxDrawdownBps` of 10,000 is accepted and can never trip; `cancel`
activates the next nonce; a fee is still set aside and paid in safe mode. The scenario script's
default curator keys are public test keys: set `CAREFUL_KEY` and `RECKLESS_KEY` before a
public broadcast.

### Unverified assumptions

- How each issuer's stock token handles dividends, pausing and blacklists. A rebasing
  token would break v4's accounting.
- Whether Uniswap's router and aggregators send flow to a hooked, dynamic-fee pool.
- Compatibility with the PoolManager actually deployed on the target testnet. The tests use
  a locally deployed one. The deployment script's dry run initialized a pool on Unichain
  Sepolia's PoolManager, which is the only check so far; no fork test is in the suite.

### Implementation gaps

- Pool shapes are covered by `test/CharterVaultShapes.t.sol` (a 6-decimal quote on either
  side, the `quoteIsToken0` path, prices away from 1). The invariants in `test/invariant/`
  are: stored liquidity equals the PoolManager's; claims cover idle; every holder can exit;
  a deposit takes exactly its `previewDeposit` quote; a rebalance into valid ranges never
  reverts. The last one found, on 25 November, that `CharterMath.fitLiquidity` overflowed
  with the pool price just inside a range edge. That is fixed, with regression tests. The
  handler freezes strategies into safe mode, so the exit invariant covers it. It rebalances
  through the harness and does not sign directives; `execute` is covered by its own unit
  and fuzz tests in `test/CharterDirectives.t.sol`.
- A fast way to iterate on one test file after a source change:
  `FOUNDRY_SPARSE_MODE=true forge test --match-path <file>` compiled in under a minute here,
  against about four minutes for everything.
- Rebuilds are slow: after a change to the vault, a full rebuild took between 231 s and 457 s
  on a 10-core machine, with eight test contracts compiled under `via_ir`. How much of that the
  five test contracts added on 25 November account for was not measured.
- The vault is 17,335 bytes of the 24,576 limit, so the remaining features (safe mode,
  timelock, migration) have 7,241 bytes between them. `CharterEpochs` grew to 7,891 bytes
  with the fee escrow; it is a linked library and has room. Keep their logic in linked libraries
  all the same. On 27 November the ten views and nine getters moved to `CharterVaultViews`
  (6,298 bytes now, with `lockedShares` added and `previewDeposit` counting the deposit's mark), which took 3,678 bytes off the vault. Compiler settings are not worth
  touching: one optimizer run saved 87 bytes and dropping the metadata 12. If space runs
  out again, `createStrategy`, `cancel`, `freeze`, `checkpoint` and `poke` behind the same
  fallback measured at a further 3,531 bytes on a stripped copy. That would put code that
  changes state there, which the views contract's read-only guarantee does not cover, so
  it is the owner's decision.
- Tests read the vault through `views`, the fixture's name for the vault's address typed
  as `CharterVaultViews`. A test that replaces `vault` must point `views` at the new one.
- `CharterEpochs` calls `CharterMath`, so the vault's libraries are linked in two levels.
  Forge handles that in tests and in `DeployLocal`; a testnet script must deploy
  `CharterMath` before `CharterEpochs`.
- `script/DeployTestnet.s.sol` (30 November) deploys the real vault against the PoolManager
  already on a test network and opens a demo pool; the README lists its settings. It has
  not been broadcast to a public network. What was checked: a broadcast to the local
  chain, followed by a strategy, a first deposit, a signed directive, a checkpoint and a
  withdrawal on what it deployed; and a dry run against Unichain Sepolia's live state, in
  which the demo pool initialized on the real PoolManager through our hook. Forge deploys
  the three libraries itself, through the CREATE2 deployer, in dependency order. The vault's
  address is predicted from the deployer's nonce, so the deploying account must send
  nothing else between the dry run and the broadcast. Explorer verification is not set up.
- **Bounty limit: what it does not cover.** The unbounded bounty is closed (section 3).
  What remains: the limit is an amount, not a share, so on a strategy holding little more
  than the limit bounties can still take most of its quote tokens. Epochs are fixed
  at least `epochLength` long and end at a checkpoint, so two epochs' worth can be spent
  back to back across one. The invariant handler rebalances through the harness and pays
  no bounty, so the limit is covered by unit and fuzz tests only.
- `_validateCharter` does not yet bound `maxDistance` or `maxWidth`.

## 6. Open questions for the owner

1. **Pool creation:** owner-gated for the hookathon, or permissionless and documented?
2. ~~Confirm the two recommended changes.~~ Confirmed on 25 November and built: the
   trigger reads the reference tick, and the curator has an instant `freeze`.
3. **Registered description:** can it be edited, or should the slides explain decisions
   4, 5 and 8?
4. **Submission requirements** from the organizers' submission workshop: video length,
   slides, deployed addresses, hosted demo? Any partner prizes this cohort?
5. **Testnet:** Unichain Sepolia with the replay oracle is the assumption. Pyth Core is
   listed on Robinhood Chain testnet and Base Sepolia but not on Unichain. Uniswap v4
   addresses on each are not yet confirmed.
   Update, 30 November: Uniswap's v4 deployments page lists the PoolManager on Unichain
   Sepolia (chain 1301) at `0x00B036B58a818B1BC34d502D3fE730Db729e62AC`, and the script's
   dry run against that chain passes.
6. **Interface:** recorded walkthrough of the scripted scenario, or a small leaderboard page?
7. **Defaults:** 10% performance fee, 10% protocol cut of it, 20% drawdown limit, 2-day
   timelock, 7-day epochs (minutes in the demo)? The tests and the local deployment use
   these, with one-day epochs. The protocol's cut is the owner's to set after deployment.
   Also the fee wait a demo pool should set: the console and the tests' fixture pool use
   none, so that a fee shows at the first checkpoint. Four closes is the modelled value.
8. **The escrow's remaining limit** (section 5, review findings). The escrow is built
   (decision 13). When a marked run-up is given back after shares joined partway up, it
   keeps up to a quarter of the fee on the run, and a first holder can pay more than under
   the old rule. Settling it means keeping the escrow in layers by the level each was set
   aside at, burned from the top down: more storage, more gas at every mark, and a bounded
   stack that must merge layers when full. Build that, or keep the limit as recorded?

## 7. Context a new session will not otherwise have

- **Hookathon guidance.** The organizers warned against generic auto-rebalancers (56 prior
  submissions) and named four ideas with no prior submissions among 759: signed-intent
  rebalancing, bounded curator permissions, an on-chain curator track record, and strategy
  version migration. Their stated win condition is automation paired with verifiable
  curator performance and real exit rights. Charter is built around exactly those.
- **Closest live comparison: Metric**, an oracle-priced DEX with permissionless curators.
  Its curators configure pricing and can change their fee share with no timelock; pools
  are graded by configuration and KYB, not results. Metric removes most arbitrage loss by
  construction, which Charter does not; Charter's claim is tighter limits, notice and
  performance accountability, on Uniswap.
- **Oracle facts checked on 24 November.** Chainlink Data Streams schema v10 carries
  `price`, `marketStatus` (0 Unknown, 1 Closed, 2 Open), `tokenizedPrice` and
  corporate-action multipliers; `price` does not update at weekends and there is no
  halted state. Chainlink recommends a newer v11 schema for US equities, not yet reviewed.
  Data Streams verifier availability per testnet is unconfirmed.
- **Honesty constraints.** No LP-return claims: no long-run data exists for stock-token
  pools, and the market-hours fee parameters are untested starting values. Descriptions of
  auction-managed AMMs and Charm's Alpha Vaults in the whitepaper are from general
  knowledge and were not re-checked.
- **Regulatory note.** A pooled, curator-managed position in tokenized securities raises
  fund and adviser questions in most jurisdictions. The widely held stock tokens are also
  outside the SEC's September 2026 exemption for on-chain trading of tokenized listed
  stocks. Nothing here is legal advice, and nothing should reach mainnet with outside
  capital without it.
