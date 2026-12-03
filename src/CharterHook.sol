// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {ImmutableState} from "v4-periphery/src/base/ImmutableState.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {ICharterHook, PoolConfig} from "./interfaces/ICharterHook.sol";
import {IReferenceOracle} from "./interfaces/IReferenceOracle.sol";
import {IPoolPolicy} from "./interfaces/IPoolPolicy.sol";
import {FEE_WAIT_CAPACITY, Reference} from "./libraries/CharterTypes.sol";

/// @title CharterHook
/// @notice Uniswap v4 hook for Charter pools.
///         It admits liquidity only from the Charter vault, takes the swap fee from the
///         pool's policy module, and reverts swaps the policy halts.
/// @dev Pools can only be created through `createPool`, which records the pool's oracle,
///      policy, capacity schedule and bounty limit. None of them can change afterwards.
contract CharterHook is IHooks, ICharterHook, ImmutableState {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    /// @notice Highest capacity tier a pool may configure.
    uint8 public constant MAX_TIER = 16;
    /// @notice Most closes a pool may make a gain outlast before its performance fee is paid.
    uint8 public constant MAX_FEE_WAIT_EPOCHS = FEE_WAIT_CAPACITY;

    /// @inheritdoc ICharterHook
    address public immutable vault;

    mapping(PoolId => PoolConfig) internal _configs;

    /// @notice Parameters chosen by the pool creator.
    struct PoolParams {
        IReferenceOracle oracle;
        IPoolPolicy policy;
        bool quoteIsToken0;
        uint8 maxTier;
        uint32 maxReferenceAge;
        uint128 baseCapacity;
        // The most a strategy on this pool may pay executors in one epoch, in the quote token.
        // The curator sets the bounty, so the pool bounds it. Zero allows no bounty at all.
        uint128 maxBountyPerEpoch;
        // Closes a gain must outlast before a strategy on this pool mints its performance fee.
        // The curator is the one paid, so the pool sets it. Zero pays a fee at the close that earns it.
        uint8 feeWaitEpochs;
    }

    /// @notice A pool was created with its permanent configuration.
    /// @param id The pool
    /// @param oracle The pool's reference oracle
    /// @param policy The pool's policy module
    /// @param quoteIsToken0 Whether the quote token is currency0
    /// @param baseCapacity The tier 0 deposit cap, in the quote token
    /// @param maxTier The highest capacity tier
    /// @param maxReferenceAge Seconds a reference may age while the market is open
    /// @param maxBountyPerEpoch The most a strategy may pay executors in one epoch, in the quote token
    /// @param feeWaitEpochs Closes a gain must outlast before its performance fee is paid
    event PoolRegistered(
        PoolId indexed id,
        address indexed oracle,
        address indexed policy,
        bool quoteIsToken0,
        uint128 baseCapacity,
        uint8 maxTier,
        uint32 maxReferenceAge,
        uint128 maxBountyPerEpoch,
        uint8 feeWaitEpochs
    );

    error HookNotImplemented();
    error OnlyVault();
    error OnlyThroughCreatePool();
    error InvalidPool();
    error InvalidConfig();
    error AlreadyRegistered();
    error SwapHalted();

    constructor(IPoolManager poolManager_, address vault_) ImmutableState(poolManager_) {
        vault = vault_;
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ---------------------------------------------------------------------
    // Pool registry
    // ---------------------------------------------------------------------

    /// @notice Register a pool's configuration and initialize it in the PoolManager.
    /// @dev Permissionless. The pool must use this hook, the dynamic-fee flag and two ERC-20s.
    function createPool(PoolKey calldata key, uint160 sqrtPriceX96, PoolParams calldata p)
        external
        returns (PoolId id)
    {
        if (address(key.hooks) != address(this)) revert InvalidPool();
        if (key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) revert InvalidPool();
        if (key.currency0.isAddressZero()) revert InvalidPool(); // native currency is not supported
        if (
            address(p.oracle) == address(0) || address(p.policy) == address(0) || p.baseCapacity == 0
                || p.maxTier > MAX_TIER || p.maxReferenceAge == 0 || p.feeWaitEpochs > MAX_FEE_WAIT_EPOCHS
        ) revert InvalidConfig();

        id = key.toId();
        if (address(_configs[id].oracle) != address(0)) revert AlreadyRegistered();

        Currency quote = p.quoteIsToken0 ? key.currency0 : key.currency1;
        uint8 quoteDecimals = IERC20Metadata(Currency.unwrap(quote)).decimals();
        if (quoteDecimals > 18) revert InvalidConfig();

        _configs[id] = PoolConfig({
            oracle: p.oracle,
            policy: p.policy,
            quoteIsToken0: p.quoteIsToken0,
            quoteDecimals: quoteDecimals,
            maxTier: p.maxTier,
            feeWaitEpochs: p.feeWaitEpochs,
            maxReferenceAge: p.maxReferenceAge,
            baseCapacity: p.baseCapacity,
            maxBountyPerEpoch: p.maxBountyPerEpoch
        });
        emit PoolRegistered(
            id,
            address(p.oracle),
            address(p.policy),
            p.quoteIsToken0,
            p.baseCapacity,
            p.maxTier,
            p.maxReferenceAge,
            p.maxBountyPerEpoch,
            p.feeWaitEpochs
        );

        poolManager.initialize(key, sqrtPriceX96);
    }

    /// @inheritdoc ICharterHook
    function isRegistered(PoolId id) public view returns (bool) {
        return address(_configs[id].oracle) != address(0);
    }

    /// @inheritdoc ICharterHook
    function poolConfig(PoolId id) external view returns (PoolConfig memory) {
        return _configs[id];
    }

    // ---------------------------------------------------------------------
    // Hook callbacks in use
    // ---------------------------------------------------------------------

    /// @dev Only pools created through `createPool` exist: the hook itself must be the initializer.
    function beforeInitialize(address sender, PoolKey calldata, uint160)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != address(this)) revert OnlyThroughCreatePool();
        return IHooks.beforeInitialize.selector;
    }

    /// @dev The vault is the only liquidity provider a Charter pool admits.
    function beforeAddLiquidity(address sender, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != vault) revert OnlyVault();
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @dev The swap fee comes from the pool's policy; a policy may also halt the swap.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        PoolConfig storage cfg = _configs[id];
        (, int24 tick,,) = poolManager.getSlot0(id);
        Reference memory ref = cfg.oracle.getReference(id);

        (uint24 fee, bool halt) = cfg.policy.swapFee(key, params.zeroForOne, tick, ref);
        if (halt) revert SwapHalted();
        if (fee > LPFeeLibrary.MAX_LP_FEE) fee = LPFeeLibrary.MAX_LP_FEE;

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    // ---------------------------------------------------------------------
    // Hook callbacks not in use
    // ---------------------------------------------------------------------

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        pure
        returns (bytes4, int128)
    {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }
}
