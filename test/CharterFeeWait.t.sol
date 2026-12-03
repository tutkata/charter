// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {Charter, MarketStatus, Strategy} from "../src/libraries/CharterTypes.sol";
import {EpochFixture} from "./utils/EpochFixture.sol";

/// @notice The fee wait: on a pool that sets one, a gain earns its performance fee only once
///         it has lasted.
/// @dev The fixture pool here makes a gain outlast four closes. A second pool with no wait is
///      the control: the same epochs there pay the fee at the close that earns it.
///
///      As in the epoch tests, a first deposit is worth 2,000 quote tokens and mints 2,000
///      shares, gains are donations the strategy earns as fees, and costs are bounties. The
///      charter takes a 10% performance fee and pays a bounty of 2.02, four times an epoch
///      at most, so four bounties cost 8.08: 0.4% of a strategy worth 2,020.
contract CharterFeeWaitTest is EpochFixture {
    using PoolIdLibrary for PoolKey;

    uint8 internal constant WAIT = 4;
    /// @dev What a gain of 1% on 2,000 shares pays where there is no wait: 0.001 of an index at
    ///      1.01, minted as 0.001 / 1.009 of the supply.
    uint256 internal constant FEE_AT_ONCE = uint256(2_000e18) * 0.001e18 / 1.009e18;

    PoolKey internal keyNoWait;

    function _feeWaitEpochs() internal pure override returns (uint8) {
        return WAIT;
    }

    function setUp() public override {
        super.setUp();
        // The control pool: the same pair and settings at tick spacing 10, with no fee wait.
        keyNoWait = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.feeWaitEpochs = 0;
        oracle.post(keyNoWait.toId(), SQRT_PRICE_1_1, MarketStatus.Open);
        hook.createPool(keyNoWait, SQRT_PRICE_1_1, p);
        assertEq(hook.poolConfig(poolId).feeWaitEpochs, WAIT, "fixture pool's fee wait");
    }

    // ---------------------------------------------------------------------
    // A gain that lasts
    // ---------------------------------------------------------------------

    function test_checkpoint_keepsEachCloseInItsTurn() public {
        uint256 id = _seeded(key, _waitCharter(), 1_000e18, 1_000e18);
        uint128[8] memory kept = views.strategy(id).recentCloses;
        for (uint256 i; i < kept.length; ++i) {
            assertEq(kept[i], 0, "no close has been made yet");
        }

        _gainTo(id, key, 2_020e18);
        _nextEpoch();
        _checkpoint(id);
        kept = views.strategy(id).recentCloses;
        assertEq(kept[0], 1.009e18, "the first close, net of the fee set aside at it");
        assertEq(kept[1], 0);

        // Four bounties take the index, before any fee, from 1.01 to 1.00596. The fee on what
        // still stands is 0.000596, so the second close is at 1.005364, and the first is
        // restated for the escrow burned: 1.01 with the same part taken out.
        _fourBounties(id);
        _nextEpoch();
        _checkpoint(id);
        kept = views.strategy(id).recentCloses;
        assertApproxEqAbs(kept[0], uint256(1.01e18) * 1.005364e18 / 1.00596e18, 10);
        assertApproxEqAbs(kept[1], 1.005364e18, 10, "the second, beside it");
        for (uint256 i = 2; i < kept.length; ++i) {
            assertEq(kept[i], 0, "closes not yet made, and slots past the pool's wait");
        }
    }

    function test_checkpoint_gainThatLasts_isPaidOnceItHasOutlastedTheWait() public {
        uint256 id = _seeded(key, _waitCharter(), 1_000e18, 1_000e18);
        _gainTo(id, key, 2_020e18);

        _nextEpoch();
        Closed memory closed = _checkpoint(id);
        assertEq(closed.excess, 1.01e18);
        assertEq(closed.record.excessIndex, 1.009e18, "the index is net of the fee, which is set aside");
        assertEq(closed.record.feeShares, 0, "the gain has not lasted yet");
        assertEq(closed.record.tier, 1, "the tier does not wait");
        assertEq(views.strategy(id).feeEscrow, FEE_AT_ONCE, "the fee waits in escrow");
        assertEq(_shares(id).balanceOf(curator), 0);
        // The mark is still at 1 before the escrow, in shares each worth 1.009 / 1.01 of that.
        assertEq(views.strategy(id).highWaterMark, uint256(1e18) * 1.009e18 / 1.01e18 + 1);

        for (uint256 n = 2; n <= WAIT; ++n) {
            _nextEpoch();
            closed = _checkpoint(id);
            assertEq(closed.excess, ONE);
            assertEq(closed.record.feeShares, 0, "still inside the wait");
            assertEq(closed.record.excessIndex, 1.009e18);
        }

        // The fifth close finds the gain above this close and the four before it.
        _nextEpoch();
        closed = _checkpoint(id);

        assertEq(closed.record.feeShares, FEE_AT_ONCE, "the fee it would have paid at once, four closes later");
        assertEq(closed.record.excessIndex, 1.009e18);
        assertEq(closed.record.tier, 1);
        Strategy memory s = views.strategy(id);
        assertEq(s.highWaterMark, 1.009e18);
        assertEq(s.peakIndex, 1.009e18, "the peak is net of the fee");
        assertFalse(s.safeMode);
        for (uint256 i; i < WAIT; ++i) {
            assertEq(s.recentCloses[i], 1.009e18, "the closes kept are net of the fee");
        }
        assertEq(s.feeEscrow, 0, "the escrow is paid out");
        assertEq(_shares(id).totalSupply(), 2_000e18 + FEE_AT_ONCE, "paying it mints nothing");
        assertEq(_shares(id).balanceOf(curator) + _shares(id).balanceOf(treasury), FEE_AT_ONCE);

        // The gain is paid for once.
        _nextEpoch();
        assertEq(_checkpoint(id).record.feeShares, 0);
    }

    // ---------------------------------------------------------------------
    // A gain that does not last
    // ---------------------------------------------------------------------

    /// Claim: on a pool with a wait, a curator is not paid for a gain that is given back before
    /// the wait is over.
    /// Control: the same epochs on a pool with no wait pay the fee at the first close, and the
    /// curator keeps it while the depositors end behind holding.
    function test_claim_aGainGivenBackInsideTheWait_isNeverPaidFor() public {
        uint256 waited = _seeded(key, _waitCharter(), 1_000e18, 1_000e18);
        uint256 atOnce = _seeded(keyNoWait, _waitCharter(), 1_000e18, 1_000e18);
        _gainTo(waited, key, 2_020e18);
        _gainTo(atOnce, keyNoWait, 2_020e18);

        _nextEpoch();
        Closed memory w = _checkpoint(waited);
        Closed memory a = _checkpoint(atOnce);
        assertEq(w.excess, a.excess, "the same epoch on both pools");
        assertEq(w.record.feeShares, 0);
        assertEq(a.record.feeShares, FEE_AT_ONCE, "control: without a wait the fee is paid at once");
        assertEq(views.strategy(waited).feeEscrow, FEE_AT_ONCE, "with one it is held in escrow");
        uint256 paidAtOnce = _shares(atOnce).balanceOf(curator);

        // The next three epochs give the gain back, and more: four bounties in each.
        for (uint256 n; n < 3; ++n) {
            _fourBounties(waited);
            _fourBounties(atOnce);
            _nextEpoch();
            w = _checkpoint(waited);
            a = _checkpoint(atOnce);
            assertEq(w.record.feeShares, 0);
            assertEq(a.record.feeShares, 0);
        }
        assertLt(w.record.excessIndex, ONE, "the strategy is now behind holding");

        // Nothing more happens, for longer than the wait.
        for (uint256 n; n <= WAIT; ++n) {
            _nextEpoch();
            assertEq(_checkpoint(waited).record.feeShares, 0);
        }

        assertEq(_shares(waited).balanceOf(curator), 0, "the curator was never paid for the gain");
        assertEq(_shares(waited).balanceOf(treasury), 0);
        assertEq(views.strategy(waited).feeEscrow, 0, "the escrow was burned");
        assertEq(_shares(waited).totalSupply(), 2_000e18, "and the shares set aside are gone");
        assertApproxEqAbs(views.strategy(waited).highWaterMark, ONE, 2, "the mark is back where it began");
        assertGt(paidAtOnce, 0);
        assertEq(_shares(atOnce).balanceOf(curator), paidAtOnce, "control: the curator still holds the fee");
        assertLt(a.record.excessIndex, ONE, "control: and those depositors are behind holding too");
    }

    function test_checkpoint_gainPartlyGivenBack_isPaidForInThePartThatStayed() public {
        uint256 id = _seeded(key, _waitCharter(), 1_000e18, 1_000e18);
        _gainTo(id, key, 2_020e18);
        _nextEpoch();
        _checkpoint(id);

        // Four bounties take 8.08 of the 2,020: before any fee the index falls from 1.01 to
        // 1.00596. The escrow for the part given back is burned at this close, and what stays
        // is the fee on the 0.00596 that stands.
        _fourBounties(id);
        _nextEpoch();
        Closed memory closed = _checkpoint(id);
        uint256 cut = 0.000596e18;
        uint256 fee = FullMath.mulDiv(2_000e18, cut, 1.00596e18 - cut);
        assertEq(closed.excess, 0.996e18);
        assertApproxEqAbs(closed.record.excessIndex, 1.00596e18 - cut, 10, "1.01 x 0.996, net of the fee on it");
        assertEq(closed.record.tier, 0);
        assertEq(closed.record.feeShares, 0);
        assertLe(views.strategy(id).feeEscrow, fee, "rounding is against the curator");
        assertApproxEqAbs(views.strategy(id).feeEscrow, fee, 1e6);

        for (uint256 n = 3; n <= WAIT; ++n) {
            _nextEpoch();
            assertEq(_checkpoint(id).record.feeShares, 0, "still inside the wait");
        }

        // At the fifth close the lowest close inside the wait is that one, and the fee paid is
        // the charter's 10% of the 0.00596 above the mark.
        _nextEpoch();
        closed = _checkpoint(id);
        assertApproxEqAbs(closed.record.feeShares, fee, 1e6);
        assertEq(views.strategy(id).feeEscrow, 0);
        assertApproxEqAbs(closed.record.excessIndex, 1.00596e18 - cut, 10);
        assertApproxEqAbs(views.strategy(id).highWaterMark, 1.00596e18 - cut, 10);
        assertLt(closed.record.feeShares, FEE_AT_ONCE, "less than the whole gain would have paid");
    }

    function test_checkpoint_groundRegainedAfterADip_isPaidForOnceItHasLasted() public {
        uint256 id = _seeded(key, _waitCharter(), 1_000e18, 1_000e18);
        _gainTo(id, key, 2_020e18);
        _nextEpoch();
        _checkpoint(id); // close 1: the index is at 1.01 before the fee, 1.009 after it

        _fourBounties(id);
        _nextEpoch();
        _checkpoint(id); // close 2: down to 1.00596 before the fee, and part of the escrow is burned

        _gainTo(id, key, 2_020e18);
        _nextEpoch();
        Closed memory closed = _checkpoint(id); // close 3: back at 1.01 before the fee
        // The fee on the ground regained is set aside again. The escrow kept through the dip
        // gained on the way back like every other share, so the index is two millionths
        // under the 1.009 that one mark at 1.01 leaves.
        assertLe(closed.record.excessIndex, 1.009e18);
        assertApproxEqAbs(closed.record.excessIndex, 1.009e18, 0.000003e18);

        _nextEpoch();
        assertEq(_checkpoint(id).record.feeShares, 0); // close 4

        // Close 5: the dip is still inside the wait, so the fee is on the level of the dip.
        _nextEpoch();
        uint256 first = _checkpoint(id).record.feeShares;
        assertGt(first, 0);

        // Close 6: the dip is the oldest close kept, and the mark is already there.
        _nextEpoch();
        assertEq(_checkpoint(id).record.feeShares, 0);

        // Close 7: the regained ground has now lasted four closes, and the rest is paid.
        _nextEpoch();
        uint256 second = _checkpoint(id).record.feeShares;
        assertGt(second, 0);

        // In all, what the gain pays where there is no wait, and a little more: what the
        // escrow kept through the dip gained on the way back.
        assertGe(first + second, FEE_AT_ONCE);
        assertLe((first + second) * 1_000, FEE_AT_ONCE * 1_003, "within three thousandths of it");
        assertEq(views.strategy(id).feeEscrow, 0);
        Strategy memory s = views.strategy(id);
        assertEq(s.highWaterMark, s.excessIndex, "the mark has caught up with the index");
    }

    // ---------------------------------------------------------------------
    // The fee and the drawdown limit
    // ---------------------------------------------------------------------

    /// A fee lowers the index below the level the gain reached. That is the fee, not a loss,
    /// and it must not freeze the strategy: neither when it is set aside nor when it is paid.
    function test_checkpoint_aFeePaidAfterTheWait_isNotADrawdown() public {
        Charter memory c = _waitCharter();
        c.performanceFeeBps = 3000; // the highest fee a charter may set
        c.maxDrawdownBps = 400; // a fall of 4% freezes the strategy
        uint256 id = _seeded(key, c, 1_000e18, 1_000e18);
        _gainTo(id, key, 3_000e18);

        // The fee is 30% of the 0.5 gained. Setting it aside at the first close takes the
        // index from 1.5 to 1.35, which is 10% lower.
        Closed memory closed;
        for (uint256 n = 1; n <= WAIT; ++n) {
            _nextEpoch();
            closed = _checkpoint(id);
            assertEq(closed.record.excessIndex, 1.35e18);
            assertEq(closed.record.feeShares, 0);
            assertEq(views.strategy(id).peakIndex, 1.35e18, "the peak is net of the fee");
            assertFalse(views.strategy(id).safeMode, "setting the fee aside froze nothing");
        }

        // The fifth close pays it out of escrow, which moves no index.
        _nextEpoch();
        closed = _checkpoint(id);
        assertGt(closed.record.feeShares, 0);
        assertEq(closed.record.excessIndex, 1.35e18);
        Strategy memory s = views.strategy(id);
        assertEq(s.peakIndex, 1.35e18);
        assertFalse(s.safeMode, "paying the curator froze nothing");

        vault.poke(id);
        assertFalse(views.strategy(id).safeMode);
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    /// Through any run of gains, costs and quiet epochs: no fee is paid before the wait has
    /// run once, a fee is paid only when every close inside the wait was above the mark, and
    /// the record stays coherent.
    function testFuzz_checkpoint_aFeeComesOnlyAfterAGainHasLasted(uint256 seed) public {
        uint256 id = _seeded(key, _waitCharter(), 1_000e18, 1_000e18);

        for (uint256 n = 1; n <= 12; ++n) {
            uint256 roll = uint256(keccak256(abi.encode(seed, n)));
            if (roll % 3 == 0) {
                _placeAroundReference(id, key);
                _earnUpTo(id, key, views.navOf(id) + bound(roll >> 8, 1e18, 40e18));
            } else if (roll % 3 == 1) {
                uint256 bounties = 1 + (roll >> 8) % 4;
                for (uint256 b; b < bounties; ++b) {
                    _payOneBounty(id);
                }
            }
            _nextEpoch();
            Strategy memory before = views.strategy(id);
            uint256 supplyBefore = _shares(id).totalSupply();
            Closed memory closed = _checkpoint(id);
            Strategy memory s = views.strategy(id);

            if (n <= WAIT) assertEq(closed.record.feeShares, 0, "no fee before the wait has run once");
            if (closed.record.feeShares != 0) {
                for (uint256 i; i < WAIT; ++i) {
                    assertGt(
                        before.recentCloses[i], before.highWaterMark, "a close inside the wait was not above the mark"
                    );
                    // Restated for escrow minted or burned, the closes round down and the mark up.
                    assertGe(uint256(s.recentCloses[i]) + 1, s.highWaterMark, "the mark passed a close it kept");
                }
            }
            // The mark is per share, so it is restated when escrow is minted or burned.
            // Against the supply of the time it never falls.
            assertGe(
                uint256(s.highWaterMark) * _shares(id).totalSupply(),
                uint256(before.highWaterMark) * supplyBefore,
                "the mark never falls"
            );
            assertLe(s.highWaterMark, s.accrualMark, "the mark is never above the level the escrow is set aside to");
            assertLe(s.highWaterMark, s.peakIndex, "the mark is never above the peak");
            assertLe(s.excessIndex, s.peakIndex, "the index is never above its peak");
            assertEq(_shares(id).balanceOf(address(vault)), s.feeEscrow, "the vault holds the escrow");
        }
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev The fixture charter with a bounty of 2.02 and no gap required between directives.
    function _waitCharter() internal pure returns (Charter memory c) {
        c = _charter();
        c.executorBounty = 2.02e18;
        c.minRebalanceInterval = 0;
    }

    /// @dev Put everything in range and earn fees until the strategy is worth `nav`.
    function _gainTo(uint256 id, PoolKey memory k, uint256 nav) internal {
        _placeAroundReference(id, k);
        _earnUpTo(id, k, nav);
    }

    function _fourBounties(uint256 id) internal {
        for (uint256 i; i < 4; ++i) {
            _payOneBounty(id);
        }
    }

    /// @dev Let an epoch run out on both pools, with fresh references at its end.
    function _nextEpoch() internal {
        _passAnEpoch(key);
        _refreshReference(keyNoWait);
    }
}
