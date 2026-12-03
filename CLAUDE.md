# Charter

Uniswap v4 hook system for curator-managed liquidity, built for the Uniswap Hook
Incubator hookathon (cohort 11, theme "Active Management and Curation").
**Submission deadline: 3 December 2026. Demo Day: 11 December 2026.**

A curator directs pooled LP capital but can neither hold nor trade it. Depositors hold
ERC-20 shares in a curator's strategy. The curator signs rebalance instructions
(directives) off-chain; the vault executes one only if it fits the strategy's on-chain
rulebook (its charter). Each epoch the vault scores the strategy against holding the
same tokens, and that record sets the curator's fee and deposit capacity.

Read these before changing anything substantial:

- `docs/HANDOFF.md` — where the work stands, what to build next, known gaps, decisions
  that are still the owner's to make.
- `docs/ARCHITECTURE.md` — the design specification.

## Commands

```sh
forge build
forge test                       # full suite, runs against a real v4 PoolManager
forge test --match-test <name> -vvv
forge build --sizes              # watch CharterVault against the 24 KB limit
forge fmt
```

Dependencies are git submodules, not vendored:
`forge install Uniswap/v4-periphery@c6e4754dab11bd38c6f08ac51c3c868569e93d64`
(brings v4-core `59d3ecf`, forge-std, solmate, OpenZeppelin 5.0.2 as nested submodules;
`remappings.txt` points into them).

## Layout

- `src/CharterHook.sol` — hook: creates pools (fixing oracle, policy, capacity schedule
  and bounty limit), admits liquidity only from the vault, takes the swap fee (or a halt)
  from the pool's policy. Complete.
- `src/CharterVault.sol` — custody and share accounting. Has strategies, `seed`,
  `deposit`, `withdraw`, signed directives (`execute`, `cancel`), the curator's `freeze`,
  the epoch record's entry points (`checkpoint`, `poke`) and the internal no-swap
  rebalance. The rest of safe mode, the timelock and migration are to come.
- `src/CharterVaultViews.sol` — every view and getter of the vault (`strategy`, `navOf`,
  `previewDeposit`, `hook` and the rest). The vault creates it in its constructor and its
  fallback forwards to it by `delegatecall`, so they are called on the vault's address.
- `src/base/CharterVaultBase.sol` — the storage, strategy lookup and errors the vault and
  its views share.
- `src/CharterProtocolFee.sol` — the protocol's cut of performance fees and the owner who
  sets it. Outside the vault on purpose: the role costs the vault no code.
- `src/libraries/CharterMath.sol` — linked library (external functions) for liquidity
  fitting, valuation, uncollected fees and the cost of a deposit.
- `src/libraries/CharterEpochs.sol` — linked library for the epoch record: the mark against
  holding, the performance fee and its escrow, capacity tiers and the drawdown limit. It
  calls `CharterMath`, so the two are linked in order. The views contract links it too, for
  `previewDeposit`.
- `src/libraries/CharterReference.sol` — whether a reference price is usable. Internal, so
  it is compiled into the vault and into `CharterEpochs` from one source.
- `src/libraries/CharterDirectives.sol` — linked library holding the EIP-712 digest and
  every check a directive must pass. Its errors are declared there, not in the vault.
- `src/libraries/CharterLimits.sol` — `MAX_RANGES`, `MAX_PERFORMANCE_FEE_BPS`,
  `MINIMUM_SHARES` and the first deposit's floor: enforced by the vault, reported by its
  views. Also `lockedShares` (the locked shares for a quote token's decimals) and
  `isMeasured` (whether a strategy holds enough to be scored).
- `src/libraries/CharterTypes.sol` — `Charter`, `Directive`, `Range`, `Position`,
  `Strategy`, `Record`, `Reference`. `Strategy` is the vault's per-strategy storage; it
  lives here so that libraries can take it.
- `src/policies/`, `src/oracles/` — `StaticPolicy`, `ReplayOracle` (test/demo only).
- `test/utils/CharterFixture.sol` — fixture and `CharterVaultHarness`, which runs a
  rebalance without a directive, for tests that need a layout directly.
- `test/CharterEvidence.t.sol` — the claims on fees earned from real trades: a two-curator
  scenario, `test_claim_` tests that each carry a control, and `test_limit_` tests for what
  Charter does not prevent. Run it with `-vv` to see the figures it measures.
- `test/CharterFirstDeposit.t.sol` — who makes the first deposit and how small it may be,
  and what a strategy does once every holder has left, on a pool quoted in a 6-decimal
  token, where both went wrong before 3 December.
- `test/CharterFeeWait.t.sol` — the fee wait, against round numbers, on a pool that waits
  four closes, with a pool that has no wait as the control.
- `test/CharterFeeAccrual.t.sol` — the fee escrow: a deposit after a gain pays no fee on
  it, a gain given back burns its escrow, a holder who leaves after a mark leaves the fee
  behind, and `test_limit_` tests for what the escrow does not settle.
- `test/utils/EpochFixture.sol` — exact gains (donations the strategy earns as fees) and
  exact costs (bounties), so that the epoch arithmetic is tested against round numbers.
- `script/DeployLocal.s.sol` — deploys the harness vault, mock tokens and policies to a
  local Anvil chain and mines the hook address. Local only.
- `script/DeployTestnet.s.sol` — deploys the real vault to a public test network, against
  the v4 PoolManager already there, with a replay oracle, the static policy and a demo pool
  of two mock tokens. Settings come from the environment; the README lists them. It
  refuses main networks and writes `deployments/<chain id>.json` when broadcast.
- `script/DemoScenario.s.sol`, `script/DemoTrader.sol` — the evidence test's scenario as
  steps to run against a `DeployTestnet` deployment (`open`, `rise`, `close`, `fall`,
  `close`, `leave`, `close`...). The README has the commands.
- `ui/` — the app and the test console (React, TypeScript, viem), both for a local Anvil
  chain only. The app (`ui/src/product`, served at `/`) has a screen each for depositors,
  curators and traders and uses the real entry points, signed directives included; the
  console (`/console.html`) has a form per function and is the only caller of the harness
  rebalance. `npm --prefix ui run deploy` deploys and regenerates `ui/src/generated`;
  `npm --prefix ui run check` formats, lints and type-checks. When a contract's ABI
  changes, run `deploy` again.

## Rules that must hold

These are the product. Do not weaken them without the owner's say-so.

1. **Curators never swap.** A rebalance removes positions and re-places the same tokens.
   No code path lets a curator move, withdraw or trade depositor funds.
2. **Exit is never gated.** `withdraw` reads no oracle, has no pause, and the hook has no
   remove-liquidity callback. Safe mode, a stale oracle, a closed market or a pending
   charter change must never block it.
3. **Deposits and withdrawals are in kind and pro rata.** Round against the actor: up on
   deposit, down on withdrawal. Fees are collected into idle before any share math.
4. **Performance is marked at the oracle reference price**, with positions valued as if
   the pool sat at that price. Never mark from the pool's own spot price.
5. **The swap fee is a pool-level policy**, not a curator lever. Several strategies share
   one pool; positions are told apart by `salt = bytes32(strategyId)`.
6. **Rule changes are timelocked.** Tightening actions may be instant; loosening may not.

## Conventions and gotchas

- Solidity 0.8.26, Cancun, `via_ir = true`. Custom errors, no revert strings. NatSpec on
  externals. Run `forge fmt` before committing.
- `reference` is a reserved word in Solidity; the oracle getter is `getReference`.
- Any inline assembly must be `assembly ("memory-safe")`. One unsafe block disables the
  compiler's stack-to-memory mover for the whole contract and produces stack-too-deep
  errors elsewhere. This is why the vault uses `src/base/TransientLock.sol` and not
  v4-periphery's `ReentrancyLock`.
- **Views are not in the vault.** Add a view or getter to `CharterVaultViews`, never to the
  vault, and keep every function there `view` or `pure`: that is what makes the vault's
  fallback safe, and `test/CharterVaultViews.t.sol` fails otherwise. Storage a view reads
  goes in `CharterVaultBase`. An immutable a view needs must be passed to the views
  contract's constructor too, because a contract's immutables are in its own code. Tests
  read through the fixture's `views`, and the shared errors are `CharterVaultBase.X`. The
  console's `sync-contracts.mjs` adds the views' functions to the vault's ABI.
- **Contract size.** `CharterVault` is 17.3 KB of 24 KB with directives and the epoch record
  in, so about 7.2 KB is left for safe mode, the timelock and migration. Their logic must
  go into linked libraries with `external` functions taking storage pointers or whole
  mappings, like `CharterEpochs`; the vault keeps entry points only. Measure before
  settling on a shape: `forge build --skip "test/**" --skip "script/**" --sizes` takes
  seconds. What cost most here was a PoolManager unlock (about 800 bytes with its callback
  branch), two entry points each inlining the same library call (`checkpoint` and `poke`
  now share one, told apart by `msg.sig`), and the views, which were 3.7 KB before they
  moved out.
- **The fee escrow.** The performance fee is not minted at the close. Every mark (the one
  each `deposit` starts with, `poke`, `checkpoint`) mints the fee on the gain since the
  last mark to the vault itself (`Strategy.feeEscrow`, up to the index `accrualMark`), and
  burns escrow for a gain given back. A close pays the curator out of it by transfer. Every
  stored index (`excessIndex`, `highWaterMark`, `peakIndex`, `recentCloses`) is per share
  with the escrow in the supply, so `CharterEpochs._restate` rescales them all, and
  `startSupply`, whenever escrow is minted or burned: the high-water mark is not monotone
  and can read below 1e18. With one mark at the close and none before, the numbers are the
  old rule's. `vault.poke(id)` before reading the supply if a test wants the supply a
  deposit will be priced against. The escrow is one pool, not per holder: read
  `ARCHITECTURE.md`, "What the escrow does not settle", before changing it.
- **The fee wait.** A pool's `feeWaitEpochs` (0 to 8) makes a gain outlast that many closes
  before its performance fee is paid. `CharterEpochs._close` pays the escrow only up to the
  lowest of this close and the closes kept in `Strategy.recentCloses`; the rest waits. The
  fixture pool uses zero, so most tests see a fee at the first checkpoint. Override
  `_feeWaitEpochs()` in a test contract to get a pool that waits.
- **The first deposit.** Only the strategy's creator or its curator may call `seed`, and it
  must be worth one whole quote token. The locked shares are worth 1,000 units of the quote
  token, so their count depends on its decimals: read `views.lockedShares(id)`, never
  `MINIMUM_SHARES`, when a test or script needs the count.
- **Dust is not scored.** Once every holder has left, the locked shares keep about 1,000
  units. `CharterLimits.isMeasured` decides whether there is enough to compare: when there
  is not, the mark counts the epoch as level, and `deposit` restarts the epoch's starting
  inventory from what the strategy then holds. A real loss is still measured, because it
  leaves the shares at issue. `test/CharterFirstDeposit.t.sol` has each path.
- **The mark counts fees and does not collect them.** `CharterEpochs` adds
  `CharterMath.uncollectedFees` to what a strategy holds. `navOf` does not, so the two
  can differ.
- **An epoch ends only at `checkpoint`.** Nothing else resets `rebalancesThisEpoch` or
  moves `epochStart`, and a strategy's first epoch starts at `seed`. A `deposit` and a
  `poke` do write the record all the same, when they mint or burn fee escrow.
- **`checkpoint`, `poke` and `deposit` share one library call**, `_mark`, told apart by
  `msg.sig`. A deposit's mark does not ask the pool's policy (`canCheckpoint`), so deposits
  pause only when the reference is unusable.
- v4-periphery at this commit has no `BaseHook`; the hook implements `IHooks` directly.
- Hook errors reach tests wrapped by the PoolManager, so use a bare `vm.expectRevert()`
  for reverts raised inside hook callbacks.
- In tests the hook is placed at a flag-encoded address with `deployCodeTo`; the vault is
  deployed first with that address. A real deployment must mine the hook address with
  CREATE2 and predict the vault address, because each needs the other's. Both deployment
  scripts do this.
- **Bounty limit.** The bounty is the only payment a rebalance makes, and the curator may
  collect it by executing their own directives. Each pool fixes `maxBountyPerEpoch`;
  `_validateCharter` refuses a charter whose `executorBounty * maxRebalancesPerEpoch`
  exceeds it. Every path that sets a charter, including the timelocked change to come,
  must go through `_validateCharter`.
- Idle balances are ERC-6909 claims in the PoolManager. Every unlock must net to zero:
  when you change `idle0`/`idle1`, mint or burn the matching claims.
- Only ERC-20/ERC-20 pools. No native ETH, no fee-on-transfer or rebasing tokens.

## Working agreement

- The owner commits and pushes. The hookathon requires commits inside its window
  (16 November to 3 December), so keep work in small, test-passing commits.
- Do not claim returns or security properties the tests do not show. The code is
  unaudited; say so wherever it matters.
- When a design question is the owner's to decide (see `docs/HANDOFF.md`), ask.
