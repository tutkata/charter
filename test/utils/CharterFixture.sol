// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Deployers} from "v4-core/test/utils/Deployers.sol";
import {SortTokens} from "v4-core/test/utils/SortTokens.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";

import {CharterHook} from "../../src/CharterHook.sol";
import {CharterProtocolFee} from "../../src/CharterProtocolFee.sol";
import {CharterVault} from "../../src/CharterVault.sol";
import {CharterVaultViews} from "../../src/CharterVaultViews.sol";
import {CharterShares} from "../../src/CharterShares.sol";
import {CharterSharesFactory} from "../../src/CharterSharesFactory.sol";
import {ICharterHook} from "../../src/interfaces/ICharterHook.sol";
import {IProtocolFee} from "../../src/interfaces/IProtocolFee.sol";
import {ReplayOracle} from "../../src/oracles/ReplayOracle.sol";
import {Charter, MarketStatus, Position, Range, Strategy} from "../../src/libraries/CharterTypes.sol";
import {MockPolicy} from "./MockPolicy.sol";

/// @notice Exposes the rebalance primitive so tests can place liquidity before
///         directive verification exists.
contract CharterVaultHarness is CharterVault {
    constructor(
        IPoolManager poolManager_,
        ICharterHook hook_,
        CharterSharesFactory factory_,
        uint32 minTimelock_,
        uint32 minEpochLength_,
        IProtocolFee protocolFee_
    ) CharterVault(poolManager_, hook_, factory_, minTimelock_, minEpochLength_, protocolFee_) {}

    function harnessRebalance(uint256 id, Range[] calldata ranges) external {
        // No bounty: the harness stands in for a directive, and no executor is owed anything.
        poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(id, ranges, Bounty(address(0), 0, false))));
    }
}

/// @notice The pool a fixture deploys.
struct PoolSetup {
    uint8 decimals0;
    uint8 decimals1;
    bool quoteIsToken0;
    uint160 sqrtPriceX96; // starting pool price, also posted as the first oracle reference
    uint128 baseCapacity; // tier 0 deposit cap, in the quote token
}

/// @notice Deploys a PoolManager, two tokens, the Charter hook and vault, and one pool.
/// @dev The default pool has two 18-decimal tokens at price 1 with token1 as quote. A test
///      overrides `_poolSetup` to change the decimals, the quote side, the price or the capacity.
abstract contract CharterFixture is Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    uint32 internal constant MIN_TIMELOCK = 1 days;
    uint32 internal constant MIN_EPOCH = 1 hours;
    int24 internal constant TICK_SPACING = 60;
    uint128 internal constant BASE_CAPACITY = 1_000_000e18;
    /// @dev Whole quote tokens the fixture pool lets a strategy pay executors in one epoch.
    uint256 internal constant BOUNTY_LIMIT_TOKENS = 10;
    /// @dev The protocol's part of every performance fee: a tenth, to `treasury`.
    uint16 internal constant PROTOCOL_CUT_BPS = 1000;

    CharterVaultHarness internal vault;
    /// @dev The vault's own address, typed as its views. The vault serves its views and
    ///      getters through its fallback, so tests read them through this. A test that
    ///      replaces `vault` must point this at the new one.
    CharterVaultViews internal views;
    CharterHook internal hook;
    CharterSharesFactory internal factory;
    CharterProtocolFee internal protocolFee;
    ReplayOracle internal oracle;
    MockPolicy internal policy;
    PoolId internal poolId;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal curator = makeAddr("curator");
    address internal treasury = makeAddr("treasury");

    function setUp() public virtual {
        PoolSetup memory setup = _poolSetup();
        deployFreshManagerAndRouters();
        _deployCurrencies(setup.decimals0, setup.decimals1);

        address hookAddress = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG)
                ^ (0x4444 << 144)
        );
        factory = new CharterSharesFactory();
        // The test contract owns the protocol's fee setting.
        protocolFee = new CharterProtocolFee(address(this));
        protocolFee.setCut(treasury, PROTOCOL_CUT_BPS);
        vault =
            new CharterVaultHarness(manager, ICharterHook(hookAddress), factory, MIN_TIMELOCK, MIN_EPOCH, protocolFee);
        views = CharterVaultViews(address(vault));
        deployCodeTo("CharterHook.sol:CharterHook", abi.encode(manager, address(vault)), hookAddress);
        hook = CharterHook(hookAddress);

        oracle = new ReplayOracle(address(this));
        policy = new MockPolicy();

        key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, TICK_SPACING, IHooks(hookAddress));
        poolId = key.toId();
        oracle.post(poolId, setup.sqrtPriceX96, MarketStatus.Open);
        hook.createPool(key, setup.sqrtPriceX96, _poolParams());

        _fund(address(this));
        _fund(alice);
        _fund(bob);
    }

    function _poolSetup() internal pure virtual returns (PoolSetup memory) {
        return PoolSetup({
            decimals0: 18,
            decimals1: 18,
            quoteIsToken0: false,
            sqrtPriceX96: SQRT_PRICE_1_1,
            baseCapacity: BASE_CAPACITY
        });
    }

    function _poolParams() internal view returns (CharterHook.PoolParams memory) {
        PoolSetup memory setup = _poolSetup();
        return CharterHook.PoolParams({
            oracle: oracle,
            policy: policy,
            quoteIsToken0: setup.quoteIsToken0,
            maxTier: 8,
            maxReferenceAge: 1 hours,
            baseCapacity: setup.baseCapacity,
            maxBountyPerEpoch: uint128(BOUNTY_LIMIT_TOKENS * _quoteUnit()),
            feeWaitEpochs: _feeWaitEpochs()
        });
    }

    /// @dev Closes a gain must outlast on the fixture pool before its performance fee is paid.
    ///      None by default, so a fee is minted at the close that earns it.
    function _feeWaitEpochs() internal pure virtual returns (uint8) {
        return 0;
    }

    /// @dev One whole quote token of the fixture pool, in its own decimals.
    function _quoteUnit() internal pure returns (uint256) {
        PoolSetup memory setup = _poolSetup();
        return 10 ** (setup.quoteIsToken0 ? setup.decimals0 : setup.decimals1);
    }

    /// @dev Deploys two tokens so that the lower address has `decimals0`. A token's decimals are
    ///      fixed at construction and v4 orders currencies by address, so the two deployment
    ///      addresses are predicted first to decide which token to deploy first.
    function _deployCurrencies(uint8 decimals0, uint8 decimals1) internal {
        uint64 nonce = vm.getNonce(address(this));
        bool firstSortsLower =
            vm.computeCreateAddress(address(this), nonce) < vm.computeCreateAddress(address(this), nonce + 1);
        MockERC20 first = _deployToken(firstSortsLower ? decimals0 : decimals1);
        MockERC20 second = _deployToken(firstSortsLower ? decimals1 : decimals0);
        (currency0, currency1) = SortTokens.sort(first, second);
        assertEq(MockERC20(Currency.unwrap(currency0)).decimals(), decimals0, "token0 decimals");
        assertEq(MockERC20(Currency.unwrap(currency1)).decimals(), decimals1, "token1 decimals");
    }

    /// @dev Mints the test contract a large balance and approves the routers the tests use.
    function _deployToken(uint8 decimals) internal returns (MockERC20 token) {
        token = new MockERC20("TEST", "TEST", decimals);
        token.mint(address(this), 2 ** 255);
        token.approve(address(swapRouter), type(uint256).max);
        token.approve(address(modifyLiquidityRouter), type(uint256).max);
    }

    /// @dev Four rebalances an epoch at one quote token each: inside the pool's bounty limit of ten.
    function _charter() internal pure returns (Charter memory) {
        return Charter({
            minWidth: 120,
            maxWidth: 12_000,
            maxDistance: 6_000,
            maxSpotDeviation: 100,
            maxRanges: 3,
            maxRebalancesPerEpoch: 4,
            minRebalanceInterval: 10 minutes,
            epochLength: 1 days,
            performanceFeeBps: 1000,
            maxDrawdownBps: 2000,
            safeWidth: 6_000,
            timelock: 2 days,
            executorBounty: uint128(_quoteUnit())
        });
    }

    function _createStrategy() internal returns (uint256 id) {
        id = vault.createStrategy(key, _charter(), curator, "Charter Strategy", "CHS");
    }

    function _fund(address who) internal {
        MockERC20 t0 = MockERC20(Currency.unwrap(currency0));
        MockERC20 t1 = MockERC20(Currency.unwrap(currency1));
        if (who != address(this)) {
            t0.mint(who, 1_000_000e18);
            t1.mint(who, 1_000_000e18);
        }
        vm.startPrank(who);
        t0.approve(address(vault), type(uint256).max);
        t1.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _shares(uint256 id) internal view returns (CharterShares) {
        return views.strategy(id).shares;
    }

    function _oneRange(int24 lower, int24 upper) internal pure returns (Range[] memory ranges) {
        ranges = new Range[](1);
        ranges[0] = Range(lower, upper, 10_000, 10_000);
    }

    function _balance(Currency c, address who) internal view returns (uint256) {
        return c.balanceOf(who);
    }

    /// @dev Liquidity the PoolManager records for one of the vault's positions.
    function _managerLiquidity(uint256 id, int24 lower, int24 upper) internal view returns (uint128 liquidity) {
        (liquidity,,) = manager.getPositionInfo(poolId, address(vault), lower, upper, bytes32(id));
    }

    /// @dev The vault's claims must cover the idle balances of every strategy.
    function _assertClaimsCoverIdle(uint256 id) internal view {
        Strategy memory s = views.strategy(id);
        assertGe(manager.balanceOf(address(vault), currency0.toId()), s.idle0, "claims0 < idle0");
        assertGe(manager.balanceOf(address(vault), currency1.toId()), s.idle1, "claims1 < idle1");
    }

    /// @dev Alice deposits with a preview's quote as her maximum and must pay exactly the quote.
    function _assertDepositTakes(uint256 id, uint256 shares, uint256 quoted0, uint256 quoted1) internal {
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, shares, quoted0, quoted1, alice);
        assertEq(paid0, quoted0, "token0 quote");
        assertEq(paid1, quoted1, "token1 quote");
    }
}
