# Charter

Bounded curation for Uniswap v4 liquidity.

A curator directs pooled LP capital but can neither hold nor trade it. Depositors hold
ERC-20 shares in a curator's strategy. The curator's only power is to say where the
strategy's liquidity sits, and every instruction is checked on-chain against the
strategy's charter before it runs.

Built for the Uniswap Hook Incubator, cohort 11 (Active Management and Curation).

## Status

Work in progress. What exists and is tested today:

| Piece | State |
| --- | --- |
| `CharterHook`: pool registry, vault-only liquidity, policy-driven swap fee and halts | Done |
| `CharterVault`: strategies, in-kind `seed` / `deposit` / `withdraw`, `previewDeposit`, capacity check | Done |
| No-swap rebalance primitive (remove all, re-place by budget) | Done |
| `StaticPolicy`, `ReplayOracle`, `CharterShares` | Done |
| Signed directives and charter checks (`execute`), `cancel`, the curator's `freeze` | Done |
| Per-pool limit on executor bounties | Done |
| Epoch record (`checkpoint`, `poke`), performance fee, capacity tiers, drawdown limit | Done |
| `CharterProtocolFee`: the protocol's cut of performance fees, set by an owner | Done |
| Fee wait: a pool can make a gain outlast a number of closes before its performance fee is paid | Done |
| Testnet deployment script, dry-run against Unichain Sepolia | Done; not yet deployed |
| Rest of safe mode (`applySafeLayout`, reopening) | Planned |
| Charter timelock, migration | Planned |
| `MarketHoursPolicy` | Planned |

Not audited. Do not use with real funds.

A review on 3 December found four faults. Two are fixed outright (who makes a strategy's
first deposit and how small it may be; how an emptied strategy is scored). The third was
that the performance fee, minted at the close, was charged to shares that joined after the
gain. The fee is now set aside in escrow whenever a gain is measured, and a deposit begins
with such a mark, so a later share pays nothing for an earlier gain. **A limit remains:**
the escrow is one pool, and when a measured run-up is given back after shares joined
partway up, it keeps up to a quarter of the fee on that run and every holder pays it. The
fourth, a holder stepping out before a close to pay no fee, is bounded and not closed: one
who leaves after a mark leaves the fee behind, one who leaves before any mark does not.
See [`docs/HANDOFF.md`](docs/HANDOFF.md), section 5.

## Layout

```
src/
  CharterHook.sol            v4 hook: gates liquidity to the vault, sets the swap fee
  CharterVault.sol           custody, share accounting, rebalance primitive, entry points
  CharterVaultViews.sol      the vault's views and getters, served through its fallback
  CharterProtocolFee.sol     the protocol's cut of performance fees and its owner
  CharterShares.sol          ERC-20 share token, one per strategy
  CharterSharesFactory.sol   deploys share tokens (keeps their code out of the vault)
  base/CharterVaultBase.sol  storage the vault and its views share
  base/TransientLock.sol     reentrancy guard on transient storage
  interfaces/                ICharterHook, IPoolPolicy, IReferenceOracle, IProtocolFee
  libraries/CharterTypes.sol Charter, Directive, Range, Position, Strategy, Record, Reference
  libraries/CharterMath.sol  linked library: liquidity fitting, valuation, uncollected fees
  libraries/CharterDirectives.sol  linked library: EIP-712 digest and every directive check
  libraries/CharterEpochs.sol      linked library: the epoch record, fee, tiers, drawdown
  libraries/CharterReference.sol   the one test of whether a reference price is usable
  libraries/CharterLimits.sol      limits every charter is held to
  policies/StaticPolicy.sol  fixed-fee policy
  oracles/ReplayOracle.sol   relayer-posted reference price, for tests and demos
script/
  DeployLocal.s.sol          local Anvil deployment for the test console; mines the hook address
  DeployTestnet.s.sol        deployment to a public test network, on the v4 PoolManager already there
  DemoScenario.s.sol         plays the two-curator scenario, step by step, on that deployment
  DemoTrader.sol             the scenario's market: a whole run of trades in one transaction
ui/                          test console: React, TypeScript and viem (see ui/README.md)
test/
  CharterHook.t.sol          hook gating, fee and halt behaviour
  CharterMath.t.sol          liquidity fitting next to a range edge
  CharterVault.t.sol         deposits, withdrawals, rebalance, exit guarantee, fuzz
  CharterDirectives.t.sol    signed directives: one test per refusal, cancel, freeze, fuzz
  CharterEpochs.t.sol        the epoch record against round numbers, on two pool shapes, fuzz
  CharterEvidence.t.sol      two curators end to end on real swap fees; claims with controls
  CharterFeeWait.t.sol       the fee wait: lasting gains are paid, gains given back are not
  CharterProtocolFee.t.sol   who may set the protocol's cut, and its maximum
  CharterVaultShapes.t.sol   the vault on other pool shapes: 6-decimal quote, quote as token0, price off 1
  invariant/                 handler and invariants: liquidity, claims, exit
  utils/                     fixtures (real PoolManager), mock policy, vault harness
```

## Setup

Requires [Foundry](https://book.getfoundry.sh/). Dependencies are not vendored:
`v4-periphery` is a git submodule, pinned at the commit the code was tested against
(`c6e4754`). Clone with submodules:

```sh
git clone --recurse-submodules https://github.com/tutkata/charter.git
cd charter
```

In a clone made without them, run `git submodule update --init --recursive`.

`v4-periphery` brings `v4-core` (at `59d3ecf`), `permit2`, `forge-std`, `solmate` and
OpenZeppelin as nested submodules, which is where `remappings.txt` points.

```sh
forge build
forge test
```

The build uses Solidity 0.8.26, the Cancun EVM and `via_ir`, as v4 does.

## Test console

A local page that drives every function built so far against an Anvil chain and shows what
each action changes. See [`ui/README.md`](ui/README.md).

```sh
anvil                          # terminal 1
npm --prefix ui install        # first time only
npm --prefix ui run deploy     # terminal 2
npm --prefix ui run dev        # http://localhost:5173
```

## Testnet deployment

`script/DeployTestnet.s.sol` deploys Charter against the Uniswap v4 PoolManager that is
already on a test network, and by default opens one demo pool. It knows the PoolManager on
Unichain Sepolia (chain 1301) and Sepolia, from Uniswap's v4 deployments page, and refuses
to run on a main network. Nothing has been deployed to a public network yet.

```sh
# 1. a dry run: runs every step against the live chain and sends nothing
forge script script/DeployTestnet.s.sol --rpc-url https://sepolia.unichain.org

# 2. the deployment, signed by an account in your keystore
forge script script/DeployTestnet.s.sol --rpc-url https://sepolia.unichain.org \
  --account <keystore account> --broadcast
```

The broadcast writes the addresses to `deployments/<chain id>.json`. It deploys the real
vault, not the test harness. The price feed it deploys is a `ReplayOracle`, which trusts
one relayer key completely, and the demo pool's two tokens are mocks that anyone can mint,
so this is a demo deployment and nothing more.

| Variable | Meaning | Default |
| --- | --- | --- |
| `POOL_MANAGER` | The v4 PoolManager | Known for chains 1301 and 11155111 |
| `PROTOCOL_OWNER` | Owner of the protocol's fee setting | The deployer |
| `PROTOCOL_TREASURY` | Who receives the protocol's cut | The owner |
| `PROTOCOL_CUT_BPS` | The protocol's part of each performance fee | 1000 |
| `ORACLE_RELAYER` | Who may post prices to the replay oracle | The deployer |
| `STATIC_FEE` | The static policy's swap fee, in pips | 3000 |
| `MIN_TIMELOCK` | Shortest timelock a charter may set, seconds | 3600 |
| `MIN_EPOCH_LENGTH` | Shortest epoch a charter may set, seconds | 300 |
| `DEMO_POOL` | Open a demo pool with two mock tokens | true |
| `FEE_WAIT_EPOCHS` | Closes a gain must outlast on the demo pool | 4 |
| `MAX_REFERENCE_AGE` | Seconds a reference may age on the demo pool | 3600 |

The two minimums default to demo values, so that an epoch can be closed minutes after it
starts. Contract verification on a block explorer is not set up.

### Playing the scenario

`script/DemoScenario.s.sol` plays the scenario of `test/CharterEvidence.t.sol` on what
`DeployTestnet` deployed: two strategies on the demo pool under one charter, a market that
rises 5% and falls back, a record that tells the curators apart, a freeze and an exit. A
live chain cannot be moved forward in time, so it runs in steps, each with
`--sig "<step>()"`:

```sh
forge script script/DemoScenario.s.sol --sig "open()" --rpc-url <rpc> --account <keystore account> --broadcast
```

| Step | What it does |
| --- | --- |
| `open` | Two strategies, a first deposit in each, a directive refused for a range too narrow, first ranges |
| `rise` | The market rises 5% and traders trade at the new price |
| `close` | Closes the epoch of both strategies, once it has run its length |
| `fall` | New ranges, the market falls back, a poke freezes the reckless strategy, its directive is refused |
| `close` | Closes the second epoch |
| `leave` | The reckless strategy's depositor withdraws everything while it is frozen |
| `close` | Again, once per epoch, to follow the careful strategy's record |
| `status` | Read-only: both records, and how long until the epoch can be closed |

The account that runs it must be the relayer of the deployment's oracle. It plays every
part that sends a transaction; the two curators only sign. Their keys default to values
derived from a published phrase, so anyone can sign for these two demo strategies; set
`CAREFUL_KEY` and `RECKLESS_KEY` to use your own. Epochs are as short as the vault allows:
deploy with `MIN_EPOCH_LENGTH=60` to play it in minutes. On a pool with a fee wait, the
careful curator's fee arrives only after that many closes.

It has been played in full on a local chain with one-minute epochs and a fee wait of four,
and not yet on a public network. There the careful strategy's index closed at 1.0071 and
then 1.0164, the reckless one's at 0.9791 and then 0.9474, a poke froze the reckless
strategy, its depositor withdrew 194,626.60 of 200,000, and the careful curator's fee was
paid at the fifth and sixth closes. That run was before the fee escrow of 3 December and
has not been played again: with the escrow the careful strategy's index reads net of the
fee set aside from its first close, so a little lower than those figures.

## How it fits together

- **Pools** are created through `CharterHook.createPool`, which fixes the pool's oracle,
  policy, capacity schedule and bounty limit and initializes it with the dynamic-fee flag.
  Pools initialized any other way are rejected.
- **Liquidity** can only be added by the vault (`beforeAddLiquidity`). Removal is not
  hooked, so nothing in Charter can block a withdrawal.
- **Swaps** pay the fee the pool's policy returns (`beforeSwap`), and revert if it halts.
- **Strategies** live in the vault. Positions are owned by the vault in the PoolManager
  with `salt = strategyId`, so several strategies can share a pool. Idle balances are
  ERC-6909 claims in the PoolManager.
- **Shares** are minted and redeemed in kind and pro rata. The first deposit (`seed`) is
  priced at the oracle reference; every later mint is price-free. Only the strategy's
  creator or curator makes the first deposit, and it must be worth one whole quote token.
- **Directives** are how a curator acts. The curator signs a set of ranges off-chain
  (EIP-712); anyone may submit it with `execute`, for a bounty. The vault runs it only if
  the signature, nonce, time window, rate limits, reference price, trigger band, charter
  bounds and pool policy all allow it. `cancel` voids outstanding directives, and `freeze`
  puts the strategy into safe mode at once.
- **Bounties are bounded by the pool.** The curator sets the bounty and may run their own
  directives, so a charter is accepted only if its bounty times its rebalances per epoch
  fits the pool's `maxBountyPerEpoch`.
- **Rebalancing never swaps.** It removes every position and places the same tokens into
  the new ranges; what does not fit stays idle.
- **The track record** is written by `checkpoint`, which anyone may call once a strategy's
  epoch has run its length. It compares the strategy, at the oracle reference, with simply
  holding the tokens it began the epoch with. Beating that above the high-water mark earns
  the curator a performance fee in shares, less the protocol's cut. The fee is set aside
  in escrow as soon as a gain is measured, at a deposit, a `poke` or a close, and paid at a
  close once the gain has lasted; escrow for a gain given back is burned. An epoch a basis point
  or more ahead raises the capacity tier and one as far behind lowers it. Falling further
  below the peak than the charter allows starts safe mode, which `poke` can also trigger
  between checkpoints.

- **A pool can make fees wait.** The pool creator may set a fee wait of up to eight closes. A
  gain on that pool earns its performance fee only once it has outlasted the wait, and only
  on the part that stayed. A gain given back inside the wait is never paid for.

## Design documents

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): the design specification.
- [`docs/HANDOFF.md`](docs/HANDOFF.md): current status, next steps, known gaps and open
  questions.
- [`CLAUDE.md`](CLAUDE.md): project context loaded by AI coding sessions.

The whitepaper is kept as a living document outside this repository; export it to
`docs/WHITEPAPER.md` before submission.

## Licence

MIT
