// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";

import {CharterVault} from "../src/CharterVault.sol";
import {CharterVaultBase} from "../src/base/CharterVaultBase.sol";
import {CharterDirectives} from "../src/libraries/CharterDirectives.sol";
import {Charter, Directive, MarketStatus, Position, Range, Strategy} from "../src/libraries/CharterTypes.sol";
import {CharterFixture} from "./utils/CharterFixture.sol";
import {MockSignerWallet} from "./utils/MockSignerWallet.sol";

/// @notice Signed directives: who may authorise a rebalance, when it may run, and where the
///         charter lets it place liquidity. The fixture's reference sits at tick 0.
contract CharterDirectivesTest is CharterFixture {
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    // `makeAddr("curator")`, which the fixture uses, is the address of this key.
    uint256 internal constant CURATOR_KEY = uint256(keccak256("curator"));
    uint256 internal constant STRANGER_KEY = uint256(keccak256("stranger"));
    uint256 internal constant BOUNTY = 1e18;
    uint256 internal constant MIN_GAP = 10 minutes;

    uint256 internal id;

    function setUp() public override {
        super.setUp();
        assertEq(vm.addr(CURATOR_KEY), curator, "fixture curator key");
        id = _createStrategy();
        vault.seed(id, 1_000e18, 1_000e18, address(this));
    }

    // ---------------------------------------------------------------------
    // Execution
    // ---------------------------------------------------------------------

    function test_execute_placesTheSignedRanges() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);

        vault.execute(d, signature);

        Position[] memory ps = views.positionsOf(id);
        assertEq(ps.length, 1);
        assertEq(ps[0].tickLower, -600);
        assertEq(ps[0].tickUpper, 600);
        assertGt(ps[0].liquidity, 0);
        assertEq(_managerLiquidity(id, -600, 600), ps[0].liquidity);
        Strategy memory s = views.strategy(id);
        assertEq(s.nonce, 1, "nonce used up");
        assertEq(s.lastRebalanceAt, block.timestamp);
        assertEq(s.rebalancesThisEpoch, 1);
    }

    function test_execute_paysAnyExecutorTheBountyInQuote() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);
        (uint256 held0, uint256 held1) = views.totalAmounts(id);
        uint256 bob0 = _balance(currency0, bob);
        uint256 bob1 = _balance(currency1, bob);

        vm.prank(bob);
        vault.execute(d, signature);

        // token1 is the quote. The executor gets the charter's bounty in it and nothing else.
        assertEq(_balance(currency1, bob) - bob1, BOUNTY);
        assertEq(_balance(currency0, bob), bob0);
        // Nothing was swapped: the strategy holds what it held, less the bounty and a unit of rounding.
        (uint256 after0, uint256 after1) = views.totalAmounts(id);
        assertLe(after0, held0);
        assertLe(after1, held1 - BOUNTY);
        assertApproxEqAbs(after0, held0, 2, "token0 conserved");
        assertApproxEqAbs(after1, held1 - BOUNTY, 2, "token1 conserved");
        _assertClaimsCoverIdle(id);
    }

    function test_execute_bountyIsCappedAtWhatTheStrategyHolds() public {
        // A strategy with half a quote token cannot pay a bounty of one.
        uint256 poor = _createStrategy();
        vault.seed(poor, 100e18, 0.5e18, address(this));
        Directive memory d = _directive();
        d.strategyId = poor;
        d.nonce = 0;
        d.ranges = _oneRange(60, 660); // above the price: holds token0 only
        bytes memory signature = _sign(d);
        uint256 bob1 = _balance(currency1, bob);

        vm.prank(bob);
        vault.execute(d, signature);

        assertEq(_balance(currency1, bob) - bob1, 0.5e18);
        assertEq(views.strategy(poor).idle1, 0);
        assertEq(views.positionsOf(poor).length, 1);
    }

    function test_execute_anEpochOfBounties_staysWithinThePoolLimit() public {
        // The costliest charter the pool accepts: four rebalances at 2.5 tokens are its ten.
        Charter memory c = _charter();
        c.executorBounty = 2.5e18;
        uint256 costly = vault.createStrategy(key, c, curator, "Costly", "CST");
        vault.seed(costly, 1_000e18, 1_000e18, address(this));
        uint256 curatorQuote = _balance(currency1, curator);

        // The curator runs their own directives as often as the charter allows.
        for (uint256 i; i < 4; ++i) {
            if (i != 0) skip(MIN_GAP);
            Directive memory d = _directiveFor(costly);
            bytes memory signature = _sign(d);
            vm.prank(curator);
            vault.execute(d, signature);
        }

        assertEq(_balance(currency1, curator) - curatorQuote, 10e18, "the pool's limit");
        skip(MIN_GAP);
        _expectRefusal(_directiveFor(costly), CharterDirectives.RebalanceLimitReached.selector);
        assertEq(_balance(currency1, curator) - curatorQuote, 10e18, "and no more this epoch");
    }

    function test_execute_emitsWhatRan() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);

        vm.recordLogs();
        vm.prank(bob);
        vault.execute(d, signature);

        Vm.Log memory log = _lastLog(
            keccak256(
                "DirectiveExecuted(uint256,uint64,address,int24,int24,uint256,(int24,int24,uint16,uint16)[],(int24,int24,uint128)[])"
            )
        );
        assertEq(uint256(log.topics[1]), id);
        assertEq(address(uint160(uint256(log.topics[2]))), bob);
        (
            uint64 nonce,
            int24 poolTick,
            int24 referenceTick,
            uint256 bounty,
            Range[] memory ranges,
            Position[] memory placed
        ) = abi.decode(log.data, (uint64, int24, int24, uint256, Range[], Position[]));
        assertEq(nonce, 0);
        assertEq(poolTick, 0);
        assertEq(referenceTick, 0);
        assertEq(bounty, BOUNTY);
        assertEq(ranges.length, 1);
        assertEq(ranges[0].tickUpper, 600);
        assertEq(placed.length, 1);
        assertEq(placed[0].liquidity, views.positionsOf(id)[0].liquidity);
    }

    function test_execute_withNoRanges_pullsEverythingIdle() public {
        _executeNext(_oneRange(-600, 600));
        skip(MIN_GAP);
        (uint256 held0, uint256 held1) = views.totalAmounts(id);

        _executeNext(new Range[](0));

        assertEq(views.positionsOf(id).length, 0);
        Strategy memory s = views.strategy(id);
        assertApproxEqAbs(s.idle0, held0, 2);
        assertApproxEqAbs(s.idle1, held1 - BOUNTY, 2);
    }

    function test_execute_unknownStrategy_reverts() public {
        Directive memory d = _directive();
        d.strategyId = id + 1;
        _expectRefusal(d, CharterVaultBase.UnknownStrategy.selector);
    }

    // ---------------------------------------------------------------------
    // Authority: charter, signature, nonce
    // ---------------------------------------------------------------------

    function test_execute_signedUnderAnotherCharter_reverts() public {
        Directive memory d = _directive();
        d.charterHash = keccak256("an earlier charter");
        _expectRefusal(d, CharterDirectives.CharterMismatch.selector);
    }

    function test_execute_signedBySomeoneElse_reverts() public {
        Directive memory d = _directive();
        bytes memory signature = _signWith(STRANGER_KEY, views.directiveDigest(d));
        vm.expectRevert(CharterDirectives.InvalidSignature.selector);
        vault.execute(d, signature);
    }

    function test_execute_alteredAfterSigning_reverts() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);
        d.ranges[0].tickUpper = 1200;
        vm.expectRevert(CharterDirectives.InvalidSignature.selector);
        vault.execute(d, signature);
    }

    function test_execute_signedForAnotherChain_reverts() public {
        Directive memory d = _directive();
        bytes memory signature = _signWith(CURATOR_KEY, _eip712Digest(d, block.chainid + 1, address(vault)));
        vm.expectRevert(CharterDirectives.InvalidSignature.selector);
        vault.execute(d, signature);
    }

    function test_execute_signedForAnotherVault_reverts() public {
        Directive memory d = _directive();
        bytes memory signature = _signWith(CURATOR_KEY, _eip712Digest(d, block.chainid, address(0xBEEF)));
        vm.expectRevert(CharterDirectives.InvalidSignature.selector);
        vault.execute(d, signature);
    }

    function test_directiveDigest_isTheEip712Digest() public view {
        Directive memory d;
        d.strategyId = 1;
        d.charterHash = bytes32(uint256(7));
        d.nonce = 3;
        d.validAfter = 1000;
        d.deadline = 2000;
        d.triggerTickLower = -120;
        d.triggerTickUpper = 240;
        d.ranges = new Range[](2);
        d.ranges[0] = Range(-600, 600, 6_000, 4_000);
        d.ranges[1] = Range(-1200, -600, 0, 5_000);

        // viem's `hashTypedData` gives this for the same directive on chain 31337 and the
        // verifying contract 0x…c0de, which anchors the hand-written reference below.
        assertEq(
            _eip712Digest(d, 31337, address(0xC0DE)),
            0x51e153390e862ae0c94c9dc45cc2c2d4265e9e9c424e5d59fe148eb0a9b4e576,
            "reference implementation"
        );
        assertEq(views.directiveDigest(d), _eip712Digest(d, block.chainid, address(vault)));
    }

    function test_execute_contractCurator_isCheckedThroughErc1271() public {
        uint256 ownerKey = uint256(keccak256("wallet owner"));
        MockSignerWallet wallet = new MockSignerWallet(vm.addr(ownerKey));
        uint256 walletStrategy = vault.createStrategy(key, _charter(), address(wallet), "Wallet", "WAL");
        vault.seed(walletStrategy, 100e18, 100e18, address(this));
        Directive memory d = _directive();
        d.strategyId = walletStrategy;
        d.nonce = 0;
        bytes32 digest = views.directiveDigest(d);

        bytes memory forged = _signWith(STRANGER_KEY, digest);
        vm.expectRevert(CharterDirectives.InvalidSignature.selector);
        vault.execute(d, forged);

        vault.execute(d, _signWith(ownerKey, digest));
        assertEq(views.positionsOf(walletStrategy).length, 1);
    }

    function test_execute_replayed_reverts() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);
        vault.execute(d, signature);
        skip(MIN_GAP);

        vm.expectRevert(CharterDirectives.NonceMismatch.selector);
        vault.execute(d, signature);
    }

    function test_execute_aheadOfTheNonce_reverts() public {
        Directive memory d = _directive();
        d.nonce = 1;
        _expectRefusal(d, CharterDirectives.NonceMismatch.selector);
    }

    function test_execute_oneOfMany_theFirstVoidsTheRest() public {
        // Two directives under one nonce: one for a lower price, one for the price as it is.
        Directive memory ifLower = _directive();
        ifLower.triggerTickLower = -100;
        ifLower.triggerTickUpper = -50;
        Directive memory asIs = _directive();
        asIs.triggerTickLower = -10;
        asIs.triggerTickUpper = 10;
        bytes memory signatureIfLower = _sign(ifLower);

        _expectRefusal(ifLower, CharterDirectives.TriggerNotMet.selector);
        _execute(asIs);

        // The price then falls into the other directive's band, but its nonce is spent.
        skip(MIN_GAP);
        oracle.post(poolId, TickMath.getSqrtPriceAtTick(-60), MarketStatus.Open);
        vm.expectRevert(CharterDirectives.NonceMismatch.selector);
        vault.execute(ifLower, signatureIfLower);
    }

    // ---------------------------------------------------------------------
    // Authority: time window and rate limits
    // ---------------------------------------------------------------------

    function test_execute_beforeItIsValid_reverts() public {
        Directive memory d = _directive();
        d.validAfter = uint64(block.timestamp + 1);
        _expectRefusal(d, CharterDirectives.NotYetValid.selector);
    }

    function test_execute_afterTheDeadline_reverts() public {
        Directive memory d = _directive();
        d.deadline = uint64(block.timestamp + 5 minutes);
        skip(5 minutes + 1);
        _expectRefusal(d, CharterDirectives.DirectiveExpired.selector);
    }

    function test_execute_atTheDeadline_runs() public {
        Directive memory d = _directive();
        d.deadline = uint64(block.timestamp + 5 minutes);
        skip(5 minutes);
        _execute(d);
        assertEq(views.strategy(id).nonce, 1);
    }

    function test_execute_beforeTheMinimumGap_reverts() public {
        _executeNext(_oneRange(-600, 600));
        skip(MIN_GAP - 1);
        _expectRefusal(_directive(), CharterDirectives.RebalanceTooSoon.selector);
    }

    function test_execute_atTheMinimumGap_runs() public {
        _executeNext(_oneRange(-600, 600));
        skip(MIN_GAP);
        _executeNext(_oneRange(-1200, 1200));
        assertEq(views.strategy(id).nonce, 2);
    }

    function test_execute_pastTheEpochLimit_reverts() public {
        _useUpTheEpoch();
        skip(MIN_GAP);
        _expectRefusal(_directive(), CharterDirectives.RebalanceLimitReached.selector);
    }

    function test_execute_afterTheEpochHasRunOut_staysLimitedUntilItIsClosed() public {
        _useUpTheEpoch();
        skip(1 days); // the charter's epoch length
        oracle.post(poolId, SQRT_PRICE_1_1, MarketStatus.Open);

        // Time alone starts no new epoch: someone has to close the old one.
        _expectRefusal(_directive(), CharterDirectives.RebalanceLimitReached.selector);
    }

    function test_execute_afterACheckpoint_countsFromZero() public {
        _useUpTheEpoch();
        skip(1 days); // the charter's epoch length
        oracle.post(poolId, SQRT_PRICE_1_1, MarketStatus.Open);
        vault.checkpoint(id);
        assertEq(views.strategy(id).rebalancesThisEpoch, 0, "the checkpoint resets the count");

        _executeNext(_oneRange(-600, 600));

        Strategy memory s = views.strategy(id);
        assertEq(s.rebalancesThisEpoch, 1);
        assertEq(s.epochStart, block.timestamp);
    }

    // ---------------------------------------------------------------------
    // Placement: reference, trigger, ranges, policy
    // ---------------------------------------------------------------------

    function test_execute_withoutAUsableReference_reverts() public {
        oracle.setStatus(poolId, MarketStatus.Unknown);
        _expectRefusal(_directive(), CharterVaultBase.ReferenceUnavailable.selector);
    }

    function test_execute_withAStaleReference_reverts() public {
        skip(2 hours); // the pool lets an open-market reference age one hour
        _expectRefusal(_directive(), CharterVaultBase.ReferenceStale.selector);
    }

    function test_execute_poolFarFromTheReference_reverts() public {
        vault.harnessRebalance(id, _oneRange(-600, 600));
        swap(key, true, -300e18, ZERO_BYTES);
        assertLt(_poolTick(), -100, "pool pushed past the charter's tolerance of 100 ticks");

        _expectRefusal(_directive(), CharterDirectives.SpotDeviationExceeded.selector);
    }

    function test_execute_referenceOutsideTheTriggerBand_reverts() public {
        Directive memory d = _directive();
        d.triggerTickLower = 50;
        d.triggerTickUpper = 150;
        _expectRefusal(d, CharterDirectives.TriggerNotMet.selector);
    }

    function test_execute_triggerBandIncludesItsEdges() public {
        Directive memory d = _directive();
        d.triggerTickLower = 0;
        d.triggerTickUpper = 0;
        _execute(d);
        assertEq(views.strategy(id).nonce, 1);
    }

    function test_execute_triggerReadsTheReference_notThePool() public {
        // A trader nudges the pool about 60 ticks down. The reference stays at tick 0.
        vault.harnessRebalance(id, _oneRange(-600, 600));
        swap(key, true, -100e18, ZERO_BYTES);
        int24 poolTick = _poolTick();
        assertLt(poolTick, -20);
        assertGt(poolTick, -100);

        // A band around the pool tick is not met...
        Directive memory aroundPool = _directive();
        aroundPool.triggerTickLower = poolTick - 5;
        aroundPool.triggerTickUpper = poolTick + 5;
        _expectRefusal(aroundPool, CharterDirectives.TriggerNotMet.selector);

        // ...and a band around the reference is, wherever the pool was pushed.
        Directive memory aroundReference = _directive();
        aroundReference.triggerTickLower = -5;
        aroundReference.triggerTickUpper = 5;
        _execute(aroundReference);
        assertEq(views.strategy(id).nonce, 1);
    }

    function test_execute_moreRangesThanTheCharterAllows_reverts() public {
        Directive memory d = _directive();
        d.ranges = new Range[](4); // the charter allows 3
        for (uint256 i; i < 4; ++i) {
            d.ranges[i] = Range(-600, 600, 2_500, 2_500);
        }
        _expectRefusal(d, CharterDirectives.TooManyRanges.selector);
    }

    function test_execute_rangeOffTheTickSpacing_reverts() public {
        Directive memory d = _directive();
        d.ranges = _oneRange(-590, 600);
        _expectRefusal(d, CharterDirectives.RangeMisaligned.selector);
    }

    function test_execute_rangeNarrowerThanTheCharterAllows_reverts() public {
        Directive memory d = _directive();
        d.ranges = _oneRange(0, 60); // the charter's narrowest is 120
        _expectRefusal(d, CharterDirectives.RangeWidthOutOfBounds.selector);
    }

    function test_execute_rangeWiderThanTheCharterAllows_reverts() public {
        Directive memory d = _directive();
        d.ranges = _oneRange(-6_600, 6_600); // the charter's widest is 12,000
        _expectRefusal(d, CharterDirectives.RangeWidthOutOfBounds.selector);
    }

    function test_execute_rangeEdgesOutOfOrder_reverts() public {
        Directive memory d = _directive();
        d.ranges = _oneRange(600, -600);
        _expectRefusal(d, CharterDirectives.RangeWidthOutOfBounds.selector);
    }

    function test_execute_rangeTooFarFromTheReference_reverts() public {
        Directive memory d = _directive();
        d.ranges = _oneRange(6_060, 6_660); // the charter's limit is 6,000 ticks
        _expectRefusal(d, CharterDirectives.RangeTooFar.selector);
    }

    function test_execute_rangeAtTheDistanceLimit_runs() public {
        Directive memory d = _directive();
        d.ranges = _oneRange(-6_600, -6_000);
        _execute(d);
        assertEq(views.positionsOf(id).length, 1);
    }

    function test_execute_budgetsAboveTheWholeInventory_reverts() public {
        Directive memory d = _directive();
        d.ranges = new Range[](2);
        d.ranges[0] = Range(-600, 600, 6_000, 5_000);
        d.ranges[1] = Range(-1200, 1200, 5_000, 5_000);
        _expectRefusal(d, CharterDirectives.BudgetExceeded.selector);
    }

    function test_execute_rejectedByThePoolPolicy_reverts() public {
        policy.setRejectsDirectives(true);
        _expectRefusal(_directive(), CharterDirectives.PolicyRejected.selector);
    }

    // ---------------------------------------------------------------------
    // Cancel
    // ---------------------------------------------------------------------

    function test_cancel_voidsOutstandingDirectives() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);

        vm.prank(curator);
        vault.cancel(id);

        assertEq(views.strategy(id).nonce, 1);
        vm.expectRevert(CharterDirectives.NonceMismatch.selector);
        vault.execute(d, signature);
    }

    function test_cancel_byAnyoneElse_reverts() public {
        vm.prank(alice);
        vm.expectRevert(CharterVault.OnlyCurator.selector);
        vault.cancel(id);
    }

    // ---------------------------------------------------------------------
    // Freeze
    // ---------------------------------------------------------------------

    function test_freeze_stopsDirectives() public {
        Directive memory d = _directive();
        bytes memory signature = _sign(d);

        vm.prank(curator);
        vault.freeze(id);

        assertTrue(views.strategy(id).safeMode);
        vm.expectRevert(CharterVault.SafeModeActive.selector);
        vault.execute(d, signature);
    }

    function test_freeze_stopsDeposits() public {
        vm.prank(curator);
        vault.freeze(id);

        vm.prank(alice);
        vm.expectRevert(CharterVault.SafeModeActive.selector);
        vault.deposit(id, 1e18, type(uint256).max, type(uint256).max, alice);
    }

    function test_freeze_leavesWithdrawalsOpen() public {
        _executeNext(_oneRange(-600, 600));
        uint256 shares = _shares(id).balanceOf(address(this));
        vm.prank(curator);
        vault.freeze(id);

        (uint256 out0, uint256 out1) = vault.withdraw(id, shares, 0, 0, address(this));

        assertGt(out0, 999e18);
        assertGt(out1, 998e18); // a bounty of one token was paid on the way in
    }

    function test_freeze_byAnyoneElse_reverts() public {
        vm.prank(alice);
        vm.expectRevert(CharterVault.OnlyCurator.selector);
        vault.freeze(id);
    }

    function test_freeze_twice_reverts() public {
        vm.startPrank(curator);
        vault.freeze(id);
        vm.expectRevert(CharterVault.SafeModeActive.selector);
        vault.freeze(id);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------
    // Fuzz
    // ---------------------------------------------------------------------

    /// Any directive inside the charter's bounds runs, places what it says and loses no tokens.
    function testFuzz_execute_insideTheCharter_runs(uint256 seed) public {
        Directive memory d = _directive();
        d.ranges = _rangesInsideTheCharter(seed);
        (uint256 held0, uint256 held1) = views.totalAmounts(id);

        _execute(d);

        Position[] memory ps = views.positionsOf(id);
        for (uint256 i; i < ps.length; ++i) {
            assertEq(_managerLiquidity(id, ps[i].tickLower, ps[i].tickUpper), _storedLiquidity(ps, i), "liquidity");
        }
        // One unit of rounding per token for each of at most three ranges.
        (uint256 after0, uint256 after1) = views.totalAmounts(id);
        assertLe(after0, held0);
        assertLe(after1, held1 - BOUNTY);
        assertApproxEqAbs(after0, held0, 3, "token0 conserved");
        assertApproxEqAbs(after1, held1 - BOUNTY, 3, "token1 conserved");
        _assertClaimsCoverIdle(id);
    }

    /// A directive that breaks one of the charter's range bounds is refused for that reason.
    function testFuzz_execute_outsideTheCharter_reverts(uint256 seed, uint8 breach) public {
        Directive memory d = _directive();
        d.ranges = _rangesInsideTheCharter(seed);
        Range memory first = d.ranges[0];
        bytes4 reason;
        breach = breach % 5;
        if (breach == 0) {
            first.tickUpper = first.tickLower + 60; // narrower than 120
            reason = CharterDirectives.RangeWidthOutOfBounds.selector;
        } else if (breach == 1) {
            first.tickUpper = first.tickLower + 12_060; // wider than 12,000
            reason = CharterDirectives.RangeWidthOutOfBounds.selector;
        } else if (breach == 2) {
            first.tickLower = int24(int256(bound(seed, 6_060, 9_000) / 60 * 60)); // more than 6,000 above the reference
            first.tickUpper = first.tickLower + 600;
            reason = CharterDirectives.RangeTooFar.selector;
        } else if (breach == 3) {
            first.tickLower += int24(int256(bound(seed, 1, 59))); // off the spacing of 60
            reason = CharterDirectives.RangeMisaligned.selector;
        } else {
            first.share0Bps = 10_001; // more than all of token0
            reason = CharterDirectives.BudgetExceeded.selector;
        }
        _expectRefusal(d, reason);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev A directive for `id` that passes every check as the fixture stands.
    function _directive() internal view returns (Directive memory d) {
        Strategy memory s = views.strategy(id);
        d.strategyId = id;
        d.charterHash = s.charterHash;
        d.nonce = s.nonce;
        d.validAfter = uint64(block.timestamp);
        d.deadline = uint64(block.timestamp + 30 minutes);
        d.triggerTickLower = -100;
        d.triggerTickUpper = 100;
        d.ranges = _oneRange(-600, 600);
    }

    /// @dev `_directive`, addressed to another strategy and its charter.
    function _directiveFor(uint256 strategyId) internal view returns (Directive memory d) {
        Strategy memory s = views.strategy(strategyId);
        d = _directive();
        d.strategyId = strategyId;
        d.charterHash = s.charterHash;
        d.nonce = s.nonce;
    }

    function _sign(Directive memory d) internal view returns (bytes memory) {
        return _signWith(CURATOR_KEY, views.directiveDigest(d));
    }

    function _signWith(uint256 privateKey, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    function _execute(Directive memory d) internal {
        vault.execute(d, _sign(d));
    }

    /// @dev Sign and run a fresh directive for `ranges` under the strategy's current nonce.
    function _executeNext(Range[] memory ranges) internal {
        Directive memory d = _directive();
        d.ranges = ranges;
        _execute(d);
    }

    /// @dev The curator signs `d` as it is, and the vault must refuse it for `reason`.
    function _expectRefusal(Directive memory d, bytes4 reason) internal {
        bytes memory signature = _sign(d);
        vm.expectRevert(reason);
        vault.execute(d, signature);
    }

    /// @dev Run the charter's four rebalances for one epoch, the minimum gap apart.
    function _useUpTheEpoch() internal {
        for (uint256 i; i < 4; ++i) {
            if (i != 0) skip(MIN_GAP);
            _executeNext(_oneRange(-600, 600));
        }
    }

    function _poolTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(poolId);
    }

    /// @dev One to three ranges inside the fixture charter's bounds around the reference at
    ///      tick 0: 120 to 12,000 wide, no further than 6,000 away, budgets within the whole.
    function _rangesInsideTheCharter(uint256 seed) internal pure returns (Range[] memory ranges) {
        uint256 count = bound(seed, 1, 3);
        ranges = new Range[](count);
        for (uint256 i; i < count; ++i) {
            int24 width = int24(int256(bound(_derive(seed, i, 0), 2, 200))) * 60;
            int24 lower = int24(bound(int256(_derive(seed, i, 1)), -(int256(width) + 6_000) / 60, 100)) * 60;
            ranges[i] = Range({
                tickLower: lower,
                tickUpper: lower + width,
                share0Bps: uint16(bound(_derive(seed, i, 2), 0, 10_000 / count)),
                share1Bps: uint16(bound(_derive(seed, i, 3), 0, 10_000 / count))
            });
        }
    }

    function _derive(uint256 seed, uint256 index, uint256 field) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, index, field)));
    }

    /// @dev Liquidity stored for the range of `ps[index]`. A directive may name a range twice,
    ///      which the PoolManager holds as one position.
    function _storedLiquidity(Position[] memory ps, uint256 index) internal pure returns (uint256 liquidity) {
        for (uint256 i; i < ps.length; ++i) {
            if (ps[i].tickLower == ps[index].tickLower && ps[i].tickUpper == ps[index].tickUpper) {
                liquidity += ps[i].liquidity;
            }
        }
    }

    function _lastLog(bytes32 signature) internal returns (Vm.Log memory) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == signature) return logs[i - 1];
        }
        revert("event not emitted");
    }

    /// @dev The EIP-712 digest of a directive, written out from the standard and not taken from
    ///      CharterDirectives, for any chain and verifying contract.
    function _eip712Digest(Directive memory d, uint256 chainId, address verifyingContract)
        internal
        pure
        returns (bytes32)
    {
        bytes32 rangeType = keccak256("Range(int24 tickLower,int24 tickUpper,uint16 share0Bps,uint16 share1Bps)");
        bytes32 directiveType = keccak256(
            "Directive(uint256 strategyId,bytes32 charterHash,uint64 nonce,uint64 validAfter,uint64 deadline,int24 triggerTickLower,int24 triggerTickUpper,Range[] ranges)Range(int24 tickLower,int24 tickUpper,uint16 share0Bps,uint16 share1Bps)"
        );
        bytes memory rangeHashes;
        for (uint256 i; i < d.ranges.length; ++i) {
            Range memory r = d.ranges[i];
            rangeHashes = bytes.concat(
                rangeHashes, keccak256(abi.encode(rangeType, r.tickLower, r.tickUpper, r.share0Bps, r.share1Bps))
            );
        }
        bytes32 structHash = keccak256(
            abi.encode(
                directiveType,
                d.strategyId,
                d.charterHash,
                d.nonce,
                d.validAfter,
                d.deadline,
                d.triggerTickLower,
                d.triggerTickUpper,
                keccak256(rangeHashes)
            )
        );
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Charter"),
                keccak256("1"),
                chainId,
                verifyingContract
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }
}
