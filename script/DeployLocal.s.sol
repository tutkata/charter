// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {StateView} from "v4-periphery/src/lens/StateView.sol";
import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {CharterProtocolFee} from "../src/CharterProtocolFee.sol";
import {CharterSharesFactory} from "../src/CharterSharesFactory.sol";
import {ICharterHook} from "../src/interfaces/ICharterHook.sol";
import {ReplayOracle} from "../src/oracles/ReplayOracle.sol";
import {StaticPolicy} from "../src/policies/StaticPolicy.sol";
import {CharterVaultHarness} from "../test/utils/CharterFixture.sol";
import {MockPolicy} from "../test/utils/MockPolicy.sol";

/// @title DeployLocal
/// @notice Deploys Charter and everything around it to a local Anvil chain, for the app and the
///         test console in `ui/`.
/// @dev Local only. It deploys the harness vault, which is the vault plus a rebalance that needs
///      no directive (the test console uses it; the app does not), together with mock tokens
///      named as the testnet deployment names them and a settable policy. It signs with Anvil's
///      published test mnemonic and refuses to run on any other chain.
contract DeployLocal is Script {
    string internal constant ANVIL_MNEMONIC = "test test test test test test test test test test test junk";
    uint256 internal constant ANVIL_CHAIN_ID = 31337;
    /// @dev Accounts funded and approved: deployer, two depositors, a curator and a trader.
    uint32 internal constant ACTOR_COUNT = 5;
    uint32 internal constant MIN_TIMELOCK = 1 days;
    uint32 internal constant MIN_EPOCH_LENGTH = 1 hours;
    uint24 internal constant STATIC_FEE = 3000;
    /// @dev The protocol's part of every performance fee. The deployer owns the setting and is the treasury.
    uint16 internal constant PROTOCOL_CUT_BPS = 1000;
    uint256 internal constant STOCK_PER_ACTOR = 1_000_000e18;
    uint256 internal constant USDC_PER_ACTOR = 100_000_000e6;

    /// @notice The script was pointed at a chain that is not a local Anvil chain.
    /// @param chainId The chain it was pointed at
    error NotLocalChain(uint256 chainId);
    /// @notice The hook was not deployed where the mined salt said it would be.
    /// @param expected The mined address
    /// @param actual The address the hook was deployed to
    error HookAddressMismatch(address expected, address actual);
    /// @notice The vault was not deployed at the address the hook was built for.
    /// @param expected The predicted address, which the hook holds
    /// @param actual The address the vault was deployed to
    error VaultAddressMismatch(address expected, address actual);

    /// @notice Deploy, fund the actors, and approve the vault and the routers for each of them.
    function run() external {
        if (block.chainid != ANVIL_CHAIN_ID) revert NotLocalChain(block.chainid);
        uint256 deployerKey = vm.deriveKey(ANVIL_MNEMONIC, 0);
        address deployer = vm.addr(deployerKey);

        vm.startBroadcast(deployerKey);
        PoolManager manager = new PoolManager(deployer);
        new StateView(manager);
        PoolSwapTest swapRouter = new PoolSwapTest(manager);
        PoolModifyLiquidityTest liquidityRouter = new PoolModifyLiquidityTest(manager);
        MockERC20 stock = new MockERC20("Charter Test Stock", "tSTOCK", 18);
        MockERC20 usdc = new MockERC20("Charter Test Dollar", "tUSD", 6);
        CharterSharesFactory factory = new CharterSharesFactory();
        new ReplayOracle(deployer);
        new MockPolicy();
        new StaticPolicy(STATIC_FEE);
        CharterProtocolFee protocolFee = new CharterProtocolFee(deployer);
        protocolFee.setCut(deployer, PROTOCOL_CUT_BPS);
        CharterVaultHarness vault = _deployHookAndVault(manager, factory, protocolFee, deployer);
        for (uint32 i; i < ACTOR_COUNT; ++i) {
            address actor = vm.addr(vm.deriveKey(ANVIL_MNEMONIC, i));
            stock.mint(actor, STOCK_PER_ACTOR);
            usdc.mint(actor, USDC_PER_ACTOR);
        }
        vm.stopBroadcast();

        address[3] memory spenders = [address(vault), address(swapRouter), address(liquidityRouter)];
        for (uint32 i; i < ACTOR_COUNT; ++i) {
            vm.startBroadcast(vm.deriveKey(ANVIL_MNEMONIC, i));
            for (uint256 j; j < spenders.length; ++j) {
                stock.approve(spenders[j], type(uint256).max);
                usdc.approve(spenders[j], type(uint256).max);
            }
            vm.stopBroadcast();
        }
    }

    /// @dev A v4 hook's address must carry its permission flags in its low bits, and the hook and
    ///      the vault each take the other's address in their constructor. So the vault's address
    ///      is predicted from the deployer's nonce, and a CREATE2 salt is mined that puts the
    ///      hook built for that vault at an address with the right flags.
    function _deployHookAndVault(
        IPoolManager manager,
        CharterSharesFactory factory,
        CharterProtocolFee protocolFee,
        address deployer
    ) internal returns (CharterVaultHarness vault) {
        // The hook's deployment is the deployer's next transaction and the vault's is the one after.
        address predictedVault = vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 1);
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG);
        (address minedHook, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(CharterHook).creationCode, abi.encode(manager, predictedVault));

        CharterHook hook = new CharterHook{salt: salt}(manager, predictedVault);
        if (address(hook) != minedHook) revert HookAddressMismatch(minedHook, address(hook));
        vault = new CharterVaultHarness(
            manager, ICharterHook(address(hook)), factory, MIN_TIMELOCK, MIN_EPOCH_LENGTH, protocolFee
        );
        if (address(vault) != predictedVault) revert VaultAddressMismatch(predictedVault, address(vault));
    }
}
