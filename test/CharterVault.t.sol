// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {CharterVault} from "../src/CharterVault.sol";
import {CharterVaultBase} from "../src/base/CharterVaultBase.sol";
import {CharterShares} from "../src/CharterShares.sol";
import {ICharterHook} from "../src/interfaces/ICharterHook.sol";
import {Charter, MarketStatus, Position, Range, Strategy} from "../src/libraries/CharterTypes.sol";
import {CharterFixture, CharterVaultHarness} from "./utils/CharterFixture.sol";

contract CharterVaultTest is CharterFixture {
    using CurrencyLibrary for Currency;

    // What the fixture pool lets a strategy pay executors in one epoch: ten quote tokens.
    uint256 internal constant POOL_BOUNTY_LIMIT = 10e18;

    uint256 internal id;

    function setUp() public override {
        super.setUp();
        id = _createStrategy();
    }

    // ---------------------------------------------------------------------
    // Strategies
    // ---------------------------------------------------------------------

    function test_createStrategy_storesState() public view {
        Strategy memory s = views.strategy(id);
        assertEq(s.curator, curator);
        assertEq(s.charterHash, keccak256(abi.encode(_charter())));
        assertEq(s.shares.vault(), address(vault));
        assertEq(s.shares.strategyId(), id);
        assertEq(s.shares.totalSupply(), 0);
        assertEq(views.charterOf(id).minWidth, 120);
        assertEq(views.capacityOf(id), BASE_CAPACITY);
        assertEq(views.strategyCount(), 1);
    }

    function test_createStrategy_onForeignPool_reverts() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        vm.expectRevert(CharterVault.PoolNotRegistered.selector);
        vault.createStrategy(k, _charter(), curator, "x", "x");
    }

    function test_createStrategy_invalidCharter_reverts() public {
        Charter memory c = _charter();
        c.minWidth = 30; // narrower than tick spacing
        vm.expectRevert(CharterVault.InvalidCharter.selector);
        vault.createStrategy(key, c, curator, "x", "x");

        c = _charter();
        c.performanceFeeBps = 3001;
        vm.expectRevert(CharterVault.InvalidCharter.selector);
        vault.createStrategy(key, c, curator, "x", "x");

        c = _charter();
        c.timelock = MIN_TIMELOCK - 1;
        vm.expectRevert(CharterVault.InvalidCharter.selector);
        vault.createStrategy(key, c, curator, "x", "x");

        c = _charter();
        c.maxRanges = 5;
        vm.expectRevert(CharterVault.InvalidCharter.selector);
        vault.createStrategy(key, c, curator, "x", "x");
    }

    function test_createStrategy_zeroLengthEpoch_reverts() public {
        // A vault deployed with no minimum epoch still refuses an epoch of no length: the
        // rebalance count, and so the bounty limit, is per epoch.
        CharterVaultHarness lax =
            new CharterVaultHarness(manager, ICharterHook(address(hook)), factory, MIN_TIMELOCK, 0, protocolFee);
        Charter memory c = _charter();
        c.epochLength = 0;
        vm.expectRevert(CharterVault.InvalidCharter.selector);
        lax.createStrategy(key, c, curator, "x", "x");

        c.epochLength = 1;
        assertEq(lax.createStrategy(key, c, curator, "x", "x"), 1);
    }

    // ---------------------------------------------------------------------
    // The pool's bounty limit
    // ---------------------------------------------------------------------

    function test_createStrategy_bountyAtThePoolLimit_isAccepted() public {
        Charter memory c = _charter();
        c.maxRebalancesPerEpoch = 1;
        c.executorBounty = uint128(POOL_BOUNTY_LIMIT);

        uint256 created = vault.createStrategy(key, c, curator, "x", "x");

        assertEq(views.charterOf(created).executorBounty, POOL_BOUNTY_LIMIT);
    }

    function test_createStrategy_bountyAboveThePoolLimit_reverts() public {
        Charter memory c = _charter();
        c.maxRebalancesPerEpoch = 1;
        c.executorBounty = uint128(POOL_BOUNTY_LIMIT + 1);

        vm.expectRevert(CharterVault.BountyAboveLimit.selector);
        vault.createStrategy(key, c, curator, "x", "x");
    }

    function test_createStrategy_bountyLimitCountsEveryRebalanceOfAnEpoch() public {
        // One token per rebalance fits into the pool's ten tokens ten times, not eleven.
        Charter memory c = _charter();
        c.executorBounty = 1e18;
        c.maxRebalancesPerEpoch = 11;
        vm.expectRevert(CharterVault.BountyAboveLimit.selector);
        vault.createStrategy(key, c, curator, "x", "x");

        c.maxRebalancesPerEpoch = 10;
        uint256 created = vault.createStrategy(key, c, curator, "x", "x");
        assertEq(views.charterOf(created).maxRebalancesPerEpoch, 10);
    }

    function test_createStrategy_largestBountyAndCount_isRefusedWithoutOverflow() public {
        Charter memory c = _charter();
        c.executorBounty = type(uint128).max;
        c.maxRebalancesPerEpoch = type(uint16).max;

        vm.expectRevert(CharterVault.BountyAboveLimit.selector);
        vault.createStrategy(key, c, curator, "x", "x");
    }

    function test_createStrategy_onAPoolWithNoBountyAllowance_onlyAZeroBountyPasses() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.maxBountyPerEpoch = 0;
        hook.createPool(k, SQRT_PRICE_1_1, p);

        Charter memory c = _charter();
        c.executorBounty = 1;
        vm.expectRevert(CharterVault.BountyAboveLimit.selector);
        vault.createStrategy(k, c, curator, "x", "x");

        c.executorBounty = 0;
        uint256 created = vault.createStrategy(k, c, curator, "x", "x");
        assertEq(views.charterOf(created).executorBounty, 0);
    }

    function testFuzz_createStrategy_bountyBudgetIsBoundedByThePool(uint128 bounty, uint16 rebalances) public {
        // Up to twice the limit and a handful of rebalances, so both outcomes come up often.
        bounty = uint128(bound(bounty, 0, 2 * POOL_BOUNTY_LIMIT));
        rebalances = uint16(bound(rebalances, 1, 8));
        Charter memory c = _charter();
        c.executorBounty = bounty;
        c.maxRebalancesPerEpoch = rebalances;

        if (uint256(bounty) * rebalances > POOL_BOUNTY_LIMIT) {
            vm.expectRevert(CharterVault.BountyAboveLimit.selector);
        }
        vault.createStrategy(key, c, curator, "x", "x");
    }

    function test_shares_onlyVaultMints() public {
        CharterShares shares = _shares(id);
        vm.expectRevert(CharterShares.OnlyVault.selector);
        shares.mint(address(this), 1);
    }

    // ---------------------------------------------------------------------
    // Seed
    // ---------------------------------------------------------------------

    function test_seed_mintsSharesAtReferenceValue() public {
        uint256 before0 = _balance(currency0, address(this));
        uint256 shares = vault.seed(id, 100e18, 100e18, alice);

        // At price 1 with 18-decimal quote, 100 + 100 tokens are worth 200 quote units.
        assertEq(shares, 200e18 - views.MINIMUM_SHARES());
        assertEq(_shares(id).balanceOf(alice), shares);
        assertEq(_shares(id).totalSupply(), 200e18);
        assertEq(before0 - _balance(currency0, address(this)), 100e18);

        Strategy memory s = views.strategy(id);
        assertEq(s.idle0, 100e18);
        assertEq(s.idle1, 100e18);
        assertEq(views.navOf(id), 200e18);
        _assertClaimsCoverIdle(id);
        // No ERC-20 tokens rest in the vault: idle is held as claims in the PoolManager.
        assertEq(_balance(currency0, address(vault)), 0);
    }

    function test_seed_twice_reverts() public {
        vault.seed(id, 100e18, 100e18, address(this));
        vm.expectRevert(CharterVault.AlreadySeeded.selector);
        vault.seed(id, 1e18, 1e18, address(this));
    }

    function test_seed_dust_reverts() public {
        vm.expectRevert(CharterVault.DepositTooSmall.selector);
        vault.seed(id, 400, 400, address(this));
    }

    function test_seed_overCapacity_reverts() public {
        vm.expectRevert(CharterVault.CapacityExceeded.selector);
        vault.seed(id, 600_000e18, 600_000e18, address(this));
    }

    function test_seed_staleOpenReference_reverts() public {
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(CharterVaultBase.ReferenceStale.selector);
        vault.seed(id, 100e18, 100e18, address(this));
    }

    function test_seed_closedMarketReference_acceptedAtAnyAge() public {
        oracle.setStatus(poolId, MarketStatus.Closed);
        vm.warp(block.timestamp + 2 days);
        vault.seed(id, 100e18, 100e18, address(this));
        assertEq(_shares(id).totalSupply(), 200e18);
    }

    // ---------------------------------------------------------------------
    // Deposit and withdraw, idle only
    // ---------------------------------------------------------------------

    function test_deposit_beforeSeed_reverts() public {
        vm.expectRevert(CharterVaultBase.NotSeeded.selector);
        vault.deposit(id, 1e18, type(uint256).max, type(uint256).max, address(this));
    }

    function test_deposit_idleOnly_isProRata() public {
        vault.seed(id, 100e18, 300e18, address(this));
        uint256 supply = _shares(id).totalSupply();

        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.deposit(id, supply / 2, type(uint256).max, type(uint256).max, alice);

        assertEq(a0, 50e18);
        assertEq(a1, 150e18);
        assertEq(_shares(id).balanceOf(alice), supply / 2);
        Strategy memory s = views.strategy(id);
        assertEq(s.idle0, 150e18);
        assertEq(s.idle1, 450e18);
        _assertClaimsCoverIdle(id);
    }

    function test_deposit_slippage_reverts() public {
        vault.seed(id, 100e18, 100e18, address(this));
        vm.prank(alice);
        vm.expectRevert(CharterVault.SlippageExceeded.selector);
        vault.deposit(id, 100e18, 49e18, type(uint256).max, alice);
    }

    function test_deposit_overCapacity_reverts() public {
        vault.seed(id, 400_000e18, 400_000e18, address(this));
        uint256 supply = _shares(id).totalSupply();
        vm.prank(alice);
        vm.expectRevert(CharterVault.CapacityExceeded.selector);
        vault.deposit(id, supply / 2, type(uint256).max, type(uint256).max, alice);
    }

    function test_withdraw_idleOnly_returnsProRata() public {
        uint256 shares = vault.seed(id, 100e18, 300e18, address(this));
        uint256 before0 = _balance(currency0, bob);
        uint256 before1 = _balance(currency1, bob);

        (uint256 a0, uint256 a1) = vault.withdraw(id, shares, 0, 0, bob);

        // Everything except the locked minimum shares' portion comes back.
        assertApproxEqAbs(a0, 100e18, 1e6);
        assertApproxEqAbs(a1, 300e18, 1e6);
        assertLe(a0, 100e18);
        assertLe(a1, 300e18);
        assertEq(_balance(currency0, bob) - before0, a0);
        assertEq(_balance(currency1, bob) - before1, a1);
        assertEq(_shares(id).balanceOf(address(this)), 0);
        _assertClaimsCoverIdle(id);
    }

    function test_withdraw_slippage_reverts() public {
        uint256 shares = vault.seed(id, 100e18, 100e18, address(this));
        vm.expectRevert(CharterVault.SlippageExceeded.selector);
        vault.withdraw(id, shares, 101e18, 0, address(this));
    }

    function test_withdraw_moreThanBalance_reverts() public {
        vault.seed(id, 100e18, 100e18, address(this));
        vm.prank(alice);
        vm.expectRevert();
        vault.withdraw(id, 1e18, 0, 0, alice);
    }

    // ---------------------------------------------------------------------
    // Exit guarantee
    // ---------------------------------------------------------------------

    function test_withdraw_worksWhenOracleIsUnavailable() public {
        uint256 shares = vault.seed(id, 100e18, 100e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        oracle.setStatus(poolId, MarketStatus.Unknown);

        // Deposits pause without a usable reference...
        vm.prank(alice);
        vm.expectRevert(CharterVaultBase.ReferenceUnavailable.selector);
        vault.deposit(id, 1e18, type(uint256).max, type(uint256).max, alice);

        // ...but the exit stays open.
        (uint256 a0, uint256 a1) = vault.withdraw(id, shares, 0, 0, address(this));
        assertApproxEqAbs(a0, 100e18, 1e6);
        assertApproxEqAbs(a1, 100e18, 1e6);
    }

    function test_withdraw_worksWhenPolicyHalts() public {
        uint256 shares = vault.seed(id, 100e18, 100e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        policy.set(3000, true);
        (uint256 a0, uint256 a1) = vault.withdraw(id, shares, 0, 0, address(this));
        assertGt(a0, 99e18);
        assertGt(a1, 99e18);
    }

    // ---------------------------------------------------------------------
    // Rebalance primitive
    // ---------------------------------------------------------------------

    function test_rebalance_placesLiquidity_matchingPoolManager() public {
        vault.seed(id, 100e18, 100e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));

        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 1);
        assertEq(ps[0].tickLower, -600);
        assertEq(ps[0].tickUpper, 600);
        assertGt(ps[0].liquidity, 0);
        assertEq(_managerLiquidity(id, -600, 600), ps[0].liquidity);

        // A symmetric range at price 1 uses both tokens almost fully.
        Strategy memory s = views.strategy(id);
        assertLt(s.idle0, 1e12);
        assertLt(s.idle1, 1e12);
        (uint256 t0, uint256 t1) = views.totalAmounts(id);
        assertApproxEqAbs(t0, 100e18, 10);
        assertApproxEqAbs(t1, 100e18, 10);
        _assertClaimsCoverIdle(id);
    }

    function test_rebalance_neverSwaps_surplusStaysIdle() public {
        // Three times more token1 than token0: a symmetric range can only use a third of token1.
        vault.seed(id, 100e18, 300e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));

        Strategy memory s = views.strategy(id);
        assertLt(s.idle0, 1e12, "token0 fully used");
        assertApproxEqAbs(s.idle1, 200e18, 1e12, "surplus token1 idle");
        (uint256 t0, uint256 t1) = views.totalAmounts(id);
        assertApproxEqAbs(t0, 100e18, 10, "token0 conserved");
        assertApproxEqAbs(t1, 300e18, 10, "token1 conserved");
    }

    function test_rebalance_baseAndSingleSidedRange() public {
        vault.seed(id, 100e18, 300e18, address(this));

        // Base range takes all token0 and a third of token1; a range below the price,
        // which holds only token1, takes the remaining two thirds.
        Range[] memory ranges = new Range[](2);
        ranges[0] = Range(-600, 600, 10_000, 3_334);
        ranges[1] = Range(-1200, -600, 0, 6_666);
        vault.harnessRebalance(id, ranges);

        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 2);
        assertEq(_managerLiquidity(id, -1200, -600), ps[1].liquidity);
        Strategy memory s = views.strategy(id);
        assertLt(s.idle1, 1e18, "almost all token1 placed");
        (uint256 t0, uint256 t1) = views.totalAmounts(id);
        assertApproxEqAbs(t0, 100e18, 10);
        assertApproxEqAbs(t1, 300e18, 10);
    }

    function test_rebalance_replacesOldPositions() public {
        vault.seed(id, 100e18, 100e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        vault.harnessRebalance(id, _oneRange(-1200, 1200));

        assertEq(_managerLiquidity(id, -600, 600), 0, "old range emptied");
        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 1);
        assertEq(_managerLiquidity(id, -1200, 1200), ps[0].liquidity);
        (uint256 t0, uint256 t1) = views.totalAmounts(id);
        assertApproxEqAbs(t0, 100e18, 20);
        assertApproxEqAbs(t1, 100e18, 20);
    }

    function test_rebalance_tooManyRanges_reverts() public {
        vault.seed(id, 100e18, 100e18, address(this));
        Range[] memory ranges = new Range[](5);
        for (uint256 i; i < 5; ++i) {
            ranges[i] = Range(-600, 600, 2_000, 2_000);
        }
        vm.expectRevert();
        vault.harnessRebalance(id, ranges);
    }

    function test_rebalance_priceJustInsideLowerEdge_placesLiquidity() public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        // A dust trade leaves the pool a hair above tick 0, the lower edge of the next range.
        // There the token1 budget alone would buy more liquidity than a uint128 holds.
        swap(key, false, -6770, ZERO_BYTES);

        vault.harnessRebalance(id, _oneRange(0, 1500));

        // Almost the whole range lies above the price: it takes the token0 and next to no token1.
        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 1);
        assertEq(_managerLiquidity(id, 0, 1500), ps[0].liquidity);
        Strategy memory s = views.strategy(id);
        assertLt(s.idle0, 1e12, "token0 placed");
        assertApproxEqAbs(s.idle1, 1_000e18, 1e12, "token1 stays idle");
    }

    function test_rebalance_priceJustInsideUpperEdge_placesLiquidity() public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        // The mirror case: a hair below tick 0, the upper edge of the next range.
        swap(key, true, -6770, ZERO_BYTES);

        vault.harnessRebalance(id, _oneRange(-1500, 0));

        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 1);
        assertEq(_managerLiquidity(id, -1500, 0), ps[0].liquidity);
        Strategy memory s = views.strategy(id);
        assertLt(s.idle1, 1e12, "token1 placed");
        assertApproxEqAbs(s.idle0, 1_000e18, 1e12, "token0 stays idle");
    }

    function test_strategiesInOnePool_areAccountedSeparately() public {
        vm.prank(alice);
        uint256 other = vault.createStrategy(key, _charter(), bob, "Other", "OTH");
        vault.seed(id, 100e18, 100e18, address(this));
        vm.prank(alice);
        vault.seed(other, 50e18, 50e18, alice);

        // Same range in the same pool: positions stay distinct through the salt.
        vault.harnessRebalance(id, _oneRange(-600, 600));
        vault.harnessRebalance(other, _oneRange(-600, 600));

        uint128 l1 = _managerLiquidity(id, -600, 600);
        uint128 l2 = _managerLiquidity(other, -600, 600);
        assertGt(l2, 0);
        assertApproxEqRel(uint256(l1), uint256(l2) * 2, 1e12);
        (uint256 a0,) = views.totalAmounts(id);
        (uint256 b0,) = views.totalAmounts(other);
        assertApproxEqAbs(a0, 100e18, 10);
        assertApproxEqAbs(b0, 50e18, 10);
    }

    // ---------------------------------------------------------------------
    // Deposit and withdraw with positions
    // ---------------------------------------------------------------------

    function test_deposit_withPositions_addsSameFractionEverywhere() public {
        vault.seed(id, 100e18, 300e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        uint128 liquidityBefore = views.positionsOf(id)[0].liquidity;
        Strategy memory before = views.strategy(id);
        uint256 supply = _shares(id).totalSupply();

        vm.prank(alice);
        (uint256 a0, uint256 a1) = vault.deposit(id, supply / 4, type(uint256).max, type(uint256).max, alice);

        assertApproxEqAbs(a0, 25e18, 1e6);
        assertApproxEqAbs(a1, 75e18, 1e6);
        uint128 liquidityAfter = views.positionsOf(id)[0].liquidity;
        assertApproxEqAbs(uint256(liquidityAfter), uint256(liquidityBefore) * 5 / 4, 1);
        assertEq(_managerLiquidity(id, -600, 600), liquidityAfter);
        Strategy memory s = views.strategy(id);
        assertApproxEqAbs(s.idle1, before.idle1 * 5 / 4, 1);
        _assertClaimsCoverIdle(id);
    }

    function test_roundTrip_neverProfits_afterPriceMove() public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        swap(key, true, -200e18, ZERO_BYTES); // move the pool price away from the reference

        uint256 supply = _shares(id).totalSupply();
        (uint256 own0Before, uint256 own1Before) = views.totalAmounts(id);

        vm.startPrank(alice);
        (uint256 in0, uint256 in1) = vault.deposit(id, supply / 3, type(uint256).max, type(uint256).max, alice);
        (uint256 out0, uint256 out1) = vault.withdraw(id, supply / 3, 0, 0, alice);
        vm.stopPrank();

        assertLe(out0, in0, "token0 profit");
        assertLe(out1, in1, "token1 profit");
        assertApproxEqAbs(out0, in0, 1e6);
        assertApproxEqAbs(out1, in1, 1e6);

        // Existing holders are not diluted by someone passing through.
        (uint256 own0After, uint256 own1After) = views.totalAmounts(id);
        assertGe(own0After, own0Before);
        assertGe(own1After, own1Before);
    }

    function test_fees_accrueToHoldersNotToNewDepositors() public {
        uint256 ownerShares = vault.seed(id, 1_000e18, 1_000e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));

        // Trade back and forth: the price returns close to where it started, fees remain.
        for (uint256 i; i < 5; ++i) {
            swap(key, true, -100e18, ZERO_BYTES);
            swap(key, false, -100e18, ZERO_BYTES);
        }

        // A newcomer passing through collects none of the fees earned before they arrived.
        uint256 supply = _shares(id).totalSupply();
        vm.startPrank(alice);
        (uint256 in0, uint256 in1) = vault.deposit(id, supply, type(uint256).max, type(uint256).max, alice);
        (uint256 out0, uint256 out1) = vault.withdraw(id, supply, 0, 0, alice);
        vm.stopPrank();
        assertLe(out0, in0);
        assertLe(out1, in1);

        // The original holder withdraws more value than was seeded: 10 swaps of 100 at 0.30%.
        (uint256 a0, uint256 a1) = vault.withdraw(id, ownerShares, 0, 0, address(this));
        assertGt(a0 + a1, 2_000e18 + 2.5e18, "fees reached the holder");
        _assertClaimsCoverIdle(id);
    }

    function test_withdraw_reducesPoolManagerLiquidityProRata() public {
        uint256 shares = vault.seed(id, 100e18, 100e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        uint128 before = _managerLiquidity(id, -600, 600);

        vault.withdraw(id, shares / 2, 0, 0, address(this));

        uint128 afterL = _managerLiquidity(id, -600, 600);
        assertEq(views.positionsOf(id)[0].liquidity, afterL);
        assertApproxEqRel(uint256(afterL), uint256(before) / 2, 1e12);
    }

    // ---------------------------------------------------------------------
    // Deposit preview
    // ---------------------------------------------------------------------

    function test_previewDeposit_idleOnly_quotesTheDeposit() public {
        vault.seed(id, 100e18, 300e18, address(this));
        uint256 shares = _shares(id).totalSupply() / 2;

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, shares);

        assertEq(quoted0, 50e18);
        assertEq(quoted1, 150e18);
        _assertDepositTakes(id, shares, quoted0, quoted1);
    }

    function test_previewDeposit_withUncollectedFees_quotesTheDeposit() public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        vault.harnessRebalance(id, _oneRange(-600, 600));
        // Trades move the price and leave fees in the position that nobody has collected:
        // 0.30% of 100 token0 and of 40 token1.
        swap(key, true, -100e18, ZERO_BYTES);
        swap(key, false, -40e18, ZERO_BYTES);
        // A mark sets the performance fee on those fees aside, as the deposit's own would, so
        // that the supply read here is the one the deposit is priced against.
        vault.poke(id);
        uint256 supply = _shares(id).totalSupply();
        uint256 shares = supply / 3;
        (uint256 held0, uint256 held1) = views.totalAmounts(id);

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, shares);

        // A third of the supply costs a third of the holdings plus a third of those fees.
        assertApproxEqRel(quoted0 - held0 * shares / supply, 0.1e18, 1e15, "share of token0 fees");
        assertApproxEqRel(quoted1 - held1 * shares / supply, 0.04e18, 1e15, "share of token1 fees");
        _assertDepositTakes(id, shares, quoted0, quoted1);
    }

    function test_previewDeposit_sameRangeTwice_quotesTheDeposit() public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        // Two of the three ranges are the same one, which the PoolManager holds as a single
        // position: its fees are collected once.
        Range[] memory ranges = new Range[](3);
        ranges[0] = Range(-600, 600, 4_000, 4_000);
        ranges[1] = Range(-600, 600, 3_000, 3_000);
        ranges[2] = Range(-1200, -600, 0, 3_000);
        vault.harnessRebalance(id, ranges);
        swap(key, true, -100e18, ZERO_BYTES);
        uint256 shares = _shares(id).totalSupply() / 3;

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, shares);

        _assertDepositTakes(id, shares, quoted0, quoted1);
    }

    function test_previewDeposit_beforeSeed_reverts() public {
        vm.expectRevert(CharterVaultBase.NotSeeded.selector);
        views.previewDeposit(id, 1e18);
    }

    function test_previewDeposit_zeroShares_reverts() public {
        vault.seed(id, 100e18, 100e18, address(this));
        vm.expectRevert(CharterVaultBase.ZeroShares.selector);
        views.previewDeposit(id, 0);
    }

    function test_previewDeposit_unknownStrategy_reverts() public {
        vm.expectRevert(CharterVaultBase.UnknownStrategy.selector);
        views.previewDeposit(id + 1, 1e18);
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    /// The preview quotes exactly what the deposit then takes, whatever the pool price and size.
    function testFuzz_previewDeposit_quotesTheDeposit(uint256 shareSeed, uint256 swapSeed, bool zeroForOne) public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        Range[] memory ranges = new Range[](2);
        ranges[0] = Range(-600, 600, 7_000, 7_000);
        ranges[1] = Range(-1800, 1800, 3_000, 3_000);
        vault.harnessRebalance(id, ranges);
        swap(key, zeroForOne, -int256(bound(swapSeed, 1e15, 400e18)), ZERO_BYTES);
        uint256 shares = bound(shareSeed, 1, _shares(id).totalSupply() * 10);

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, shares);

        _assertDepositTakes(id, shares, quoted0, quoted1);
    }

    /// A deposit followed by a withdrawal of the same shares never returns more than was paid,
    /// whatever the pool price and whatever the size.
    function testFuzz_roundTrip_neverProfits(uint256 shareSeed, uint256 swapSeed, bool zeroForOne) public {
        vault.seed(id, 1_000e18, 1_000e18, address(this));
        Range[] memory ranges = new Range[](2);
        ranges[0] = Range(-600, 600, 7_000, 7_000);
        ranges[1] = Range(-1800, 1800, 3_000, 3_000);
        vault.harnessRebalance(id, ranges);

        swap(key, zeroForOne, -int256(bound(swapSeed, 1e15, 400e18)), ZERO_BYTES);

        uint256 supply = _shares(id).totalSupply();
        uint256 shares = bound(shareSeed, 1, supply * 10);

        vm.startPrank(alice);
        (uint256 in0, uint256 in1) = vault.deposit(id, shares, type(uint256).max, type(uint256).max, alice);
        (uint256 out0, uint256 out1) = vault.withdraw(id, shares, 0, 0, alice);
        vm.stopPrank();

        assertLe(out0, in0);
        assertLe(out1, in1);
        _assertClaimsCoverIdle(id);
        Position[] memory ps = views.positionsOf(id);
        for (uint256 i; i < ps.length; ++i) {
            assertEq(_managerLiquidity(id, ps[i].tickLower, ps[i].tickUpper), ps[i].liquidity);
        }
    }
}
