// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {PoolConfig} from "../src/interfaces/ICharterHook.sol";
import {IReferenceOracle} from "../src/interfaces/IReferenceOracle.sol";
import {MarketStatus} from "../src/libraries/CharterTypes.sol";
import {CharterFixture} from "./utils/CharterFixture.sol";

contract CharterHookTest is CharterFixture {
    using PoolIdLibrary for PoolKey;

    function test_permissions_matchAddress() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeInitialize && p.beforeAddLiquidity && p.beforeSwap);
        assertFalse(p.beforeRemoveLiquidity, "exit must not be hooked");
        assertFalse(p.afterSwap || p.beforeSwapReturnDelta || p.afterAddLiquidity || p.afterRemoveLiquidity);
        assertEq(hook.vault(), address(vault));
    }

    function test_createPool_storesConfig() public view {
        assertTrue(hook.isRegistered(poolId));
        PoolConfig memory cfg = hook.poolConfig(poolId);
        assertEq(address(cfg.oracle), address(oracle));
        assertEq(address(cfg.policy), address(policy));
        assertFalse(cfg.quoteIsToken0);
        assertEq(cfg.quoteDecimals, 18);
        assertEq(cfg.baseCapacity, BASE_CAPACITY);
        assertEq(cfg.maxTier, 8);
        assertEq(cfg.maxBountyPerEpoch, 10e18);
        assertEq(cfg.feeWaitEpochs, 0, "the fixture pool pays a fee at once");
    }

    function test_createPool_announcesTheConfiguration() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.maxBountyPerEpoch = 7e18;
        p.feeWaitEpochs = 3;

        vm.expectEmit(address(hook));
        emit CharterHook.PoolRegistered(
            k.toId(), address(oracle), address(policy), false, BASE_CAPACITY, 8, 1 hours, 7e18, 3
        );
        hook.createPool(k, SQRT_PRICE_1_1, p);

        assertEq(hook.poolConfig(k.toId()).maxBountyPerEpoch, 7e18);
        assertEq(hook.poolConfig(k.toId()).feeWaitEpochs, 3);
    }

    function test_createPool_feeWaitAtTheMaximum_isAccepted() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.feeWaitEpochs = hook.MAX_FEE_WAIT_EPOCHS();

        hook.createPool(k, SQRT_PRICE_1_1, p);

        assertEq(hook.MAX_FEE_WAIT_EPOCHS(), 8);
        assertEq(hook.poolConfig(k.toId()).feeWaitEpochs, 8);
    }

    function test_createPool_feeWaitAboveTheMaximum_reverts() public {
        // A strategy keeps eight closes, so a longer wait could not be honoured.
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.feeWaitEpochs = 9;

        vm.expectRevert(CharterHook.InvalidConfig.selector);
        hook.createPool(k, SQRT_PRICE_1_1, p);
    }

    function test_createPool_withNoBountyAllowance_isAccepted() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.maxBountyPerEpoch = 0;

        hook.createPool(k, SQRT_PRICE_1_1, p);

        assertTrue(hook.isRegistered(k.toId()));
        assertEq(hook.poolConfig(k.toId()).maxBountyPerEpoch, 0);
    }

    function test_createPool_revertsOnStaticFee() public {
        PoolKey memory k = PoolKey(currency0, currency1, 3000, TICK_SPACING, IHooks(address(hook)));
        vm.expectRevert(CharterHook.InvalidPool.selector);
        hook.createPool(k, SQRT_PRICE_1_1, _poolParams());
    }

    function test_createPool_revertsOnDuplicate() public {
        vm.expectRevert(CharterHook.AlreadyRegistered.selector);
        hook.createPool(key, SQRT_PRICE_1_1, _poolParams());
    }

    function test_createPool_revertsOnMissingOracle() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.oracle = IReferenceOracle(address(0));
        vm.expectRevert(CharterHook.InvalidConfig.selector);
        hook.createPool(k, SQRT_PRICE_1_1, p);
    }

    function test_initialize_outsideCreatePool_reverts() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(k, SQRT_PRICE_1_1);
        assertFalse(hook.isRegistered(k.toId()));
    }

    function test_addLiquidity_byThirdParty_reverts() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-600, 600, 1e18, bytes32(0)), ZERO_BYTES);
    }

    function test_swap_chargesPolicyFee() public {
        _seedAndPlace();
        policy.set(1234, false);

        vm.recordLogs();
        swap(key, true, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), 1234, "fee from policy");

        policy.set(50_000, false);
        vm.recordLogs();
        swap(key, false, -1e18, ZERO_BYTES);
        assertEq(_lastSwapFee(), 50_000, "fee follows the policy");
    }

    function test_swap_whenPolicyHalts_reverts() public {
        _seedAndPlace();
        policy.set(3000, true);
        vm.expectRevert();
        swap(key, true, -1e18, ZERO_BYTES);
    }

    function test_swap_withoutReference_reverts() public {
        // A second pool whose oracle has never posted a price cannot trade.
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        hook.createPool(k, SQRT_PRICE_1_1, _poolParams());
        vm.expectRevert();
        swap(k, true, -1e18, ZERO_BYTES);
    }

    function test_unusedCallbacks_revert() public {
        vm.expectRevert(CharterHook.HookNotImplemented.selector);
        hook.afterInitialize(address(this), key, SQRT_PRICE_1_1, 0);
    }

    function test_callbacks_onlyPoolManager() public {
        vm.expectRevert();
        hook.beforeAddLiquidity(address(vault), key, ModifyLiquidityParams(-600, 600, 1e18, bytes32(0)), ZERO_BYTES);
    }

    // -- helpers --

    function _seedAndPlace() internal returns (uint256 id) {
        id = _createStrategy();
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
    }

    function _lastSwapFee() internal returns (uint24 fee) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == sig) {
                (,,,,, fee) = abi.decode(logs[i - 1].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("no Swap event");
    }
}
