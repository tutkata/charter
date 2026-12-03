// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {CharterVaultViews} from "../../src/CharterVaultViews.sol";
import {ReplayOracle} from "../../src/oracles/ReplayOracle.sol";
import {MarketStatus, Range} from "../../src/libraries/CharterTypes.sol";
import {CharterVaultHarness} from "../utils/CharterFixture.sol";
import {MockPolicy} from "../utils/MockPolicy.sol";

/// @title CharterHandler
/// @notice The actions an invariant run draws from: deposits, withdrawals, rebalances, trades,
///         oracle updates, checkpoints and pokes, the passing of time and policy changes, in
///         any order.
/// @dev Rebalances go through the vault harness, which skips the charter checks, so that any
///      valid layout can be reached. Safe mode is entered through the curator's freeze and
///      through the drawdown limit, which a checkpoint or a poke enforces.
contract CharterHandler is CommonBase, StdUtils {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice What the handler acts on.
    struct Setup {
        CharterVaultHarness vault;
        IPoolManager manager;
        PoolSwapTest swapRouter;
        ReplayOracle oracle;
        MockPolicy policy;
        PoolKey key;
        address operator; // the oracle's relayer, and the account that trades
        uint256[] ids; // strategies, all on `key`
        address[] actors; // depositors
        uint256 maxIn0; // largest token0 amount one trade sells
        uint256 maxIn1;
    }

    /// @notice A range that a rebalance handed to the vault for a strategy.
    struct Placement {
        uint256 id;
        int24 tickLower;
        int24 tickUpper;
    }

    /// @dev Ticks either side of the starting tick that the pool price and the reference may reach.
    int24 internal constant PRICE_BAND = 3_000;
    /// @dev How far from the pool tick a range may start, and how wide it may be, in tick spacings.
    int256 internal constant MAX_OFFSET = 30;
    uint256 internal constant MAX_WIDTH = 50;
    uint256 internal constant BPS = 10_000;

    CharterVaultHarness internal immutable vault;
    /// @dev The vault's address, typed as the views it serves through its fallback.
    CharterVaultViews internal immutable views;
    IPoolManager internal immutable manager;
    PoolSwapTest internal immutable swapRouter;
    ReplayOracle internal immutable oracle;
    MockPolicy internal immutable policy;
    address internal immutable operator;
    PoolId internal immutable poolId;
    int24 internal immutable minTick;
    int24 internal immutable maxTick;
    uint256 internal immutable maxIn0;
    uint256 internal immutable maxIn1;

    PoolKey internal key;
    uint256[] internal ids;
    address[] internal actors;
    Placement[] internal placements;

    /// @notice Deposits that went through after `previewDeposit` reverted or quoted other amounts.
    uint256 public previewMismatches;
    /// @notice Rebalances into valid ranges that reverted during the run.
    uint256 public rebalanceReverts;
    /// @notice Revert data of the latest failed rebalance, for the failure report.
    bytes public lastRebalanceRevert;
    /// @notice Withdrawals that reverted during the run. The exit guarantee says this stays 0.
    uint256 public withdrawReverts;
    /// @notice Revert data of the latest failed withdrawal, for the failure report.
    bytes public lastWithdrawRevert;
    /// @notice Checkpoints that reverted although the epoch had run out and the reference was fresh.
    uint256 public checkpointReverts;
    /// @notice Revert data of the latest failed checkpoint, for the failure report.
    bytes public lastCheckpointRevert;
    /// @notice Pokes that reverted although the reference was fresh.
    uint256 public pokeReverts;
    /// @notice Revert data of the latest failed poke, for the failure report.
    bytes public lastPokeRevert;

    constructor(Setup memory setup) {
        vault = setup.vault;
        views = CharterVaultViews(address(setup.vault));
        manager = setup.manager;
        swapRouter = setup.swapRouter;
        oracle = setup.oracle;
        policy = setup.policy;
        operator = setup.operator;
        key = setup.key;
        poolId = setup.key.toId();
        ids = setup.ids;
        actors = setup.actors;
        maxIn0 = setup.maxIn0;
        maxIn1 = setup.maxIn1;

        int24 start = _cell(_poolTick());
        minTick = start - PRICE_BAND;
        maxTick = start + PRICE_BAND;
    }

    // ---------------------------------------------------------------------
    // Depositors
    // ---------------------------------------------------------------------

    /// @notice An actor asks for a quote, then mints up to half of a strategy's supply.
    function deposit(uint256 actorSeed, uint256 idSeed, uint256 sharesSeed) external {
        address actor = _actor(actorSeed);
        uint256 id = _id(idSeed);
        uint256 shares = bound(sharesSeed, 1, views.strategy(id).shares.totalSupply() / 2);
        (bool quoted, uint256 quoted0, uint256 quoted1) = _quote(id, shares);
        vm.prank(actor);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, shares, type(uint256).max, type(uint256).max, actor);
        if (!quoted || paid0 != quoted0 || paid1 != quoted1) ++previewMismatches;
    }

    /// @notice An actor redeems part or all of a holding. A revert here is recorded, not hidden.
    function withdraw(uint256 actorSeed, uint256 idSeed, uint256 sharesSeed) external {
        address actor = _actor(actorSeed);
        uint256 id = _id(idSeed);
        uint256 balance = views.strategy(id).shares.balanceOf(actor);
        if (balance == 0) return;
        uint256 shares = bound(sharesSeed, 1, balance);
        vm.prank(actor);
        try vault.withdraw(id, shares, 0, 0, actor) {}
        catch (bytes memory reason) {
            ++withdrawReverts;
            lastWithdrawRevert = reason;
        }
    }

    /// @notice One time in four, a strategy's curator freezes it into safe mode for the rest
    ///         of the run. Deposits stop; exits must not.
    function freeze(uint256 idSeed, uint256 chance) external {
        if (chance % 4 != 0) return;
        uint256 id = _id(idSeed);
        vm.prank(views.strategy(id).curator);
        vault.freeze(id);
    }

    // ---------------------------------------------------------------------
    // Rebalances
    // ---------------------------------------------------------------------

    /// @notice Re-place a strategy into zero to four ranges near the pool tick, with random
    ///         budgets. Zero ranges pulls the whole strategy back to idle.
    function rebalance(uint256 idSeed, uint256 seed) external {
        uint256 count = seed % (views.MAX_RANGES() + 1);
        Range[] memory ranges = new Range[](count);
        for (uint256 i; i < count; ++i) {
            ranges[i] = _range(_derive(seed, i, 0), _derive(seed, i, 1));
            ranges[i].share0Bps = uint16(bound(_derive(seed, i, 2), 0, BPS / count));
            ranges[i].share1Bps = uint16(bound(_derive(seed, i, 3), 0, BPS / count));
        }
        _rebalance(_id(idSeed), ranges);
    }

    /// @notice Re-place a strategy's whole inventory into one range near the pool tick.
    function placeAll(uint256 idSeed, uint256 offsetSeed, uint256 widthSeed) external {
        Range[] memory ranges = new Range[](1);
        ranges[0] = _range(offsetSeed, widthSeed);
        ranges[0].share0Bps = uint16(BPS);
        ranges[0].share1Bps = uint16(BPS);
        _rebalance(_id(idSeed), ranges);
    }

    // ---------------------------------------------------------------------
    // Track record
    // ---------------------------------------------------------------------

    /// @notice Let a strategy's epoch run out if it has not, post a fresh reference and close
    ///         the epoch. With all that in place a checkpoint has no reason to revert.
    function checkpoint(uint256 idSeed, uint256 tickSeed) external {
        uint256 id = _id(idSeed);
        uint256 end = uint256(views.strategy(id).epochStart) + views.charterOf(id).epochLength;
        if (block.timestamp < end) vm.warp(end);
        _postOpenReference(tickSeed);
        try vault.checkpoint(id) {}
        catch (bytes memory reason) {
            ++checkpointReverts;
            lastCheckpointRevert = reason;
        }
    }

    /// @notice Post a fresh reference and test a strategy's drawdown limit on live values.
    function poke(uint256 idSeed, uint256 tickSeed) external {
        uint256 id = _id(idSeed);
        _postOpenReference(tickSeed);
        try vault.poke(id) {}
        catch (bytes memory reason) {
            ++pokeReverts;
            lastPokeRevert = reason;
        }
    }

    // ---------------------------------------------------------------------
    // Market
    // ---------------------------------------------------------------------

    /// @notice Sell one token into the pool, stopping at the edge of the price band.
    function swap(uint256 amountSeed, bool zeroForOne) external {
        SwapParams memory params = SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(bound(amountSeed, 1, zeroForOne ? maxIn0 : maxIn1)),
            sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(zeroForOne ? minTick : maxTick)
        });
        vm.prank(operator);
        swapRouter.swap(key, params, PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "");
    }

    /// @notice Post a new reference price inside the band, with any market status.
    function postReference(uint256 tickSeed, uint256 statusSeed) external {
        int24 tick = int24(bound(int256(tickSeed), minTick, maxTick));
        vm.prank(operator);
        oracle.post(poolId, TickMath.getSqrtPriceAtTick(tick), _status(statusSeed));
    }

    /// @notice Change the market status and keep the last price.
    function setStatus(uint256 statusSeed) external {
        vm.prank(operator);
        oracle.setStatus(poolId, _status(statusSeed));
    }

    /// @notice Let up to three hours pass, long enough for an open-market reference to go stale.
    function warp(uint256 secondsSeed) external {
        vm.warp(block.timestamp + bound(secondsSeed, 1, 3 hours));
    }

    /// @notice Change the pool's swap fee, and one time in four halt swaps.
    function setPolicy(uint256 feeSeed, uint256 haltSeed) external {
        policy.set(uint24(bound(feeSeed, 0, 100_000)), haltSeed % 4 == 0);
    }

    // ---------------------------------------------------------------------
    // Views for the invariants
    // ---------------------------------------------------------------------

    /// @notice Number of ranges handed to the vault so far, across all strategies.
    function placementCount() external view returns (uint256) {
        return placements.length;
    }

    /// @notice The `index`-th range handed to the vault.
    function placement(uint256 index) external view returns (Placement memory) {
        return placements[index];
    }

    // ---------------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------------

    /// @dev A reference inside the price band, from an open market and fresh as of now.
    function _postOpenReference(uint256 tickSeed) internal {
        int24 tick = int24(bound(int256(tickSeed), minTick, maxTick));
        vm.prank(operator);
        oracle.post(poolId, TickMath.getSqrtPriceAtTick(tick), MarketStatus.Open);
    }

    /// @dev A preview that reverts is reported, not thrown: whether that is a fault depends on
    ///      the deposit that follows going through.
    function _quote(uint256 id, uint256 shares) internal view returns (bool quoted, uint256 amount0, uint256 amount1) {
        try views.previewDeposit(id, shares) returns (uint256 quoted0, uint256 quoted1) {
            return (true, quoted0, quoted1);
        } catch {
            return (false, 0, 0);
        }
    }

    /// @dev Every range the handler builds is valid, so a revert here is recorded as a fault.
    function _rebalance(uint256 id, Range[] memory ranges) internal {
        try vault.harnessRebalance(id, ranges) {
            for (uint256 i; i < ranges.length; ++i) {
                placements.push(Placement(id, ranges[i].tickLower, ranges[i].tickUpper));
            }
        } catch (bytes memory reason) {
            ++rebalanceReverts;
            lastRebalanceRevert = reason;
        }
    }

    /// @dev A tick-aligned range near the pool tick, with no budget yet.
    function _range(uint256 offsetSeed, uint256 widthSeed) internal view returns (Range memory r) {
        int24 spacing = key.tickSpacing;
        r.tickLower = _cell(_poolTick()) + int24(bound(int256(offsetSeed), -MAX_OFFSET, MAX_OFFSET)) * spacing;
        r.tickUpper = r.tickLower + int24(uint24(bound(widthSeed, 1, MAX_WIDTH))) * spacing;
    }

    function _poolTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(poolId);
    }

    /// @dev The lower edge of the tick-spacing cell that holds `tick`.
    function _cell(int24 tick) internal view returns (int24 cell) {
        int24 spacing = key.tickSpacing;
        cell = tick / spacing * spacing;
        if (cell > tick) cell -= spacing; // division truncates towards zero
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _id(uint256 seed) internal view returns (uint256) {
        return ids[seed % ids.length];
    }

    /// @dev Unknown and Closed one time in four each, Open otherwise.
    function _status(uint256 seed) internal pure returns (MarketStatus) {
        uint256 pick = seed % 4;
        if (pick == 0) return MarketStatus.Unknown;
        if (pick == 1) return MarketStatus.Closed;
        return MarketStatus.Open;
    }

    function _derive(uint256 seed, uint256 index, uint256 field) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, index, field)));
    }
}
