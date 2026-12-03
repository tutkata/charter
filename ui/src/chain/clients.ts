import { createPublicClient, createTestClient, createWalletClient, defineChain, http } from "viem";

export const RPC_URL = "http://127.0.0.1:8545";

export const localChain = defineChain({
  id: 31337,
  name: "Anvil",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: [RPC_URL] } },
});

// Batching folds the many reads of one snapshot into a few HTTP requests.
const transport = http(RPC_URL, { batch: true });

export const publicClient = createPublicClient({ chain: localChain, transport });

// Transactions are sent with `eth_sendTransaction`: Anvil signs for its own unlocked
// accounts, so the page holds no keys.
export const walletClient = createWalletClient({ chain: localChain, transport });

export const testClient = createTestClient({ chain: localChain, mode: "anvil", transport });

/** Roles for Anvil's first accounts, in the order `eth_accounts` returns them. */
export const ACTOR_LABELS = ["Deployer", "Alice", "Bob", "Curator", "Trader"] as const;
