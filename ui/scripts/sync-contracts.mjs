// Reads the latest local deployment and the compiled ABIs, and writes the typed modules the
// UI imports from src/generated. Run it after every `forge script script/DeployLocal.s.sol`.
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const uiRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repoRoot = path.resolve(uiRoot, "..");
const runFile = path.join(repoRoot, "broadcast/DeployLocal.s.sol/31337/run-latest.json");
const generatedDir = path.join(uiRoot, "src/generated");

// Export name in abis.ts -> artifact under out/.
const ABI_ARTIFACTS = {
  vaultAbi: "CharterFixture.sol/CharterVaultHarness.json",
  hookAbi: "CharterHook.sol/CharterHook.json",
  oracleAbi: "ReplayOracle.sol/ReplayOracle.json",
  adjustablePolicyAbi: "MockPolicy.sol/MockPolicy.json",
  staticPolicyAbi: "StaticPolicy.sol/StaticPolicy.json",
  sharesAbi: "CharterShares.sol/CharterShares.json",
  poolManagerAbi: "PoolManager.sol/PoolManager.json",
  stateViewAbi: "StateView.sol/StateView.json",
  swapRouterAbi: "PoolSwapTest.sol/PoolSwapTest.json",
  liquidityRouterAbi: "PoolModifyLiquidityTest.sol/PoolModifyLiquidityTest.json",
};

// The vault serves its views and getters from a second contract, through its fallback. They are
// called on the vault's address, so their functions are added to the vault's ABI here.
// Export name in abis.ts -> artifacts whose functions that export also answers.
const FORWARDED_FUNCTION_ARTIFACTS = {
  vaultAbi: ["CharterVaultViews.sol/CharterVaultViews.json"],
};

// Linked and v4 libraries raise errors that are missing from the ABI of the contracts that use them.
// Their own artifacts declare them, so those are gathered into one ABI for decoding reverts.
const LIBRARY_ERROR_ARTIFACTS = [
  "CharterDirectives.sol/CharterDirectives.json",
  "CharterEpochs.sol/CharterEpochs.json",
  "Pool.sol/Pool.json",
  "TickBitmap.sol/TickBitmap.json",
  "Position.sol/Position.json",
  "SafeCast.sol/SafeCast.json",
  "TickMath.sol/TickMath.json",
  "SqrtPriceMath.sol/SqrtPriceMath.json",
  "Hooks.sol/Hooks.json",
  "LPFeeLibrary.sol/LPFeeLibrary.json",
  "CustomRevert.sol/CustomRevert.json",
  "Currency.sol/CurrencyLibrary.json",
];

// The vault emits some events from inside a linked library. They are logged at the vault's
// address and are missing from its ABI, so the library's own declarations are gathered here.
const LIBRARY_EVENT_ARTIFACTS = ["CharterEpochs.sol/CharterEpochs.json"];

// Key in deployment.ts -> contract name in the broadcast file. Each is deployed exactly once.
const SINGLE_CONTRACTS = {
  poolManager: "PoolManager",
  stateView: "StateView",
  swapRouter: "PoolSwapTest",
  liquidityRouter: "PoolModifyLiquidityTest",
  sharesFactory: "CharterSharesFactory",
  oracle: "ReplayOracle",
  adjustablePolicy: "MockPolicy",
  staticPolicy: "StaticPolicy",
  hook: "CharterHook",
  vault: "CharterVaultHarness",
};
const TOKEN_CONTRACT = "MockERC20";
const TOKEN_COUNT = 2;

async function readJson(file, hint) {
  try {
    return JSON.parse(await readFile(file, "utf8"));
  } catch (cause) {
    throw new Error(`Cannot read ${path.relative(repoRoot, file)}. ${hint}`, { cause });
  }
}

// Calls to a contract are recorded under its name too, so only deployments are kept.
const DEPLOYMENT_TYPES = new Set(["CREATE", "CREATE2"]);

function addressesOf(run, contractName) {
  return run.transactions
    .filter((tx) => tx.contractName === contractName && DEPLOYMENT_TYPES.has(tx.transactionType))
    .map((tx) => tx.contractAddress);
}

async function main() {
  const run = await readJson(runFile, "Deploy first: npm run deploy (with Anvil running).");

  const deployment = { chainId: Number(run.chain) };
  for (const [key, contractName] of Object.entries(SINGLE_CONTRACTS)) {
    const found = addressesOf(run, contractName);
    if (found.length !== 1) {
      throw new Error(`Expected one ${contractName} in the deployment, found ${found.length}.`);
    }
    deployment[key] = found[0];
  }
  const tokens = addressesOf(run, TOKEN_CONTRACT);
  if (tokens.length !== TOKEN_COUNT) {
    throw new Error(`Expected ${TOKEN_COUNT} ${TOKEN_CONTRACT} tokens in the deployment, found ${tokens.length}.`);
  }
  deployment.tokens = tokens;

  const abiExports = [];
  for (const [exportName, artifact] of Object.entries(ABI_ARTIFACTS)) {
    const { abi } = await readJson(path.join(repoRoot, "out", artifact), "Build first: forge build.");
    const merged = [...abi];
    for (const forwarded of FORWARDED_FUNCTION_ARTIFACTS[exportName] ?? []) {
      const source = await readJson(path.join(repoRoot, "out", forwarded), "Build first: forge build.");
      const functions = source.abi.filter((item) => item.type === "function");
      const clash = functions.find((fn) => abi.some((item) => item.type === "function" && item.name === fn.name));
      if (clash) {
        throw new Error(`${forwarded} and ${artifact} both declare ${clash.name}; the first could never be reached.`);
      }
      merged.push(...functions);
    }
    abiExports.push(`export const ${exportName} = ${JSON.stringify(merged)} as const;`);
  }

  const libraryErrors = [];
  for (const artifact of LIBRARY_ERROR_ARTIFACTS) {
    const { abi } = await readJson(path.join(repoRoot, "out", artifact), "Build first: forge build.");
    libraryErrors.push(...abi.filter((item) => item.type === "error"));
  }
  abiExports.push(`export const libraryErrorsAbi = ${JSON.stringify(libraryErrors)} as const;`);

  const libraryEvents = [];
  for (const artifact of LIBRARY_EVENT_ARTIFACTS) {
    const { abi } = await readJson(path.join(repoRoot, "out", artifact), "Build first: forge build.");
    libraryEvents.push(...abi.filter((item) => item.type === "event"));
  }
  abiExports.push(`export const libraryEventsAbi = ${JSON.stringify(libraryEvents)} as const;`);

  const banner = "// Generated by scripts/sync-contracts.mjs. Do not edit.\n";
  await mkdir(generatedDir, { recursive: true });
  await writeFile(
    path.join(generatedDir, "deployment.ts"),
    `${banner}export const deployment = ${JSON.stringify(deployment, null, 2)} as const;\n`,
  );
  await writeFile(path.join(generatedDir, "abis.ts"), `${banner}${abiExports.join("\n\n")}\n`);

  process.stdout.write(
    `Wrote ${Object.keys(deployment).length} addresses and ${abiExports.length} ABIs to src/generated.\n`,
  );
}

main().catch((error) => {
  process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
  process.exitCode = 1;
});
