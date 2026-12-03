// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CharterVault} from "../src/CharterVault.sol";
import {PoolConfig} from "../src/interfaces/ICharterHook.sol";
import {MarketStatus, Position, Range, Strategy} from "../src/libraries/CharterTypes.sol";
import {CharterFixture, PoolSetup} from "./utils/CharterFixture.sol";

/// @notice Vault behaviour that depends on the pool's shape: the quote token's decimals, which
///         token is the quote, and a price away from 1. Each contract at the end of this file
///         runs every test here against one shape.
/// @dev Amounts are written as whole quote tokens of value at the pool's starting price, so the
///      expected numbers are the same for every shape. They are worked out by hand from the
///      shape's stated price, never with CharterMath.
abstract contract CharterVaultShapeTest is CharterFixture {
    uint256 internal constant CAPACITY = 1_000_000; // whole quote tokens, the same in every shape

    uint256 internal id;

    function setUp() public override {
        super.setUp();
        id = _createStrategy();
    }

    /// @dev Raw amount of the base token worth `value` whole quote tokens at the starting price.
    function _base(uint256 value) internal pure virtual returns (uint256);

    // ---------------------------------------------------------------------
    // Pool configuration
    // ---------------------------------------------------------------------

    function test_pool_recordsQuoteSideAndDecimals() public view {
        PoolSetup memory setup = _poolSetup();
        PoolConfig memory cfg = hook.poolConfig(poolId);
        assertEq(cfg.quoteIsToken0, setup.quoteIsToken0);
        assertEq(cfg.quoteDecimals, setup.quoteIsToken0 ? setup.decimals0 : setup.decimals1);
        assertEq(views.capacityOf(id), CAPACITY * _quoteUnit());
    }

    // ---------------------------------------------------------------------
    // Seed
    // ---------------------------------------------------------------------

    function test_seed_mintsSharesAtReferenceValue() public {
        // Base worth 400 and 600 of quote are 1,000 quote tokens of value, so 1,000 shares.
        (uint256 amount0, uint256 amount1) = _amounts(400, 600);
        uint256 shares = vault.seed(id, amount0, amount1, alice);

        uint256 supply = _shares(id).totalSupply();
        assertEq(shares, supply - views.lockedShares(id));
        assertLe(supply, 1_000e18, "minted above value");
        assertApproxEqAbs(supply, 1_000e18, 1e18 / _quoteUnit(), "one quote unit of rounding at most");

        uint256 nav = views.navOf(id);
        assertLe(nav, 1_000 * _quoteUnit(), "marked above value");
        assertApproxEqAbs(nav, 1_000 * _quoteUnit(), 1);
        _assertClaimsCoverIdle(id);
    }

    function test_seed_worthLessThanOneQuoteUnit_reverts() public {
        // Base worth half of the smallest quote unit is valued at nothing.
        (uint256 amount0, uint256 amount1) = _baseOnly(_base(1) / (2 * _quoteUnit()));
        vm.expectRevert(CharterVault.DepositTooSmall.selector);
        vault.seed(id, amount0, amount1, address(this));
    }

    function test_seed_atCapacity_succeeds() public {
        (uint256 amount0, uint256 amount1) = _amounts(400_000, 600_000);
        vault.seed(id, amount0, amount1, address(this));
        assertApproxEqAbs(views.navOf(id), CAPACITY * _quoteUnit(), 1);
    }

    function test_seed_oneQuoteTokenOverCapacity_reverts() public {
        (uint256 amount0, uint256 amount1) = _amounts(400_000, 600_001);
        vm.expectRevert(CharterVault.CapacityExceeded.selector);
        vault.seed(id, amount0, amount1, address(this));
    }

    // ---------------------------------------------------------------------
    // Deposit and withdraw, idle only
    // ---------------------------------------------------------------------

    function test_deposit_idleOnly_isProRata() public {
        (uint256 seed0, uint256 seed1) = _amounts(400, 600);
        vault.seed(id, seed0, seed1, address(this));
        uint256 supply = _shares(id).totalSupply();
        uint256 shares = supply / 2;

        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, shares, type(uint256).max, type(uint256).max, alice);

        // Half the supply costs half of each idle balance, rounded against the depositor.
        assertApproxEqAbs(paid0, seed0 / 2, 1);
        assertApproxEqAbs(paid1, seed1 / 2, 1);
        assertGe(paid0 * supply, seed0 * shares, "token0 rounded for the depositor");
        assertGe(paid1 * supply, seed1 * shares, "token1 rounded for the depositor");
        assertEq(_shares(id).balanceOf(alice), shares);
        _assertClaimsCoverIdle(id);
    }

    function test_withdraw_idleOnly_returnsAllButTheLockedShare() public {
        (uint256 seed0, uint256 seed1) = _amounts(400, 600);
        uint256 shares = vault.seed(id, seed0, seed1, address(this));
        uint256 supply = _shares(id).totalSupply();
        uint256 before0 = _balance(currency0, bob);
        uint256 before1 = _balance(currency1, bob);

        (uint256 out0, uint256 out1) = vault.withdraw(id, shares, 0, 0, bob);

        // What stays behind is the locked minimum shares' portion, plus rounding.
        uint256 locked = views.lockedShares(id);
        assertLe(out0, seed0);
        assertLe(out1, seed1);
        assertApproxEqAbs(out0, seed0, seed0 * locked / supply + 1);
        assertApproxEqAbs(out1, seed1, seed1 * locked / supply + 1);
        assertEq(_balance(currency0, bob) - before0, out0);
        assertEq(_balance(currency1, bob) - before1, out1);
        _assertClaimsCoverIdle(id);
    }

    // ---------------------------------------------------------------------
    // Rebalance primitive
    // ---------------------------------------------------------------------

    function test_rebalance_placesLiquidityAroundReference() public {
        (uint256 seed0, uint256 seed1) = _amounts(500, 500);
        vault.seed(id, seed0, seed1, address(this));
        uint256 navBefore = views.navOf(id);

        Range memory r = _placeAround(600);

        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 1);
        assertGt(ps[0].liquidity, 0);
        assertEq(_managerLiquidity(id, r.tickLower, r.tickUpper), ps[0].liquidity);

        // The range spans the price, so it takes some of both tokens. Nothing was swapped:
        // every token is still held, less a unit of rounding.
        Strategy memory s = views.strategy(id);
        assertLt(s.idle0, seed0, "token0 deployed");
        assertLt(s.idle1, seed1, "token1 deployed");
        (uint256 total0, uint256 total1) = views.totalAmounts(id);
        assertLe(total0, seed0);
        assertLe(total1, seed1);
        assertApproxEqAbs(total0, seed0, 2, "token0 conserved");
        assertApproxEqAbs(total1, seed1, 2, "token1 conserved");

        // The pool sits at the reference, so placing liquidity does not move the mark.
        assertApproxEqAbs(views.navOf(id), navBefore, 2);
        _assertClaimsCoverIdle(id);
    }

    // ---------------------------------------------------------------------
    // Valuation
    // ---------------------------------------------------------------------

    function test_nav_ignoresThePoolPrice() public {
        (uint256 amount0, uint256 amount1) = _amounts(1_000, 1_000);
        vault.seed(id, amount0, amount1, address(this));
        _placeAround(600);
        uint256 navBefore = views.navOf(id);
        (uint256 held0Before,) = views.totalAmounts(id);

        swap(key, true, -int256(_token0(200)), ZERO_BYTES);

        (uint256 held0After,) = views.totalAmounts(id);
        assertGt(held0After, held0Before, "the trade moved the pool");
        // Positions are marked as if the pool sat at the reference, and fees not yet
        // collected are left out, so pushing the pool price changes nothing.
        assertEq(views.navOf(id), navBefore);
    }

    function test_nav_followsTheReference_inTheQuoteToken() public {
        (uint256 amount0, uint256 amount1) = _amounts(400, 600);
        vault.seed(id, amount0, amount1, address(this));

        // Doubling the sqrt price makes token0 worth four times as much token1. With token1 as
        // quote the base is now worth 1,600; with token0 as quote it is worth 100.
        PoolSetup memory setup = _poolSetup();
        oracle.post(poolId, setup.sqrtPriceX96 * 2, MarketStatus.Open);

        uint256 expected = (setup.quoteIsToken0 ? 700 : 2_200) * _quoteUnit();
        assertApproxEqAbs(views.navOf(id), expected, 1);
    }

    // ---------------------------------------------------------------------
    // Deposit with positions
    // ---------------------------------------------------------------------

    function test_deposit_underCapacity_succeeds() public {
        uint256 supply = _seedAndPlace(400_000, 400_000);

        // 800,000 of value against a cap of 1,000,000: an eighth more fits.
        vm.prank(alice);
        vault.deposit(id, supply / 8, type(uint256).max, type(uint256).max, alice);

        assertApproxEqRel(views.navOf(id), 900_000 * _quoteUnit(), 1e12);
    }

    function test_deposit_overCapacity_reverts() public {
        uint256 supply = _seedAndPlace(400_000, 400_000);

        // Half as much again would be 1,200,000.
        vm.prank(alice);
        vm.expectRevert(CharterVault.CapacityExceeded.selector);
        vault.deposit(id, supply / 2, type(uint256).max, type(uint256).max, alice);
    }

    function test_deposit_withPositions_addsSameFractionEverywhere() public {
        uint256 supply = _seedAndPlace(1_000, 3_000);
        Position memory placed = views.positionsOf(id)[0];
        Strategy memory before = views.strategy(id);
        (uint256 held0, uint256 held1) = views.totalAmounts(id);
        uint256 shares = supply / 4;

        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, shares, type(uint256).max, type(uint256).max, alice);

        // A quarter more shares: a quarter more of the position and of each idle balance.
        uint128 liquidityAfter = views.positionsOf(id)[0].liquidity;
        assertApproxEqAbs(uint256(liquidityAfter), uint256(placed.liquidity) * 5 / 4, 1);
        assertEq(_managerLiquidity(id, placed.tickLower, placed.tickUpper), liquidityAfter);
        Strategy memory s = views.strategy(id);
        assertApproxEqAbs(s.idle0, before.idle0 * 5 / 4, 1);
        assertApproxEqAbs(s.idle1, before.idle1 * 5 / 4, 1);

        // The depositor pays a quarter of what the strategy held, never less.
        assertGe(paid0 * supply, held0 * shares, "token0 rounded for the depositor");
        assertGe(paid1 * supply, held1 * shares, "token1 rounded for the depositor");
        assertApproxEqRel(paid0, held0 / 4, 1e10);
        assertApproxEqRel(paid1, held1 / 4, 1e10);
        _assertClaimsCoverIdle(id);
    }

    function test_fees_accrueToHoldersNotToNewDepositors() public {
        (uint256 amount0, uint256 amount1) = _amounts(1_000, 1_000);
        uint256 ownerShares = vault.seed(id, amount0, amount1, address(this));
        _placeAround(600);

        // Trade 100 of value each way, five times: the price ends close to where it began
        // and the fees remain.
        for (uint256 i; i < 5; ++i) {
            swap(key, true, -int256(_token0(100)), ZERO_BYTES);
            swap(key, false, -int256(_token1(100)), ZERO_BYTES);
        }

        // A newcomer passing through collects none of the fees earned before they arrived.
        uint256 supply = _shares(id).totalSupply();
        vm.startPrank(alice);
        (uint256 in0, uint256 in1) = vault.deposit(id, supply, type(uint256).max, type(uint256).max, alice);
        (uint256 out0, uint256 out1) = vault.withdraw(id, supply, 0, 0, alice);
        vm.stopPrank();
        assertLe(out0, in0);
        assertLe(out1, in1);

        // The original holder leaves with more than the 2,000 seeded: ten trades of 100 at
        // 0.30% earn 3.
        (uint256 a0, uint256 a1) = vault.withdraw(id, ownerShares, 0, 0, address(this));
        assertGt(_valueAtStart(a0, a1), 2_000 * _quoteUnit() + 25 * _quoteUnit() / 10, "fees reached the holder");
        _assertClaimsCoverIdle(id);
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    /// A deposit followed by a withdrawal of the same shares never returns more than was paid,
    /// whatever the pool price and whatever the size.
    function testFuzz_roundTrip_neverProfits(uint256 shareSeed, uint256 swapSeed, bool zeroForOne) public {
        _seedTwoRangesAndTrade(swapSeed, zeroForOne);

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

    /// The preview quotes exactly what the deposit then takes, whatever the pool price and size.
    function testFuzz_previewDeposit_quotesTheDeposit(uint256 shareSeed, uint256 swapSeed, bool zeroForOne) public {
        _seedTwoRangesAndTrade(swapSeed, zeroForOne);
        uint256 shares = bound(shareSeed, 1, _shares(id).totalSupply() * 10);

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, shares);

        _assertDepositTakes(id, shares, quoted0, quoted1);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev Seed 2,000 of value into two ranges around the reference, then sell up to 40% of one
    ///      side's inventory, which moves the pool price off the reference and leaves fees.
    function _seedTwoRangesAndTrade(uint256 swapSeed, bool zeroForOne) internal {
        (uint256 amount0, uint256 amount1) = _amounts(1_000, 1_000);
        vault.seed(id, amount0, amount1, address(this));
        Range[] memory ranges = new Range[](2);
        ranges[0] = _rangeAround(600, 7_000, 7_000);
        ranges[1] = _rangeAround(1_800, 3_000, 3_000);
        vault.harnessRebalance(id, ranges);

        uint256 inventory = zeroForOne ? amount0 : amount1;
        swap(key, zeroForOne, -int256(bound(swapSeed, inventory / 1_000_000, inventory * 2 / 5)), ZERO_BYTES);
    }

    /// @dev Raw amounts, in pool order, of base worth `baseValue` and of `quoteValue` quote tokens.
    function _amounts(uint256 baseValue, uint256 quoteValue) internal pure returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = _baseOnly(_base(baseValue));
        if (_poolSetup().quoteIsToken0) amount0 = quoteValue * _quoteUnit();
        else amount1 = quoteValue * _quoteUnit();
    }

    /// @dev A raw base amount in pool order, with no quote.
    function _baseOnly(uint256 base) internal pure returns (uint256 amount0, uint256 amount1) {
        if (_poolSetup().quoteIsToken0) amount1 = base;
        else amount0 = base;
    }

    /// @dev Raw amount of token0 worth `value` whole quote tokens at the starting price.
    function _token0(uint256 value) internal pure returns (uint256) {
        return _poolSetup().quoteIsToken0 ? value * _quoteUnit() : _base(value);
    }

    /// @dev Raw amount of token1 worth `value` whole quote tokens at the starting price.
    function _token1(uint256 value) internal pure returns (uint256) {
        return _poolSetup().quoteIsToken0 ? _base(value) : value * _quoteUnit();
    }

    /// @dev Value of raw amounts in raw quote units at the starting price.
    function _valueAtStart(uint256 amount0, uint256 amount1) internal pure returns (uint256) {
        if (_poolSetup().quoteIsToken0) return amount0 + amount1 * _quoteUnit() / _base(1);
        return amount1 + amount0 * _quoteUnit() / _base(1);
    }

    /// @dev A range reaching `halfWidth` ticks either side of the tick-spacing cell that holds
    ///      the reference tick, so it always spans the reference price.
    function _rangeAround(int24 halfWidth, uint16 share0Bps, uint16 share1Bps) internal view returns (Range memory) {
        int24 tick = oracle.getReference(poolId).tick;
        int24 cell = tick / TICK_SPACING * TICK_SPACING;
        if (cell > tick) cell -= TICK_SPACING; // division truncates towards zero
        return Range(cell - halfWidth, cell + TICK_SPACING + halfWidth, share0Bps, share1Bps);
    }

    /// @dev Put the whole strategy into one range around the reference.
    function _placeAround(int24 halfWidth) internal returns (Range memory r) {
        r = _rangeAround(halfWidth, 10_000, 10_000);
        vault.harnessRebalance(id, _oneRange(r.tickLower, r.tickUpper));
    }

    /// @dev Seed with base worth `baseValue` and `quoteValue` quote tokens, then place it all.
    function _seedAndPlace(uint256 baseValue, uint256 quoteValue) internal returns (uint256 supply) {
        (uint256 amount0, uint256 amount1) = _amounts(baseValue, quoteValue);
        vault.seed(id, amount0, amount1, address(this));
        _placeAround(600);
        supply = _shares(id).totalSupply();
    }
}

/// @notice A stock at 100 USDC: 18-decimal base as token0, 6-decimal quote as token1.
contract CharterVaultUsdcQuoteToken1Test is CharterVaultShapeTest {
    function _poolSetup() internal pure override returns (PoolSetup memory) {
        return PoolSetup({
            decimals0: 18,
            decimals1: 6,
            quoteIsToken0: false,
            // token1 per token0 in raw units is 100e6 / 1e18 = 1e-10, so sqrt price = 2^96 / 1e5, rounded down
            sqrtPriceX96: 792281625142643375935439,
            baseCapacity: 1_000_000e6
        });
    }

    function _base(uint256 value) internal pure override returns (uint256) {
        return value * 1e18 / 100;
    }
}

/// @notice A stock at 100 USDC: 6-decimal quote as token0, 18-decimal base as token1.
contract CharterVaultUsdcQuoteToken0Test is CharterVaultShapeTest {
    function _poolSetup() internal pure override returns (PoolSetup memory) {
        return PoolSetup({
            decimals0: 6,
            decimals1: 18,
            quoteIsToken0: true,
            // token1 per token0 in raw units is 1e18 / 100e6 = 1e10, so sqrt price = 1e5 * 2^96
            sqrtPriceX96: 7922816251426433759354395033600000,
            baseCapacity: 1_000_000e6
        });
    }

    function _base(uint256 value) internal pure override returns (uint256) {
        return value * 1e18 / 100;
    }
}

/// @notice Two 18-decimal tokens with the quote as token0 and a base worth a quarter of it.
contract CharterVaultCheapBaseQuoteToken0Test is CharterVaultShapeTest {
    function _poolSetup() internal pure override returns (PoolSetup memory) {
        return PoolSetup({
            decimals0: 18,
            decimals1: 18,
            quoteIsToken0: true,
            sqrtPriceX96: SQRT_PRICE_4_1, // four token1 per token0
            baseCapacity: 1_000_000e18
        });
    }

    function _base(uint256 value) internal pure override returns (uint256) {
        return value * 4e18;
    }
}
