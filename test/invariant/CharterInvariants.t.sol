// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";

import {CharterVault} from "../../src/CharterVault.sol";
import {Position, Strategy} from "../../src/libraries/CharterTypes.sol";
import {CharterFixture, PoolSetup} from "../utils/CharterFixture.sol";
import {CharterHandler} from "./CharterHandler.sol";

/// @notice Properties that must hold after any sequence of deposits, withdrawals, rebalances,
///         trades, oracle updates, checkpoints, pokes and policy changes, across two strategies
///         sharing one pool.
/// @dev Each contract at the end of this file runs the invariants against one pool shape.
abstract contract CharterInvariants is CharterFixture {
    using CurrencyLibrary for Currency;

    CharterHandler internal handler;
    uint256[] internal ids;
    address[] internal actors;
    /// @dev Everyone who can come to hold shares: the depositors, and the curator and the
    ///      protocol's treasury, who are paid performance fees in shares.
    address[] internal holders;

    function setUp() public override {
        super.setUp();
        address carol = makeAddr("carol");
        _fund(carol);
        actors = [alice, bob, carol];
        holders = [alice, bob, carol, curator, treasury];

        // Two strategies with different token mixes. Their creator makes each first deposit,
        // for a different depositor.
        (uint256 amount0, uint256 amount1) = _seedAmounts();
        ids = [_createStrategy(), _createStrategy()];
        vault.seed(ids[0], amount0, amount1, alice);
        vault.seed(ids[1], amount0 / 2, amount1, bob);

        handler = new CharterHandler(
            CharterHandler.Setup({
                vault: vault,
                manager: manager,
                swapRouter: swapRouter,
                oracle: oracle,
                policy: policy,
                key: key,
                operator: address(this),
                ids: ids,
                actors: actors,
                maxIn0: amount0 * 2,
                maxIn1: amount1 * 2
            })
        );

        // Start with liquidity in the pool, so trades and the liquidity check bite from the
        // first call: the first strategy goes into one range ten tick spacings either side.
        handler.placeAll(0, uint256(int256(-10)), 20);
        assertEq(views.positionsOf(ids[0]).length, 1, "starting position");

        targetContract(address(handler));
    }

    /// @dev Raw amounts the first strategy is seeded with, of roughly equal value.
    function _seedAmounts() internal pure virtual returns (uint256 amount0, uint256 amount1);

    /// The liquidity the vault records for a range is exactly what the PoolManager holds for it,
    /// and a range a strategy has left holds none.
    function invariant_storedLiquidityEqualsPoolManagers() public view {
        uint256 count = handler.placementCount();
        for (uint256 i; i < count; ++i) {
            CharterHandler.Placement memory p = handler.placement(i);
            assertEq(
                _managerLiquidity(p.id, p.tickLower, p.tickUpper),
                _storedLiquidity(p.id, p.tickLower, p.tickUpper),
                "PoolManager and vault disagree on a range"
            );
        }
    }

    /// The vault's claims in the PoolManager cover the idle balances of all strategies together.
    function invariant_claimsCoverIdleBalances() public view {
        uint256 idle0;
        uint256 idle1;
        for (uint256 i; i < ids.length; ++i) {
            Strategy memory s = views.strategy(ids[i]);
            idle0 += s.idle0;
            idle1 += s.idle1;
        }
        assertGe(manager.balanceOf(address(vault), currency0.toId()), idle0, "claims0 < idle0");
        assertGe(manager.balanceOf(address(vault), currency1.toId()), idle1, "claims1 < idle1");
    }

    /// A rebalance into valid ranges goes through, wherever the pool price sits.
    function invariant_validRebalanceNeverReverts() public view {
        assertEq(handler.lastRebalanceRevert(), "", "revert data of a rebalance that failed during the run");
        assertEq(handler.rebalanceReverts(), 0, "a rebalance reverted during the run");
    }

    /// A deposit takes exactly what `previewDeposit` quoted for it in the same state.
    function invariant_previewQuotesTheDeposit() public view {
        assertEq(handler.previewMismatches(), 0, "a deposit took something other than its quote");
    }

    /// Every holder can redeem everything they hold, whatever the oracle, the policy and the
    /// pool price are doing. The exits are simulated and rolled back.
    function invariant_everyHolderCanExit() public {
        assertEq(handler.lastWithdrawRevert(), "", "revert data of a withdrawal that failed during the run");
        assertEq(handler.withdrawReverts(), 0, "a withdrawal reverted during the run");

        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 j; j < holders.length; ++j) {
                uint256 balance = _shares(ids[i]).balanceOf(holders[j]);
                if (balance == 0) continue;
                vm.prank(holders[j]);
                vault.withdraw(ids[i], balance, 0, 0, holders[j]);
            }
        }
        vm.revertToState(snapshot);
    }

    /// Given a fresh reference, a checkpoint goes through once the epoch has run out, and a
    /// poke goes through at any time.
    function invariant_marksGoThroughOnAFreshReference() public view {
        assertEq(handler.lastCheckpointRevert(), "", "revert data of a checkpoint that failed during the run");
        assertEq(handler.checkpointReverts(), 0, "a checkpoint reverted during the run");
        assertEq(handler.lastPokeRevert(), "", "revert data of a poke that failed during the run");
        assertEq(handler.pokeReverts(), 0, "a poke reverted during the run");
    }

    /// The record stays coherent: the index never sits above its own peak, the high-water
    /// mark never rises above the peak or above the level the fee escrow is set aside up to,
    /// the escrow is shares the vault holds, and the tier stays within the pool's schedule.
    /// The high-water mark is per share with the escrow in the supply, so it is restated
    /// whenever escrow is minted or burned and has no floor of its own.
    function invariant_recordStaysCoherent() public view {
        for (uint256 i; i < ids.length; ++i) {
            Strategy memory s = views.strategy(ids[i]);
            assertLe(s.excessIndex, s.peakIndex, "index above its peak");
            assertLe(s.highWaterMark, s.peakIndex, "high-water mark above the peak");
            assertLe(s.highWaterMark, s.accrualMark, "high-water mark above the accrual mark");
            assertLe(s.feeEscrow, _shares(ids[i]).balanceOf(address(vault)), "escrow the vault does not hold");
            assertLe(s.tier, hook.poolConfig(poolId).maxTier, "tier above the pool's highest");
        }
    }

    /// @dev Liquidity the vault records for a strategy in one range. A rebalance may name the
    ///      same range twice, which the PoolManager holds as a single position.
    function _storedLiquidity(uint256 id, int24 lower, int24 upper) internal view returns (uint256 liquidity) {
        Position[] memory ps = views.positionsOf(id);
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].tickLower == lower && ps[i].tickUpper == upper) liquidity += ps[i].liquidity;
        }
    }
}

/// @notice The fixture's default pool: two 18-decimal tokens at price 1, token1 as quote.
contract CharterInvariantDefaultPoolTest is CharterInvariants {
    function _seedAmounts() internal pure override returns (uint256, uint256) {
        return (1_000e18, 1_000e18);
    }
}

/// @notice A stock at 100 USDC: 6-decimal quote as token0, 18-decimal base as token1. This
///         pool also makes a gain outlast four closes before its fee is paid, so the record's
///         invariants run with the fee wait on one shape and without it on the other.
contract CharterInvariantUsdcPoolTest is CharterInvariants {
    function _feeWaitEpochs() internal pure override returns (uint8) {
        return 4;
    }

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

    function _seedAmounts() internal pure override returns (uint256, uint256) {
        return (1_000e6, 10e18);
    }
}
