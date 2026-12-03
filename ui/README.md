# Charter app and test console

Two pages over the same contracts, both talking to an Anvil chain on `127.0.0.1:8545` and
nothing else:

- **The app** (`/`): a basic version of Charter Finance, with a screen each for depositors,
  curators and traders beside a live view of the pool and the selected strategy. Every
  button sends a real transaction to the contracts on the local chain.
- **The test console** (`/console.html`): the older page, one tab per contract function.

Not for any public chain. The local deployment includes test-only contracts: mock tokens
anyone can mint, a policy anyone can change, a replay oracle and the harness vault (the
real vault plus a rebalance that needs no directive, which only the console calls). The
contracts are unaudited.

## Run it

Three terminals, from the repository root:

```sh
anvil
```

```sh
npm --prefix ui install         # first time only
npm --prefix ui run deploy      # forge script + regenerate the UI's bindings
```

```sh
npm --prefix ui run dev         # http://localhost:5173
```

Anvil keeps no state between runs. After restarting it, run `deploy` again and reload the
page.

There is no wallet. Anvil signs for its own unlocked accounts, so the page holds no keys:
the "Connected" menu switches between Deployer, Alice, Bob, Curator and Trader. The
Deployer is the oracle's relayer. The app does not run against a public test network yet;
that would need a wallet connection and the addresses `DeployTestnet` writes.

## The app

| Screen  | For        | What it does                                                                                                    |
| ------- | ---------- | --------------------------------------------------------------------------------------------------------------- |
| Deposit | Depositors | Compare strategies, `deposit` against a `previewDeposit` quote, `withdraw` against a simulated quote            |
| Curate  | Curators   | `createStrategy` under a charter, `seed`, compose and sign a directive (EIP-712), `execute`, `cancel`, `freeze` |
| Trade   | Traders    | Exact-input swaps with a quote, and one button that trades the pool to the oracle price                         |

Beside every screen:

- **Pool:** pool price, oracle reference with its status and age, swap fee, and a chart of
  liquidity by price. The selected strategy is drawn in full and the others dimmed. The
  band where the charter lets it rebalance is shaded, and the ranges being composed on the
  Curate screen are drawn as dashed outlines before anything is signed.
- **Strategy:** capacity and tier, share price, the record against holding, drawdown, the
  fee in escrow, the epoch's progress with `checkpoint` and `poke`, inventory, ranges, the
  epoch history read from `EpochClosed` events, holders and the charter's terms.
- **What just happened** and **Activity:** each transaction with who sent it, whether the
  contracts allowed it, and every figure it moved. An action is dry-run first. One that
  would revert is not sent: its decoded reason (such as `RebalanceTooSoon()` or a hook's
  `SwapHalted()`) is shown with what it means.

The bar at the bottom drives the local chain, and is the only part that is not the product:

- **Time:** jump 10 minutes, an hour, a day, or to the end of the selected strategy's epoch.
  With "Oracle keeps posting" ticked the oracle re-posts its last price after a jump, so
  the reference stays fresh. Untick it to see a stale reference: deposits and the epoch
  close stop, withdrawals do not.
- **Oracle:** move the price by a step or post an exact one, and set the market's status.
- **Policy and faucet:** change the swap fee, halt or reopen swaps, mint test tokens.

On a fresh chain the bar first offers to create the pool.

### A demo path

1. Create the pool from the bar. It is sent as the Deployer, whichever account is connected.
2. Curate: open a strategy as Alice with Curator as its curator, and make the first deposit.
3. Curate, as Curator: pick a preset, read the checks, "Sign and execute". Try a second one
   at once to see `RebalanceTooSoon()`.
4. Deposit, as Bob: deposit, and note the quote is in both tokens.
5. Trade, as Trader: swap, move the oracle, then "Trade the pool to the oracle price".
6. "To epoch end", then "Close the epoch": a line appears in the history, scored against
   holding the same tokens.
7. Curate: "Sign only", then connect as another account and execute it for the bounty.
8. Halt swaps, freeze a strategy or let the oracle go stale, and withdraw all the same.

Signed directives that have not been executed, and the activity list, live in the page
only. Reloading drops them; the chain keeps everything else.

## The test console

`/console.html` keeps a form for each function, including the harness rebalance and calls
that must revert (outside liquidity, direct pool initialization, direct share minting). It
has no forms for directives, `freeze`, `checkpoint` or `poke`: use the app for those.

## How it is built

- `script/DeployLocal.s.sol` (in the repository root) deploys everything and mines the hook
  address. It refuses to run on any chain but Anvil's.
- `scripts/sync-contracts.mjs` reads that deployment and the compiled ABIs and writes
  `src/generated/`, which is not committed. The vault serves its views from a second
  contract at its own address, so the script adds that contract's functions to the vault's
  ABI. It also exports the events of the linked `CharterEpochs` library, which are emitted
  at the vault's address.
- `src/chain` holds the viem clients, unit conversion and revert decoding; `src/state` reads
  a snapshot of the chain at one block and diffs it around each action. Both pages share
  them.
- `src/product` is the app: `screens` (one per role), `views` (pool, strategy, activity),
  `local` (the chain bar), `directive.ts` (EIP-712 signing and the charter checks shown
  before signing), `calls.ts`, `ranges.ts`, `format.ts`, `explain.ts`.
- `src/actions` and `src/views` are the console's forms and the visuals both pages use.
- Token amounts are `bigint` end to end. Floating-point numbers are used only to draw, to
  label and to turn a typed price into a tick, never to build an amount.
- The page computes each directive's EIP-712 digest itself and refuses to sign unless it
  equals the vault's `directiveDigest`.

`npm run check` runs Prettier, ESLint and the type checker. There are no UI unit tests.

Chart colours are one fixed colour per strategy id. Strategies past the eighth share a
neutral colour.
