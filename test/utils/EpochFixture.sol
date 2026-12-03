// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import {CharterEpochs} from "../../src/libraries/CharterEpochs.sol";
import {
    Charter, Directive, MarketStatus, Position, Range, Record, Strategy
} from "../../src/libraries/CharterTypes.sol";
import {CharterFixture} from "./CharterFixture.sol";

/// @notice What the epoch tests share: exact gains and costs, the passing of an epoch, and the
///         record a checkpoint emits.
/// @dev A strategy gains only through fees and loses only through bounties and price moves.
///      To test the arithmetic against round numbers, gains are made by donating quote tokens
///      to the pool, which the strategy earns as fees, and costs by running directives that
///      pay the charter's bounty. Both can be set to the unit.
abstract contract EpochFixture is CharterFixture {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    // `makeAddr("curator")`, which the fixture uses, is the address of this key.
    uint256 internal constant CURATOR_KEY = uint256(keccak256("curator"));
    uint256 internal constant ONE = 1e18;
    uint256 internal constant BPS = 10_000;
    /// @dev The fixture charter's epoch length.
    uint256 internal constant EPOCH = 1 days;

    address internal executor = makeAddr("executor");

    /// @dev An epoch's close, as the vault emitted it.
    struct Closed {
        uint32 epoch;
        uint256 excess;
        Record record;
    }

    function setUp() public virtual override {
        super.setUp();
        assertEq(vm.addr(CURATOR_KEY), curator, "fixture curator key");
        MockERC20(Currency.unwrap(currency0)).approve(address(donateRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(donateRouter), type(uint256).max);
    }

    /// @dev A strategy on `k` under `c`, with a first deposit from the test contract.
    function _seeded(PoolKey memory k, Charter memory c, uint256 amount0, uint256 amount1)
        internal
        returns (uint256 id)
    {
        id = vault.createStrategy(k, c, curator, "Charter Strategy", "CHS");
        vault.seed(id, amount0, amount1, address(this));
    }

    /// @dev Put the whole inventory into one range 600 ticks either side of the reference.
    function _placeAroundReference(uint256 id, PoolKey memory k) internal {
        int24 spacing = k.tickSpacing;
        int24 middle = oracle.getReference(k.toId()).tick / spacing * spacing;
        vault.harnessRebalance(id, _oneRange(middle - 600, middle + 600));
    }

    /// @dev Make the strategy worth exactly `targetNav` with its fees counted, by donating
    ///      quote tokens to the pool. The strategy must hold all of the pool's in-range
    ///      liquidity and have no fees waiting, and the pool must sit at the reference.
    function _earnUpTo(uint256 id, PoolKey memory k, uint256 targetNav) internal {
        (uint256 waiting0, uint256 waiting1) = _feesWaiting(id, k);
        assertEq(waiting0 + waiting1, 0, "collect the strategy's fees before earning to a target");
        uint256 wanted = targetNav - views.navOf(id);
        uint128 liquidity = manager.getLiquidity(k.toId());
        // The pool credits a donation per unit of liquidity and a position per unit of growth,
        // rounding down both times, so the strategy receives the donation or one unit less.
        for (uint256 donation = wanted; donation <= wanted + 2; ++donation) {
            if (_feesFromDonation(donation, liquidity) == wanted) {
                _donateQuote(k, donation);
                return;
            }
        }
        revert("no donation pays the wanted fees");
    }

    /// @dev What a position holding all of `liquidity` earns from a donation, as v4 computes it.
    function _feesFromDonation(uint256 donation, uint128 liquidity) internal pure returns (uint256) {
        return FullMath.mulDiv(donation * FixedPoint128.Q128 / liquidity, liquidity, FixedPoint128.Q128);
    }

    /// @dev Fees the strategy's positions have earned and not collected, written out from v4's
    ///      accounting and not taken from CharterMath. A range stored twice is one position.
    function _feesWaiting(uint256 id, PoolKey memory k) internal view returns (uint256 fees0, uint256 fees1) {
        PoolId pid = k.toId();
        Position[] memory ps = views.positionsOf(id);
        for (uint256 i; i < ps.length; ++i) {
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (ps[j].tickLower == ps[i].tickLower && ps[j].tickUpper == ps[i].tickUpper) seen = true;
            }
            if (seen) continue;
            (uint128 liquidity, uint256 last0, uint256 last1) =
                manager.getPositionInfo(pid, address(vault), ps[i].tickLower, ps[i].tickUpper, bytes32(id));
            (uint256 inside0, uint256 inside1) = manager.getFeeGrowthInside(pid, ps[i].tickLower, ps[i].tickUpper);
            unchecked {
                fees0 += FullMath.mulDiv(inside0 - last0, liquidity, FixedPoint128.Q128);
                fees1 += FullMath.mulDiv(inside1 - last1, liquidity, FixedPoint128.Q128);
            }
        }
    }

    function _donateQuote(PoolKey memory k, uint256 amount) internal {
        bool quoteIsToken0 = hook.poolConfig(k.toId()).quoteIsToken0;
        donateRouter.donate(k, quoteIsToken0 ? amount : 0, quoteIsToken0 ? 0 : amount, "");
    }

    /// @dev The curator signs a directive for `ranges` that may run now, and `executor` runs
    ///      it for the charter's bounty.
    function _execute(uint256 id, Range[] memory ranges) internal {
        Strategy memory s = views.strategy(id);
        Directive memory d = Directive({
            strategyId: id,
            charterHash: s.charterHash,
            nonce: s.nonce,
            validAfter: uint64(block.timestamp),
            deadline: uint64(block.timestamp),
            triggerTickLower: TickMath.MIN_TICK,
            triggerTickUpper: TickMath.MAX_TICK,
            ranges: ranges
        });
        (uint8 v, bytes32 r, bytes32 sig) = vm.sign(CURATOR_KEY, views.directiveDigest(d));
        vm.prank(executor);
        vault.execute(d, abi.encodePacked(r, sig, v));
    }

    /// @dev A directive with no ranges: everything returns to idle, and the bounty is the only cost.
    function _payOneBounty(uint256 id) internal {
        _execute(id, new Range[](0));
    }

    /// @dev Let one epoch run out, with a reference still fresh at its end.
    function _passAnEpoch(PoolKey memory k) internal {
        skip(EPOCH);
        _refreshReference(k);
    }

    /// @dev Post the pool's current reference price again, so that it is fresh.
    function _refreshReference(PoolKey memory k) internal {
        PoolId pid = k.toId();
        oracle.post(pid, oracle.getReference(pid).sqrtPriceX96, MarketStatus.Open);
    }

    /// @dev Close the strategy's epoch and return the record the vault emitted.
    function _checkpoint(uint256 id) internal returns (Closed memory closed) {
        vm.recordLogs();
        vault.checkpoint(id);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != CharterEpochs.EpochClosed.selector) continue;
            assertEq(logs[i].emitter, address(vault), "the vault emits the record");
            assertEq(uint256(logs[i].topics[1]), id, "the record's strategy");
            closed.epoch = uint32(uint256(logs[i].topics[2]));
            (closed.excess, closed.record) = abi.decode(logs[i].data, (uint256, Record));
            return closed;
        }
        revert("EpochClosed was not emitted");
    }

    /// @dev How many times the vault announced safe mode in the logs recorded so far.
    function _safeModeAnnouncements() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == CharterEpochs.SafeModeEntered.selector) ++count;
        }
    }
}
