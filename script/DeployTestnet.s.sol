// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {CharterProtocolFee} from "../src/CharterProtocolFee.sol";
import {CharterSharesFactory} from "../src/CharterSharesFactory.sol";
import {CharterVault} from "../src/CharterVault.sol";
import {ICharterHook} from "../src/interfaces/ICharterHook.sol";
import {IProtocolFee} from "../src/interfaces/IProtocolFee.sol";
import {MarketStatus} from "../src/libraries/CharterTypes.sol";
import {ReplayOracle} from "../src/oracles/ReplayOracle.sol";
import {StaticPolicy} from "../src/policies/StaticPolicy.sol";

/// @title DeployTestnet
/// @notice Deploys Charter to a public test network, against the Uniswap v4 PoolManager that
///         is already there, and by default opens one demo pool.
/// @dev Test networks only. It deploys the real vault, not the test harness, but the price
///      feed is a `ReplayOracle`, which trusts one relayer key completely, and the demo pool's
///      two tokens are mocks that anyone can mint. It refuses to run on a main network.
///
///      Forge deploys the three linked libraries first, through the CREATE2 deployer, in the
///      order they depend on each other. The signer comes from the command line (`--account`
///      or a hardware wallet); the script reads no key.
///
///      Settings come from the environment, each with a default:
///
///      POOL_MANAGER        the v4 PoolManager; known for Unichain Sepolia and Sepolia
///      PROTOCOL_OWNER      owner of the protocol's fee setting             (the deployer)
///      PROTOCOL_TREASURY   who receives the protocol's cut                 (the owner)
///      PROTOCOL_CUT_BPS    the protocol's part of each performance fee     (1000)
///      ORACLE_RELAYER      who may post prices to the replay oracle        (the deployer)
///      STATIC_FEE          the static policy's swap fee, in pips           (3000)
///      MIN_TIMELOCK        shortest timelock a charter may set, seconds    (3600)
///      MIN_EPOCH_LENGTH    shortest epoch a charter may set, seconds       (300)
///      DEMO_POOL           open a demo pool with two mock tokens           (true)
///      FEE_WAIT_EPOCHS     closes a gain must outlast on the demo pool     (4)
///      MAX_REFERENCE_AGE   seconds a reference may age on the demo pool    (3600)
///
///      The two minimums default to demo values, so that an epoch can be closed minutes after
///      it starts. Raise them for anything meant to last.
contract DeployTestnet is Script {
    using PoolIdLibrary for PoolKey;

    // Uniswap v4 PoolManager addresses, from Uniswap's v4 deployments page as read on 30 November 2026.
    uint256 internal constant UNICHAIN_SEPOLIA = 1301;
    address internal constant UNICHAIN_SEPOLIA_POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    uint256 internal constant SEPOLIA = 11155111;
    address internal constant SEPOLIA_POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;

    int24 internal constant DEMO_TICK_SPACING = 60;
    uint8 internal constant DEMO_MAX_TIER = 8;
    /// @dev The demo pool's quote token has 6 decimals.
    uint128 internal constant DEMO_BASE_CAPACITY = 1_000_000e6;
    uint128 internal constant DEMO_BOUNTY_LIMIT = 10e6;
    uint256 internal constant DEMO_STOCK_MINT = 1_000_000e18;
    uint256 internal constant DEMO_QUOTE_MINT = 100_000_000e6;
    // The demo pool opens at 100 quote tokens per stock token. A v4 price is token1 per token0
    // in the tokens' smallest units, which depends on which of the two sorts first.
    /// @dev sqrt(1e18 / 100e6) * 2^96: the quote token is token0.
    uint160 internal constant SQRT_PRICE_QUOTE_FIRST = 7922816251426433759354395033600000;
    /// @dev sqrt(100e6 / 1e18) * 2^96: the stock token is token0.
    uint160 internal constant SQRT_PRICE_STOCK_FIRST = 792281625142643375935439;

    /// @notice What the script reads from the environment.
    struct Settings {
        IPoolManager poolManager;
        address protocolOwner;
        address treasury;
        uint16 protocolCutBps;
        address relayer;
        uint24 staticFee;
        uint32 minTimelock;
        uint32 minEpochLength;
        bool demoPool;
        uint8 feeWaitEpochs;
        uint32 maxReferenceAge;
    }

    /// @notice What the script deployed.
    struct Deployed {
        CharterSharesFactory sharesFactory;
        CharterProtocolFee protocolFee;
        ReplayOracle oracle;
        StaticPolicy staticPolicy;
        CharterHook hook;
        CharterVault vault;
        address views;
        address stock;
        address quote;
        PoolId demoPoolId;
    }

    /// @notice The script was pointed at a main network.
    /// @param chainId The chain it was pointed at
    error MainnetRefused(uint256 chainId);
    /// @notice No PoolManager is known for this chain, and POOL_MANAGER was not set.
    /// @param chainId The chain it was pointed at
    error PoolManagerUnknown(uint256 chainId);
    /// @notice The address given as the PoolManager has no code.
    /// @param poolManager The address
    error NotAContract(address poolManager);
    /// @notice The hook was not deployed where the mined salt said it would be.
    /// @param expected The mined address
    /// @param actual The address the hook was deployed to
    error HookAddressMismatch(address expected, address actual);
    /// @notice The vault was not deployed at the address the hook was built for.
    /// @param expected The predicted address, which the hook holds
    /// @param actual The address the vault was deployed to
    error VaultAddressMismatch(address expected, address actual);

    /// @notice Deploy Charter and, unless DEMO_POOL is false, a demo pool.
    function run() external {
        _refuseMainnet();
        address deployer = msg.sender;
        Settings memory s = _settings(deployer);

        vm.startBroadcast();
        Deployed memory d = _deployCore(s, deployer);
        if (s.demoPool) _openDemoPool(s, d, deployer);
        vm.stopBroadcast();

        _report(s, d, deployer);
    }

    // ---------------------------------------------------------------------
    // Deployment
    // ---------------------------------------------------------------------

    function _deployCore(Settings memory s, address deployer) internal returns (Deployed memory d) {
        d.sharesFactory = new CharterSharesFactory();
        d.oracle = new ReplayOracle(s.relayer);
        d.staticPolicy = new StaticPolicy(s.staticFee);

        // The deployer sets the cut, then hands the setting to its owner if that is someone else.
        d.protocolFee = new CharterProtocolFee(deployer);
        d.protocolFee.setCut(s.treasury, s.protocolCutBps);
        if (s.protocolOwner != deployer) d.protocolFee.setOwner(s.protocolOwner);

        (d.hook, d.vault) = _deployHookAndVault(s, d.sharesFactory, d.protocolFee, deployer);
        // The views contract is the only contract the vault creates, and a contract's nonce starts at 1.
        d.views = vm.computeCreateAddress(address(d.vault), 1);
    }

    /// @dev A v4 hook's address must carry its permission flags in its low bits, and the hook and
    ///      the vault each take the other's address in their constructor. So the vault's address
    ///      is predicted from the deployer's nonce, and a CREATE2 salt is mined that puts the
    ///      hook built for that vault at an address with the right flags.
    function _deployHookAndVault(
        Settings memory s,
        CharterSharesFactory factory,
        IProtocolFee protocolFee,
        address deployer
    ) internal returns (CharterHook hook, CharterVault vault) {
        // The hook's deployment is the deployer's next transaction and the vault's is the one after.
        address predictedVault = vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 1);
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG);
        (address minedHook, bytes32 salt) = HookMiner.find(
            CREATE2_FACTORY, flags, type(CharterHook).creationCode, abi.encode(s.poolManager, predictedVault)
        );

        hook = new CharterHook{salt: salt}(s.poolManager, predictedVault);
        if (address(hook) != minedHook) revert HookAddressMismatch(minedHook, address(hook));
        vault = new CharterVault(
            s.poolManager, ICharterHook(address(hook)), factory, s.minTimelock, s.minEpochLength, protocolFee
        );
        if (address(vault) != predictedVault) revert VaultAddressMismatch(predictedVault, address(vault));
    }

    /// @dev Two mock tokens, a first reference price if the deployer is the oracle's relayer,
    ///      and a pool at 100 quote tokens per stock token under the static policy.
    function _openDemoPool(Settings memory s, Deployed memory d, address deployer) internal {
        MockERC20 stock = new MockERC20("Charter Test Stock", "tSTOCK", 18);
        MockERC20 quote = new MockERC20("Charter Test Dollar", "tUSD", 6);
        stock.mint(deployer, DEMO_STOCK_MINT);
        quote.mint(deployer, DEMO_QUOTE_MINT);

        bool quoteIsToken0 = address(quote) < address(stock);
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(quoteIsToken0 ? address(quote) : address(stock)),
            currency1: Currency.wrap(quoteIsToken0 ? address(stock) : address(quote)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: DEMO_TICK_SPACING,
            hooks: IHooks(address(d.hook))
        });
        uint160 sqrtPriceX96 = quoteIsToken0 ? SQRT_PRICE_QUOTE_FIRST : SQRT_PRICE_STOCK_FIRST;

        // Swaps and deposits need a reference. Someone else's relayer has to post the first one.
        if (s.relayer == deployer) d.oracle.post(key.toId(), sqrtPriceX96, MarketStatus.Open);
        d.hook.createPool(
            key,
            sqrtPriceX96,
            CharterHook.PoolParams({
                oracle: d.oracle,
                policy: d.staticPolicy,
                quoteIsToken0: quoteIsToken0,
                maxTier: DEMO_MAX_TIER,
                maxReferenceAge: s.maxReferenceAge,
                baseCapacity: DEMO_BASE_CAPACITY,
                maxBountyPerEpoch: DEMO_BOUNTY_LIMIT,
                feeWaitEpochs: s.feeWaitEpochs
            })
        );

        d.stock = address(stock);
        d.quote = address(quote);
        d.demoPoolId = key.toId();
    }

    // ---------------------------------------------------------------------
    // Settings
    // ---------------------------------------------------------------------

    function _settings(address deployer) internal view returns (Settings memory s) {
        s.poolManager = IPoolManager(_poolManager());
        s.protocolOwner = vm.envOr("PROTOCOL_OWNER", deployer);
        s.treasury = vm.envOr("PROTOCOL_TREASURY", s.protocolOwner);
        s.protocolCutBps = uint16(vm.envOr("PROTOCOL_CUT_BPS", uint256(1000)));
        s.relayer = vm.envOr("ORACLE_RELAYER", deployer);
        s.staticFee = uint24(vm.envOr("STATIC_FEE", uint256(3000)));
        s.minTimelock = uint32(vm.envOr("MIN_TIMELOCK", uint256(1 hours)));
        s.minEpochLength = uint32(vm.envOr("MIN_EPOCH_LENGTH", uint256(5 minutes)));
        s.demoPool = vm.envOr("DEMO_POOL", true);
        s.feeWaitEpochs = uint8(vm.envOr("FEE_WAIT_EPOCHS", uint256(4)));
        s.maxReferenceAge = uint32(vm.envOr("MAX_REFERENCE_AGE", uint256(1 hours)));
    }

    function _poolManager() internal view returns (address poolManager) {
        poolManager = vm.envOr("POOL_MANAGER", address(0));
        if (poolManager == address(0)) {
            if (block.chainid == UNICHAIN_SEPOLIA) poolManager = UNICHAIN_SEPOLIA_POOL_MANAGER;
            else if (block.chainid == SEPOLIA) poolManager = SEPOLIA_POOL_MANAGER;
            else revert PoolManagerUnknown(block.chainid);
        }
        if (poolManager.code.length == 0) revert NotAContract(poolManager);
    }

    /// @dev Ethereum, Unichain, OP Mainnet, Base, Arbitrum One, Polygon and BNB Chain.
    function _refuseMainnet() internal view {
        uint256 id = block.chainid;
        if (id == 1 || id == 130 || id == 10 || id == 8453 || id == 42161 || id == 137 || id == 56) {
            revert MainnetRefused(id);
        }
    }

    // ---------------------------------------------------------------------
    // Report
    // ---------------------------------------------------------------------

    /// @dev Print the addresses. When the run is being broadcast, also write them to
    ///      deployments/<chain id>.json; a dry run writes nothing.
    function _report(Settings memory s, Deployed memory d, address deployer) internal {
        string memory json = "charter";
        vm.serializeUint(json, "chainId", block.chainid);
        vm.serializeAddress(json, "deployer", deployer);
        vm.serializeAddress(json, "poolManager", address(s.poolManager));
        vm.serializeAddress(json, "hook", address(d.hook));
        vm.serializeAddress(json, "vault", address(d.vault));
        vm.serializeAddress(json, "vaultViews", d.views);
        vm.serializeAddress(json, "sharesFactory", address(d.sharesFactory));
        vm.serializeAddress(json, "protocolFee", address(d.protocolFee));
        vm.serializeAddress(json, "oracle", address(d.oracle));
        vm.serializeAddress(json, "oracleRelayer", s.relayer);
        vm.serializeAddress(json, "demoStockToken", d.stock);
        vm.serializeAddress(json, "demoQuoteToken", d.quote);
        vm.serializeBytes32(json, "demoPoolId", PoolId.unwrap(d.demoPoolId));
        vm.serializeInt(json, "demoTickSpacing", DEMO_TICK_SPACING);
        string memory out = vm.serializeAddress(json, "staticPolicy", address(d.staticPolicy));

        console2.log("Charter on chain", block.chainid);
        console2.log("  PoolManager  ", address(s.poolManager));
        console2.log("  hook         ", address(d.hook));
        console2.log("  vault        ", address(d.vault));
        console2.log("  vault views  ", d.views);
        console2.log("  shares factory", address(d.sharesFactory));
        console2.log("  protocol fee ", address(d.protocolFee));
        console2.log("  oracle       ", address(d.oracle));
        console2.log("  static policy", address(d.staticPolicy));
        if (s.demoPool) {
            console2.log("  demo stock   ", d.stock);
            console2.log("  demo quote   ", d.quote);
            console2.log("  demo pool id ");
            console2.logBytes32(PoolId.unwrap(d.demoPoolId));
        }

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            string memory dir = string.concat(vm.projectRoot(), "/deployments");
            vm.createDir(dir, true);
            vm.writeJson(out, string.concat(dir, "/", vm.toString(block.chainid), ".json"));
        }
    }
}
