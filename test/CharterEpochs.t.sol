// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {CharterVault} from "../src/CharterVault.sol";
import {CharterVaultBase} from "../src/base/CharterVaultBase.sol";
import {CharterVaultViews} from "../src/CharterVaultViews.sol";
import {ICharterHook} from "../src/interfaces/ICharterHook.sol";
import {IProtocolFee} from "../src/interfaces/IProtocolFee.sol";
import {CharterEpochs} from "../src/libraries/CharterEpochs.sol";
import {Charter, MarketStatus, Range, Strategy} from "../src/libraries/CharterTypes.sol";
import {CharterVaultHarness, PoolSetup} from "./utils/CharterFixture.sol";
import {EpochFixture} from "./utils/EpochFixture.sol";

/// @notice The epoch record on any pool shape: a strategy that does nothing, one that gains and
///         one that pays a cost, each against round numbers.
/// @dev The first deposit is worth 2,000 quote tokens and mints 2,000 shares. The fixture
///      charter takes a 10% performance fee and pays a bounty of one quote token, and the
///      protocol takes a tenth of the fee shares.
abstract contract CharterEpochShapeTests is EpochFixture {
    /// @dev A first deposit worth 2,000 quote tokens at the fixture's price.
    function _seedAmounts() internal pure virtual returns (uint256 amount0, uint256 amount1);

    function _seededStrategy() internal returns (uint256 id) {
        (uint256 amount0, uint256 amount1) = _seedAmounts();
        id = _seeded(key, _charter(), amount0, amount1);
    }

    function test_checkpoint_idleStrategy_scoresExactlyOne() public {
        uint256 id = _seededStrategy();
        Strategy memory before = views.strategy(id);
        skip(EPOCH);
        // The reference moves 3,000 ticks. Holding and an idle strategy are the same tokens,
        // so they move together.
        uint160 moved = TickMath.getSqrtPriceAtTick(oracle.getReference(poolId).tick + 3_000);
        oracle.post(poolId, moved, MarketStatus.Open);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.epoch, 1);
        assertEq(closed.excess, ONE, "nothing gained or lost against holding");
        assertEq(closed.record.closedAt, block.timestamp);
        assertEq(closed.record.refSqrtPriceX96, moved);
        assertEq(closed.record.navPerShare, closed.record.hodlPerShare);
        assertEq(closed.record.excessIndex, ONE);
        assertEq(closed.record.feeShares, 0);
        assertEq(closed.record.rebalances, 0);
        assertEq(closed.record.tier, 0);

        Strategy memory s = views.strategy(id);
        assertEq(s.epoch, 1);
        assertEq(s.epochStart, block.timestamp, "the next epoch starts at the close");
        assertEq(s.start0, before.start0);
        assertEq(s.start1, before.start1);
        assertEq(s.startSupply, before.startSupply);
        assertEq(s.excessIndex, ONE);
        assertEq(s.highWaterMark, ONE);
        assertEq(s.peakIndex, ONE);
        assertEq(s.tier, 0);
        assertFalse(s.safeMode);
        assertEq(_shares(id).balanceOf(curator), 0, "no fee without a gain");
        assertEq(_shares(id).balanceOf(treasury), 0);
    }

    function test_checkpoint_recordsAShareInWholeQuoteTokens() public {
        // 2,000 quote tokens minted 2,000 shares, so a share is worth one, whatever the
        // quote token's decimals.
        uint256 id = _seededStrategy();
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.record.navPerShare, ONE);
        assertEq(closed.record.hodlPerShare, ONE);
    }

    function test_checkpoint_gain_mintsTheFeeAndRaisesTheTier() public {
        uint256 unit = _quoteUnit();
        uint256 id = _seededStrategy();
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_020 * unit); // 1% over the 2,000 that holding is worth
        _passAnEpoch(key);

        vm.prank(bob);
        Closed memory closed = _checkpoint(id);

        // The index reaches 1.01. The charter's 10% of the 0.01 gained is 0.001, which leaves
        // 1.009, and minting 0.001 / 1.009 of the supply hands over exactly that part.
        uint256 feeShares = uint256(2_000e18) * 0.001e18 / 1.009e18;
        assertEq(closed.excess, 1.01e18);
        assertEq(closed.record.navPerShare, 1.01e18);
        assertEq(closed.record.hodlPerShare, ONE);
        assertEq(closed.record.excessIndex, 1.009e18);
        assertEq(closed.record.feeShares, feeShares);
        assertEq(closed.record.tier, 1);

        Strategy memory s = views.strategy(id);
        assertEq(s.excessIndex, 1.009e18);
        assertEq(s.highWaterMark, 1.009e18, "the next fee is due only above this");
        assertEq(s.peakIndex, 1.009e18);
        assertEq(s.tier, 1);
        assertFalse(s.safeMode);
        assertEq(views.capacityOf(id), 2 * uint256(_poolSetup().baseCapacity), "a tier doubles capacity");
        assertEq(s.startSupply, 2_000e18 + feeShares, "the next epoch is measured per share after the fee");
        assertEq(_shares(id).totalSupply(), 2_000e18 + feeShares);

        // The protocol takes its tenth of the fee shares and the curator the rest.
        assertEq(_shares(id).balanceOf(treasury), feeShares / 10);
        assertEq(_shares(id).balanceOf(curator), feeShares - feeShares / 10);
        // Together they are worth 10% of the 20 gained, and never more.
        uint256 feeValue = 2_020 * unit * feeShares / (2_000e18 + feeShares);
        assertLe(feeValue, 2 * unit);
        assertApproxEqAbs(feeValue, 2 * unit, 2);
    }

    function test_checkpoint_bounty_showsAsACost() public {
        uint256 unit = _quoteUnit();
        uint256 id = _seededStrategy();
        _payOneBounty(id); // the fixture charter pays one quote token
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        // 1,999 against the 2,000 that holding is worth.
        assertEq(closed.excess, 0.9995e18);
        assertEq(closed.record.navPerShare, 0.9995e18);
        assertEq(closed.record.hodlPerShare, ONE);
        assertEq(closed.record.excessIndex, 0.9995e18);
        assertEq(closed.record.feeShares, 0);
        assertEq(closed.record.rebalances, 1);
        assertEq(closed.record.tier, 0, "already at the lowest tier");

        Strategy memory s = views.strategy(id);
        assertEq(s.excessIndex, 0.9995e18);
        assertEq(s.highWaterMark, ONE, "a loss leaves the mark where it was");
        assertEq(s.peakIndex, ONE);
        assertEq(s.rebalancesThisEpoch, 0, "the count starts again");
        assertFalse(s.safeMode);
        assertEq(_balance(_poolSetup().quoteIsToken0 ? currency0 : currency1, executor), unit);
    }
}

/// @notice The fixture's default pool: two 18-decimal tokens at price 1, token1 as quote. At
///         that price a token of either kind is worth one quote token, which keeps the
///         arithmetic below to round numbers.
contract CharterEpochsTest is CharterEpochShapeTests {
    using PoolIdLibrary for PoolKey;

    /// @dev A second pool on the same tokens, at tick spacing 10. It lets a strategy pay 1,000
    ///      tokens of bounties an epoch, so that large and exact losses can be made, and its
    ///      highest capacity tier is 1.
    PoolKey internal keyB;

    function setUp() public override {
        super.setUp();
        keyB = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.maxBountyPerEpoch = 1_000e18;
        p.maxTier = 1;
        oracle.post(keyB.toId(), SQRT_PRICE_1_1, MarketStatus.Open);
        hook.createPool(keyB, SQRT_PRICE_1_1, p);
    }

    function _seedAmounts() internal pure override returns (uint256, uint256) {
        return (1_000e18, 1_000e18);
    }

    // ---------------------------------------------------------------------
    // When an epoch may be closed
    // ---------------------------------------------------------------------

    function test_seed_opensTheFirstEpoch() public {
        uint256 id = _createStrategy();
        Strategy memory s = views.strategy(id);
        assertEq(s.epochStart, 0);
        assertEq(s.startSupply, 0);
        assertEq(s.excessIndex, 0);

        skip(30 minutes);
        vault.seed(id, 1_000e18, 500e18, address(this));

        s = views.strategy(id);
        assertEq(s.epochStart, block.timestamp, "the epoch runs from the first deposit");
        assertEq(s.epoch, 0);
        assertEq(s.start0, 1_000e18);
        assertEq(s.start1, 500e18);
        assertEq(s.startSupply, 1_500e18);
        assertEq(s.excessIndex, ONE);
        assertEq(s.highWaterMark, ONE);
        assertEq(s.peakIndex, ONE);
    }

    function test_checkpoint_unknownStrategy_reverts() public {
        vm.expectRevert(CharterVaultBase.UnknownStrategy.selector);
        vault.checkpoint(99);
        vm.expectRevert(CharterVaultBase.UnknownStrategy.selector);
        vault.poke(99);
    }

    function test_checkpoint_beforeTheFirstDeposit_reverts() public {
        uint256 id = _createStrategy();
        skip(EPOCH);
        _refreshReference(key);

        vm.expectRevert(CharterVaultBase.NotSeeded.selector);
        vault.checkpoint(id);
        vm.expectRevert(CharterVaultBase.NotSeeded.selector);
        vault.poke(id);
    }

    function test_checkpoint_onlyOnceTheEpochHasRunItsLength() public {
        uint256 id = _seededStrategy();
        skip(EPOCH - 1);
        _refreshReference(key);
        vm.expectRevert(CharterEpochs.EpochNotElapsed.selector);
        vault.checkpoint(id);

        // One second later the epoch has run its length.
        skip(1);
        vault.checkpoint(id);
        assertEq(views.strategy(id).epoch, 1);

        // And the next one has only begun.
        vm.expectRevert(CharterEpochs.EpochNotElapsed.selector);
        vault.checkpoint(id);
    }

    function test_checkpoint_withoutAUsableReference_reverts() public {
        uint256 id = _seededStrategy();
        skip(EPOCH);

        // The market is open and its last price is a day old.
        vm.expectRevert(CharterVaultBase.ReferenceStale.selector);
        vault.checkpoint(id);
        vm.expectRevert(CharterVaultBase.ReferenceStale.selector);
        vault.poke(id);

        oracle.setStatus(poolId, MarketStatus.Unknown);
        vm.expectRevert(CharterVaultBase.ReferenceUnavailable.selector);
        vault.checkpoint(id);
        vm.expectRevert(CharterVaultBase.ReferenceUnavailable.selector);
        vault.poke(id);
    }

    function test_checkpoint_inAClosedMarket_marksAtTheLastPrice() public {
        uint256 id = _seededStrategy();
        oracle.setStatus(poolId, MarketStatus.Closed);
        skip(EPOCH); // no new price: a closed market's last one stands at any age

        Closed memory closed = _checkpoint(id);

        assertEq(closed.record.refSqrtPriceX96, SQRT_PRICE_1_1);
        assertEq(closed.excess, ONE);
    }

    function test_checkpoint_whenThePolicyForbidsAMark_reverts() public {
        uint256 id = _seededStrategy();
        _passAnEpoch(key);
        policy.setForbidsCheckpoints(true);

        vm.expectRevert(CharterEpochs.MarkNotAllowed.selector);
        vault.checkpoint(id);
        vm.expectRevert(CharterEpochs.MarkNotAllowed.selector);
        vault.poke(id);

        policy.setForbidsCheckpoints(false);
        vault.checkpoint(id);
        assertEq(views.strategy(id).epoch, 1);
    }

    function test_checkpoint_inSafeMode_stillClosesTheEpoch() public {
        uint256 id = _seededStrategy();
        vm.prank(curator);
        vault.freeze(id);
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.epoch, 1, "the record goes on while a strategy is frozen");
        assertTrue(views.strategy(id).safeMode);
    }

    // ---------------------------------------------------------------------
    // The performance fee
    // ---------------------------------------------------------------------

    function test_checkpoint_feeIsDueOnlyAboveTheHighWaterMark() public {
        Charter memory c = _charter();
        c.executorBounty = 2.02e18;
        uint256 id = _seeded(key, c, 1_000e18, 1_000e18);

        // Epoch 1: up 1%. The index closes at 1.009 after the fee, which becomes the mark.
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_020e18);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);
        uint256 firstFee = uint256(2_000e18) * 0.001e18 / 1.009e18;
        assertEq(closed.record.excessIndex, 1.009e18);
        assertEq(closed.record.feeShares, firstFee);
        assertEq(closed.record.tier, 1);

        // Epoch 2: one bounty of 2.02 out of 2,020 is a loss of 0.1%.
        _payOneBounty(id);
        _passAnEpoch(key);
        closed = _checkpoint(id);
        assertEq(closed.excess, 0.999e18);
        assertEq(closed.record.excessIndex, 1.007991e18, "1.009 x 0.999");
        assertEq(closed.record.feeShares, 0);
        assertEq(closed.record.tier, 0);
        assertEq(views.strategy(id).highWaterMark, 1.009e18, "a loss leaves the mark where it was");

        // Epoch 3: up 0.05%, which wins back half the loss. Still below the mark: no fee.
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_018.98899e18); // 2,017.98 x 1.0005
        _passAnEpoch(key);
        closed = _checkpoint(id);
        assertEq(closed.excess, 1.0005e18);
        assertEq(closed.record.excessIndex, 1.0084949955e18, "1.007991 x 1.0005");
        assertEq(closed.record.feeShares, 0, "nothing is due below the mark");
        assertEq(closed.record.tier, 1);
        assertEq(views.strategy(id).highWaterMark, 1.009e18);

        // Epoch 4: up 1%, to 1.018579945455. The fee is 10% of the part above 1.009 only.
        _placeAroundReference(id, key); // collects the fees of epoch 3
        _earnUpTo(id, key, 2_039.1788799e18); // 2,018.98899 x 1.01
        _passAnEpoch(key);
        closed = _checkpoint(id);
        uint256 cut = (1.018579945455e18 - 1.009e18) / 10;
        assertEq(closed.excess, 1.01e18);
        assertEq(closed.record.excessIndex, 1.018579945455e18 - cut);
        assertEq(closed.record.feeShares, FullMath.mulDiv(2_000e18 + firstFee, cut, 1.018579945455e18 - cut));
        assertEq(closed.record.tier, 2);

        Strategy memory s = views.strategy(id);
        assertEq(s.highWaterMark, 1.018579945455e18 - cut);
        assertEq(s.peakIndex, 1.018579945455e18 - cut);
        assertEq(
            _shares(id).balanceOf(curator) + _shares(id).balanceOf(treasury),
            firstFee + closed.record.feeShares,
            "fee shares went to the curator and the protocol, and nowhere else"
        );
    }

    function test_checkpoint_withNoPerformanceFee_stillRaisesTheHighWaterMark() public {
        Charter memory c = _charter();
        c.performanceFeeBps = 0;
        uint256 id = _seeded(key, c, 1_000e18, 1_000e18);
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_020e18);
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.record.excessIndex, 1.01e18);
        assertEq(closed.record.feeShares, 0);
        assertEq(views.strategy(id).highWaterMark, 1.01e18);
        assertEq(_shares(id).totalSupply(), 2_000e18);
    }

    function test_checkpoint_countsFeesWhereTheyLie() public {
        uint256 id = _seededStrategy();
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_020e18);
        Strategy memory before = views.strategy(id);
        (, uint256 waiting) = _feesWaiting(id, key);
        assertApproxEqAbs(waiting, 20e18, 4, "the gain is fees the position has not been paid yet");
        _passAnEpoch(key);

        _checkpoint(id);

        // The mark moved no tokens: the fees are still in the pool, and the next epoch
        // starts with them counted.
        Strategy memory s = views.strategy(id);
        assertEq(s.idle0, before.idle0);
        assertEq(s.idle1, before.idle1);
        (, uint256 stillWaiting) = _feesWaiting(id, key);
        assertEq(stillWaiting, waiting);
        assertEq(s.start0 + s.start1, 2_020e18);

        // Pulling everything back to idle shows that what was counted is what is there.
        vault.harnessRebalance(id, new Range[](0));
        s = views.strategy(id);
        assertEq(s.idle0 + s.idle1, 2_020e18);
        _assertClaimsCoverIdle(id);
    }

    function test_checkpoint_aRangeHeldTwice_countsItsFeesOnce() public {
        uint256 id = _seededStrategy();
        Range[] memory twice = new Range[](2);
        twice[0] = Range(-600, 600, 5_000, 5_000);
        twice[1] = Range(-600, 600, 5_000, 5_000);
        vault.harnessRebalance(id, twice);
        assertEq(views.positionsOf(id).length, 2);
        _earnUpTo(id, key, 2_020e18);
        _passAnEpoch(key);

        assertEq(_checkpoint(id).excess, 1.01e18);
    }

    function test_checkpoint_depositsAndWithdrawalsDuringTheEpoch_doNotChangeTheScore() public {
        uint256 id = _seededStrategy();
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_020e18);
        // Bob comes in for half as much again, and the first depositor takes 600 shares out.
        vm.prank(bob);
        vault.deposit(id, 1_000e18, type(uint256).max, type(uint256).max, bob);
        vault.withdraw(id, 600e18, 0, 0, address(this));
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        // Per share, nothing changed but rounding.
        assertApproxEqAbs(closed.excess, 1.01e18, 10);
        assertEq(closed.record.tier, 1);
    }

    function test_checkpoint_strategyDrainedByBounties_stillCloses() public {
        // 300 quote tokens and nothing else, on the pool that allows large bounties.
        uint256 id = _strategyB(100e18, 0, 300e18);
        for (uint256 i; i < 3; ++i) {
            _payOneBounty(id);
        }
        _passAnEpoch(keyB);

        Closed memory closed = _checkpoint(id);
        assertEq(closed.excess, 0);
        assertEq(closed.record.navPerShare, 0);
        assertEq(closed.record.excessIndex, 0);
        assertTrue(views.strategy(id).safeMode);

        // Nothing is left to measure the next epoch against. It counts as level, and closes.
        _passAnEpoch(keyB);
        closed = _checkpoint(id);
        assertEq(closed.epoch, 2);
        assertEq(closed.excess, ONE);
        assertEq(closed.record.excessIndex, 0);
    }

    // ---------------------------------------------------------------------
    // The protocol's cut
    // ---------------------------------------------------------------------

    function test_checkpoint_withNoProtocolCut_curatorTakesTheWholeFee() public {
        protocolFee.setCut(address(0), 0);

        (uint256 id, uint256 feeShares) = _closeAGainOfOnePercent();

        assertEq(_shares(id).balanceOf(curator), feeShares);
        assertEq(_shares(id).balanceOf(treasury), 0);
    }

    function test_checkpoint_protocolCutAtItsMaximum_takesAFifth() public {
        protocolFee.setCut(treasury, 2_000);

        (uint256 id, uint256 feeShares) = _closeAGainOfOnePercent();

        assertEq(_shares(id).balanceOf(treasury), feeShares / 5);
        assertEq(_shares(id).balanceOf(curator), feeShares - feeShares / 5);
    }

    function test_checkpoint_feeContractAskingForMore_isHeldToTheMaximum() public {
        // The vault does not rely on the fee contract to respect the limit.
        vm.mockCall(
            address(protocolFee), abi.encodeCall(IProtocolFee.protocolCut, ()), abi.encode(treasury, uint16(9_000))
        );

        (uint256 id, uint256 feeShares) = _closeAGainOfOnePercent();

        assertEq(_shares(id).balanceOf(treasury), feeShares / 5);
        assertEq(_shares(id).balanceOf(curator), feeShares - feeShares / 5);
    }

    function test_checkpoint_feeContractWithNoTreasury_curatorTakesTheWholeFee() public {
        vm.mockCall(
            address(protocolFee), abi.encodeCall(IProtocolFee.protocolCut, ()), abi.encode(address(0), uint16(1_000))
        );

        (uint256 id, uint256 feeShares) = _closeAGainOfOnePercent();

        assertEq(_shares(id).balanceOf(curator), feeShares);
    }

    function test_checkpoint_vaultWithNoFeeContract_curatorTakesTheWholeFee() public {
        _redeployWithoutAFeeContract();

        (uint256 id, uint256 feeShares) = _closeAGainOfOnePercent();

        assertEq(_shares(id).balanceOf(curator), feeShares);
        assertEq(_shares(id).balanceOf(treasury), 0);
    }

    // ---------------------------------------------------------------------
    // Capacity tiers
    // ---------------------------------------------------------------------

    function test_checkpoint_gainOfExactlyOneBasisPoint_raisesTheTier() public {
        uint256 id = _seededStrategy();
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_000.2e18);
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, ONE + 1e14);
        assertEq(closed.record.tier, 1);
    }

    function test_checkpoint_gainOneUnitShortOfABasisPoint_leavesTheTier() public {
        uint256 id = _seededStrategy();
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_000.2e18 - 1);
        _passAnEpoch(key);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, ONE + 1e14 - 1);
        assertEq(closed.record.tier, 0);
    }

    function test_checkpoint_lossOfExactlyOneBasisPoint_lowersTheTier() public {
        // A bounty of 0.21 out of 2,100 is one basis point.
        Closed memory closed = _secondEpochPayingABountyOf21Hundredths(2_100e18);

        assertEq(closed.excess, ONE - 1e14);
        assertEq(closed.record.tier, 0);
    }

    function test_checkpoint_lossOneUnitShortOfABasisPoint_leavesTheTier() public {
        // With 3e7 units more to lose it from, the same bounty is a hair less than a basis point.
        Closed memory closed = _secondEpochPayingABountyOf21Hundredths(2_100e18 + 3e7);

        assertEq(closed.excess, ONE - 1e14 + 1);
        assertEq(closed.record.tier, 1);
    }

    function test_checkpoint_tierStopsAtThePoolsHighest() public {
        uint256 id = _strategyB(0, 1_000e18, 1_000e18);
        _placeAroundReference(id, keyB);
        _earnUpTo(id, keyB, 2_020e18);
        _passAnEpoch(keyB);
        assertEq(_checkpoint(id).record.tier, 1);

        _placeAroundReference(id, keyB); // collects the first epoch's fees
        _earnUpTo(id, keyB, 2_040e18);
        _passAnEpoch(keyB);
        Closed memory closed = _checkpoint(id);

        assertGt(closed.excess, ONE + 1e14, "a second winning epoch");
        assertEq(closed.record.tier, 1, "pool B has no tier above 1");
    }

    // ---------------------------------------------------------------------
    // The drawdown limit
    // ---------------------------------------------------------------------

    function test_checkpoint_drawdownAtTheLimit_doesNotStartSafeMode() public {
        // 200 of 1,000 paid away. The index closes at 0.8: the charter's 20% below its peak, exactly.
        uint256 id = _strategyB(100e18, 0, 1_000e18);
        _payOneBounty(id);
        _payOneBounty(id);
        _passAnEpoch(keyB);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, 0.8e18);
        assertEq(closed.record.excessIndex, 0.8e18);
        assertEq(closed.record.navPerShare, 0.8e18);
        assertEq(closed.record.rebalances, 2);
        assertFalse(views.strategy(id).safeMode);
    }

    function test_checkpoint_drawdownPastTheLimit_startsSafeMode() public {
        // One unit more per bounty puts the index one unit below 0.8.
        uint256 id = _strategyB(100e18 + 1, 0, 1_000e18);
        _payOneBounty(id);
        _payOneBounty(id);
        _passAnEpoch(keyB);

        vm.expectEmit(address(vault));
        emit CharterVault.SafeModeEntered(id, bob);
        vm.prank(bob);
        vault.checkpoint(id);

        Strategy memory s = views.strategy(id);
        assertTrue(s.safeMode);
        assertEq(s.excessIndex, 0.8e18 - 1);
        assertEq(s.epoch, 1);

        // Deposits stop. Exits do not: a holder still takes their share of what is left.
        vm.expectRevert(CharterVault.SafeModeActive.selector);
        vm.prank(alice);
        vault.deposit(id, 1e18, type(uint256).max, type(uint256).max, alice);
        (, uint256 out1) = vault.withdraw(id, 400e18, 0, 0, address(this));
        assertEq(out1, FullMath.mulDiv(800e18 - 2, 400e18, 1_000e18));
    }

    function test_checkpoint_drawdownIsMeasuredFromThePeak() public {
        // After a close at 1.09, four bounties of 110 take 440 of 2,200. The epoch scores 0.8
        // and the index falls to 0.872: 20% below 1.09, exactly.
        uint256 id = _crashAfterAGain(110e18);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, 0.8e18);
        assertEq(closed.record.excessIndex, 0.872e18);
        Strategy memory s = views.strategy(id);
        assertEq(s.peakIndex, 1.09e18);
        assertFalse(s.safeMode);
    }

    function test_checkpoint_drawdownPastTheLimitFromThePeak_startsSafeMode() public {
        // One unit more per bounty. The index is still well above 0.8, so only the fall from
        // its peak of 1.09 explains safe mode.
        uint256 id = _crashAfterAGain(110e18 + 1);

        Closed memory closed = _checkpoint(id);

        assertEq(closed.record.excessIndex, 0.872e18 - 2);
        assertTrue(views.strategy(id).safeMode);
    }

    // ---------------------------------------------------------------------
    // Poke
    // ---------------------------------------------------------------------

    function test_poke_atTheLimit_changesNothing() public {
        uint256 id = _strategyB(100e18, 0, 1_000e18);
        _payOneBounty(id);
        _payOneBounty(id);
        Strategy memory before = views.strategy(id);

        vm.recordLogs();
        vault.poke(id);

        assertEq(_safeModeAnnouncements(), 0);
        assertEq(keccak256(abi.encode(views.strategy(id))), keccak256(abi.encode(before)), "nothing was written");
    }

    function test_poke_pastTheLimit_startsSafeModeWithoutClosingTheEpoch() public {
        uint256 id = _strategyB(100e18 + 1, 0, 1_000e18);
        _payOneBounty(id);
        _payOneBounty(id);
        Strategy memory before = views.strategy(id);

        // No epoch has run out: a breach does not have to wait for one.
        vm.expectEmit(address(vault));
        emit CharterVault.SafeModeEntered(id, alice);
        vm.prank(alice);
        vault.poke(id);

        Strategy memory s = views.strategy(id);
        assertTrue(s.safeMode);
        // Nothing else moved: the epoch is still open and the index is where the last close left it.
        before.safeMode = true;
        assertEq(keccak256(abi.encode(s)), keccak256(abi.encode(before)));
    }

    function test_poke_alreadyInSafeMode_announcesNothing() public {
        uint256 id = _strategyB(100e18 + 1, 0, 1_000e18);
        _payOneBounty(id);
        _payOneBounty(id);
        vault.poke(id);
        assertTrue(views.strategy(id).safeMode);

        vm.recordLogs();
        vault.poke(id);

        assertEq(_safeModeAnnouncements(), 0);
    }

    function test_poke_countsFeesNotYetCollected() public {
        uint256 id = _seededStrategy();
        _placeAroundReference(id, key);
        // The reference falls 6,000 ticks. Against holding, the position is down by more
        // than the charter's 20%.
        oracle.post(poolId, TickMath.getSqrtPriceAtTick(-6_000), MarketStatus.Open);

        uint256 snapshot = vm.snapshotState();
        vault.poke(id);
        assertTrue(views.strategy(id).safeMode, "without fees the limit is broken");
        vm.revertToState(snapshot);

        // With 300 quote tokens of fees waiting in the position, it is not.
        _donateQuote(key, 300e18);
        vault.poke(id);
        assertFalse(views.strategy(id).safeMode);
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    /// A fee is never worth more than the charter's share of what the strategy gained over
    /// holding, it falls short of that only by rounding, and the protocol takes its cut of it.
    function testFuzz_checkpoint_feeIsTheChartersShareOfTheGain(
        uint256 gain,
        uint16 feeBps,
        uint16 cutBps,
        uint256 extraShares
    ) public {
        gain = bound(gain, 0, 500e18);
        feeBps = uint16(bound(feeBps, 0, 3_000));
        cutBps = uint16(bound(cutBps, 0, 2_000));
        extraShares = bound(extraShares, 0, 4_000e18);
        protocolFee.setCut(treasury, cutBps);
        Charter memory c = _charter();
        c.performanceFeeBps = feeBps;
        uint256 id = _seeded(key, c, 1_000e18, 1_000e18);
        _placeAroundReference(id, key);
        if (gain != 0) _donateQuote(key, gain);

        // The fee is set aside by the next mark: the deposit's if there is one, the close's if
        // not. The architecture's arithmetic for that mark, step by step.
        Strategy memory before = views.strategy(id);
        uint256 supply = _shares(id).totalSupply();
        // At the fixture's price of 1 a token of either kind is worth one quote token.
        (uint256 waiting0, uint256 waiting1) = _feesWaiting(id, key);
        uint256 nav = views.navOf(id) + waiting0 + waiting1;
        uint256 hodl = before.start0 + before.start1;
        uint256 excess = FullMath.mulDiv(FullMath.mulDiv(nav, before.startSupply, supply), ONE, hodl);
        uint256 index = excess; // the first epoch starts from an index of 1
        uint256 feeShares;
        if (index > ONE) {
            uint256 cut = (index - ONE) * feeBps / BPS;
            feeShares = FullMath.mulDiv(supply, cut, index - cut);
            index -= cut;
        }

        if (extraShares != 0) {
            vm.prank(bob);
            vault.deposit(id, extraShares, type(uint256).max, type(uint256).max, bob);
            assertEq(views.strategy(id).feeEscrow, feeShares, "set aside before the new shares are priced");
        }
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);

        if (extraShares == 0) {
            assertEq(closed.excess, excess, "excess");
            assertEq(closed.record.excessIndex, index, "index");
        } else {
            // Measured again after the deposit, to within its rounding.
            assertApproxEqAbs(closed.excess, excess, 2, "excess");
            assertApproxEqAbs(closed.record.excessIndex, index, 2, "index");
        }
        assertEq(closed.record.feeShares, feeShares, "fee shares");
        assertEq(_shares(id).balanceOf(treasury), feeShares * cutBps / BPS, "the protocol's cut");
        assertEq(_shares(id).balanceOf(curator), feeShares - feeShares * cutBps / BPS, "the curator's part");

        // What the fee shares are worth, against the gain over holding for today's supply.
        uint256 holding = FullMath.mulDiv(hodl, supply, before.startSupply);
        uint256 gained = nav > holding ? nav - holding : 0;
        uint256 feeValue = FullMath.mulDiv(nav, feeShares, supply + feeShares);
        assertLe(feeValue * BPS, gained * feeBps, "never more than the charter's share of the gain");
        assertGe(feeValue * BPS + nav / 1e13 + 1e5, gained * feeBps, "and short of it only by rounding");
    }

    /// A strategy that only holds its tokens stays level whatever the price does and whoever
    /// comes and goes: no fee, no tier, no safe mode.
    function testFuzz_checkpoint_idleStrategyStaysLevel(int256 tickSeed, uint256 depositSeed, uint256 withdrawSeed)
        public
    {
        uint256 id = _seededStrategy();
        uint256 minted = bound(depositSeed, 1, 3_000e18);
        vm.prank(alice);
        vault.deposit(id, minted, type(uint256).max, type(uint256).max, alice);
        vm.prank(alice);
        vault.withdraw(id, bound(withdrawSeed, 1, minted), 0, 0, alice);
        skip(EPOCH);
        int24 tick = int24(bound(tickSeed, -6_000, 6_000));
        oracle.post(poolId, TickMath.getSqrtPriceAtTick(tick), MarketStatus.Open);

        Closed memory closed = _checkpoint(id);

        assertApproxEqAbs(closed.excess, ONE, 5, "level but for rounding");
        assertEq(closed.record.feeShares, 0);
        assertEq(closed.record.tier, 0);
        assertFalse(views.strategy(id).safeMode);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev A strategy on pool B that pays `bounty` for each directive and may run four an
    ///      epoch with no gap between them.
    function _strategyB(uint128 bounty, uint256 amount0, uint256 amount1) internal returns (uint256 id) {
        Charter memory c = _charter();
        c.executorBounty = bounty;
        c.minRebalanceInterval = 0;
        id = _seeded(keyB, c, amount0, amount1);
    }

    /// @dev A strategy that closes its first epoch 1% up, and the fee shares that close minted.
    function _closeAGainOfOnePercent() internal returns (uint256 id, uint256 feeShares) {
        id = _seededStrategy();
        _placeAroundReference(id, key);
        _earnUpTo(id, key, 2_020e18);
        _passAnEpoch(key);
        feeShares = _checkpoint(id).record.feeShares;
        assertEq(feeShares, uint256(2_000e18) * 0.001e18 / 1.009e18);
    }

    /// @dev A strategy whose first epoch ends worth exactly `worth`, which raises it to tier 1,
    ///      and whose second epoch pays one bounty of 0.21 tokens and does nothing else.
    function _secondEpochPayingABountyOf21Hundredths(uint256 worth) internal returns (Closed memory closed) {
        Charter memory c = _charter();
        c.executorBounty = 0.21e18;
        uint256 id = _seeded(key, c, 1_000e18, 1_000e18);
        _placeAroundReference(id, key);
        _earnUpTo(id, key, worth);
        _passAnEpoch(key);
        assertEq(_checkpoint(id).record.tier, 1, "raised by the first epoch");

        _payOneBounty(id);
        _passAnEpoch(key);
        closed = _checkpoint(id);
    }

    /// @dev A strategy on pool B that closes its first epoch 10% up, at an index of 1.09 after
    ///      the fee, then pays four bounties and reaches the end of its second epoch.
    function _crashAfterAGain(uint128 bounty) internal returns (uint256 id) {
        id = _strategyB(bounty, 1_000e18, 1_000e18);
        _placeAroundReference(id, keyB);
        _earnUpTo(id, keyB, 2_200e18);
        _passAnEpoch(keyB);
        assertEq(_checkpoint(id).record.excessIndex, 1.09e18);

        for (uint256 i; i < 4; ++i) {
            _payOneBounty(id);
        }
        _passAnEpoch(keyB);
    }

    /// @dev Replace the fixture's vault, hook and pool with ones deployed without a protocol
    ///      fee contract. The helpers act on whatever the fixture's variables point at.
    function _redeployWithoutAFeeContract() internal {
        address hookAddress = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG)
                ^ (0x5555 << 144)
        );
        vault = new CharterVaultHarness(
            manager, ICharterHook(hookAddress), factory, MIN_TIMELOCK, MIN_EPOCH, IProtocolFee(address(0))
        );
        views = CharterVaultViews(address(vault));
        deployCodeTo("CharterHook.sol:CharterHook", abi.encode(manager, address(vault)), hookAddress);
        hook = CharterHook(hookAddress);
        key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, TICK_SPACING, IHooks(hookAddress));
        poolId = key.toId();
        oracle.post(poolId, SQRT_PRICE_1_1, MarketStatus.Open);
        hook.createPool(key, SQRT_PRICE_1_1, _poolParams());
        _fund(address(this));
    }
}

/// @notice A stock at 100 USDC: the quote is token0 and has 6 decimals.
contract CharterEpochsUsdcQuoteTest is CharterEpochShapeTests {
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
        return (1_000e6, 10e18); // 1,000 USDC and 10 shares of stock
    }

    function test_checkpoint_absurdGain_stopsAtTheCeilingAndStillCloses() public {
        // A strategy worth 2 USDC is handed a thousand million million million USDC of fees.
        // Its return does not fit the index, which stops at its ceiling: the close must not
        // revert. Only a quote token of few decimals can get there, now that a first deposit
        // is worth at least one whole quote token: on an 18-decimal one the fees would not
        // fit a PoolManager balance.
        uint256 id = _seeded(key, _charter(), 1e6, 0.01e18);
        _placeAroundReference(id, key);
        MockERC20(Currency.unwrap(currency0)).mint(address(this), 1e27);
        _donateQuote(key, 1e27);
        _passAnEpoch(key);
        uint256 supply = _shares(id).totalSupply();

        Closed memory closed = _checkpoint(id);

        uint256 ceiling = type(uint128).max;
        uint256 cut = (ceiling - ONE) / 10;
        assertEq(closed.excess, ceiling);
        assertEq(closed.record.navPerShare, ceiling);
        assertEq(closed.record.excessIndex, ceiling - cut);
        assertEq(closed.record.feeShares, FullMath.mulDiv(supply, cut, ceiling - cut));

        // The next epoch closes as well.
        _passAnEpoch(key);
        closed = _checkpoint(id);
        assertEq(closed.epoch, 2);
        assertLe(closed.record.excessIndex, ceiling);
    }
}
