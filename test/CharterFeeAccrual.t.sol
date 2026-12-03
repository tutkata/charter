// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {CharterReference} from "../src/libraries/CharterReference.sol";
import {CharterEpochs} from "../src/libraries/CharterEpochs.sol";
import {Charter, MarketStatus, Strategy} from "../src/libraries/CharterTypes.sol";
import {EpochFixture} from "./utils/EpochFixture.sol";

/// @notice The fee escrow: the performance fee on a gain is set aside when the gain is
///         measured, so that a share minted later does not pay for it, and is paid to the
///         curator only at a close, once the gain has lasted.
/// @dev Before 3 December the fee was minted at the close and diluted every share alike, so a
///      deposit made after a gain and before the close paid part of the fee on a gain it never
///      had. The first tests here are that case. The `test_limit_` tests record what the
///      escrow does not settle.
///
///      As in the epoch tests, a first deposit is worth 2,000 quote tokens and mints 2,000
///      shares, at a price of 1 where a token of either kind is worth one quote token. Gains
///      are donations the strategy earns as fees and costs are bounties. The charter takes a
///      10% performance fee, and the protocol a tenth of the fee shares.
contract CharterFeeAccrualTest is EpochFixture {
    using PoolIdLibrary for PoolKey;

    uint8 internal constant WAIT = 4;
    /// @dev The fee on a gain of 1% on 2,000 shares: 0.001 of an index at 1.01, which takes
    ///      minting 0.001 / 1.009 of the supply.
    uint256 internal constant FEE_ON_ONE_PERCENT = uint256(2_000e18) * 0.001e18 / 1.009e18;
    /// @dev Rounding in a deposit, a withdrawal and the mark, in a token's smallest units.
    uint256 internal constant DUST = 1e6;

    /// @dev A pool whose strategies may pay 1,000 tokens of bounties an epoch, so that exact
    ///      losses can be made. It has no fee wait.
    PoolKey internal keyB;
    /// @dev The same pool with a fee wait of four closes.
    PoolKey internal keyW;

    function setUp() public override {
        super.setUp();
        keyB = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook)));
        keyW = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 20, IHooks(address(hook)));
        CharterHook.PoolParams memory p = _poolParams();
        p.maxBountyPerEpoch = 1_000e18;
        oracle.post(keyB.toId(), SQRT_PRICE_1_1, MarketStatus.Open);
        hook.createPool(keyB, SQRT_PRICE_1_1, p);
        p.feeWaitEpochs = WAIT;
        oracle.post(keyW.toId(), SQRT_PRICE_1_1, MarketStatus.Open);
        hook.createPool(keyW, SQRT_PRICE_1_1, p);
    }

    // ---------------------------------------------------------------------
    // Setting the fee aside
    // ---------------------------------------------------------------------

    function test_poke_afterAGain_setsTheFeeAsideAndPaysNoOne() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_020e18);

        vm.expectEmit(address(vault));
        emit CharterEpochs.FeeAccrued(id, FEE_ON_ONE_PERCENT, 0, FEE_ON_ONE_PERCENT);
        vault.poke(id);

        Strategy memory s = views.strategy(id);
        assertEq(s.feeEscrow, FEE_ON_ONE_PERCENT);
        assertEq(_shares(id).balanceOf(address(vault)), FEE_ON_ONE_PERCENT, "the vault holds the escrow");
        assertEq(_shares(id).totalSupply(), 2_000e18 + FEE_ON_ONE_PERCENT);
        assertEq(_shares(id).balanceOf(curator), 0, "nothing is paid before a close");
        assertEq(_shares(id).balanceOf(treasury), 0);
        assertEq(s.accrualMark, 1.009e18, "a share is worth 1.009 with the escrow in the supply");
        assertEq(s.epoch, 0, "the epoch is still open");
        // The record is restated for the shares minted: the level a fee is due above is
        // where it was, 1 before the escrow, in shares that are each worth 1.009 / 1.01 of that.
        assertEq(s.highWaterMark, uint256(1e18) * 1.009e18 / 1.01e18 + 1);
        assertEq(s.peakIndex, s.highWaterMark);
        assertEq(s.startSupply, 2_000e18 + FEE_ON_ONE_PERCENT, "the epoch still reads 1% up");

        // A second mark at the same value finds nothing to do.
        bytes32 state = keccak256(abi.encode(s));
        vm.recordLogs();
        vault.poke(id);
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(keccak256(abi.encode(views.strategy(id))), state, "nothing was written");
    }

    function test_checkpoint_afterAMark_paysTheEscrowOnce() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_020e18);
        vault.poke(id);
        _passAnEpoch(keyB);

        Closed memory closed = _checkpoint(id);

        // The same close as without the poke: the fee the one mark at the close would mint.
        assertEq(closed.excess, 1.01e18, "the epoch's result is before any fee");
        assertEq(closed.record.feeShares, FEE_ON_ONE_PERCENT);
        assertApproxEqAbs(closed.record.excessIndex, 1.009e18, 1);
        assertEq(closed.record.tier, 1);
        Strategy memory s = views.strategy(id);
        assertEq(s.feeEscrow, 0);
        assertEq(_shares(id).balanceOf(address(vault)), 0);
        assertEq(_shares(id).balanceOf(treasury), FEE_ON_ONE_PERCENT / 10);
        assertEq(_shares(id).balanceOf(curator), FEE_ON_ONE_PERCENT - FEE_ON_ONE_PERCENT / 10);
        assertEq(_shares(id).totalSupply(), 2_000e18 + FEE_ON_ONE_PERCENT, "paying the escrow mints nothing");

        // The next close has no gain to pay for.
        _passAnEpoch(keyB);
        assertEq(_checkpoint(id).record.feeShares, 0);
        assertEq(_shares(id).totalSupply(), 2_000e18 + FEE_ON_ONE_PERCENT);
    }

    function test_poke_withoutAPerformanceFee_setsNothingAside() public {
        Charter memory c = _charter();
        c.performanceFeeBps = 0;
        uint256 id = _seeded(keyB, c, 1_000e18, 1_000e18);
        _gainTo(id, keyB, 2_020e18);

        vault.poke(id);

        Strategy memory s = views.strategy(id);
        assertEq(s.feeEscrow, 0);
        assertEq(_shares(id).totalSupply(), 2_000e18);
        assertEq(s.accrualMark, 1.01e18);
        assertEq(s.highWaterMark, ONE, "the high-water mark moves at a close");
    }

    // ---------------------------------------------------------------------
    // A deposit after a gain
    // ---------------------------------------------------------------------

    /// The review finding of 3 December. A strategy worth 2,000 gains 10%, and before the
    /// close someone deposits ten times as much. The fee is 10% of the 200 gained: 20.
    ///
    /// Minted at the close and spread over every share, as it was, that fee would have been
    /// 0.01 / 1.1 of all 24,200 in the strategy: 220, of which 200 from the late deposit.
    function test_deposit_afterAGain_paysNoFeeOnIt() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_200e18);
        uint256 fee = uint256(2_000e18) * 0.01e18 / 1.09e18;

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, 20_000e18);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, 20_000e18, quoted0, quoted1, alice);

        assertEq(paid0, quoted0, "the quote counts the fee set aside");
        assertEq(paid1, quoted1);
        assertEq(views.strategy(id).feeEscrow, fee, "the deposit's mark set the fee aside first");
        // She buys in at 1.09 a share, the price with the fee already taken out, not at 1.1.
        assertApproxEqAbs(paid0 + paid1, 21_800e18, DUST);

        _passAnEpoch(keyB);
        Closed memory closed = _checkpoint(id);
        assertEq(closed.record.feeShares, fee);
        // The fee shares are worth the 20, and no more.
        assertApproxEqAbs(_worth(id, fee), 20e18, DUST);

        // She leaves with what she brought.
        uint256 back = _exit(id, alice);
        assertLe(back, paid0 + paid1, "rounding is against her");
        assertApproxEqAbs(back, paid0 + paid1, DUST, "the late deposit paid no fee");
        // The holder who had the gain paid all of it: 2,200 less 20.
        assertApproxEqAbs(_exit(id, address(this)), 2_180e18, DUST, "the first holder paid the whole fee");
    }

    function test_deposit_afterAGain_thenPaysTheFeeOnItsOwnGain() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_200e18);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, 2_000e18, type(uint256).max, type(uint256).max, alice);
        assertApproxEqAbs(paid0 + paid1, 2_180e18, DUST, "2,000 shares at 1.09");

        // The strategy, now worth 4,380, gains another 10%.
        _gainTo(id, keyB, 4_818e18);
        _passAnEpoch(keyB);
        _checkpoint(id);

        // Her 2,180 gained 218, and she pays 10% of that: 21.8.
        assertApproxEqAbs(_exit(id, alice), 2_376.2e18, DUST, "she pays on her own gain");
        // The first holder holds as many shares, and paid the 20 on the first gain as well.
        assertApproxEqAbs(_exit(id, address(this)), 2_376.2e18, DUST);
    }

    function test_previewDeposit_countsTheMarkTheDepositStartsWith() public {
        uint256 id = _strategy(keyB, 2.02e18);
        _gainTo(id, keyB, 2_020e18);

        // A mark that will mint escrow: 1,000 shares cost 1,009, not the 1,010 they would at
        // today's supply.
        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, 1_000e18);
        assertApproxEqAbs(quoted0 + quoted1, 1_009e18, DUST);
        _assertDepositTakes(id, 1_000e18, quoted0, quoted1);
        uint256 escrow = views.strategy(id).feeEscrow;
        assertEq(escrow, FEE_ON_ONE_PERCENT);

        // A mark that will burn escrow: four bounties give back part of the gain.
        _fourBounties(id);
        (quoted0, quoted1) = views.previewDeposit(id, 1_000e18);
        _assertDepositTakes(id, 1_000e18, quoted0, quoted1);
        assertLt(views.strategy(id).feeEscrow, escrow, "the deposit's mark burned escrow first");
    }

    /// A pool's policy may forbid marks, as a market-hours policy does while a market is
    /// closed. A deposit's mark closes nothing and tests nothing, so it still runs: deposits
    /// wait on the reference exactly as they did before, and the fee is set aside all the same.
    function test_deposit_whileThePolicyForbidsMarks_stillSetsTheFeeAside() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_020e18);
        policy.setForbidsCheckpoints(true);

        vm.expectRevert(CharterEpochs.MarkNotAllowed.selector);
        vault.poke(id);

        (uint256 quoted0, uint256 quoted1) = views.previewDeposit(id, 1_000e18);
        _assertDepositTakes(id, 1_000e18, quoted0, quoted1);
        assertEq(views.strategy(id).feeEscrow, FEE_ON_ONE_PERCENT);
        assertApproxEqAbs(quoted0 + quoted1, 1_009e18, DUST);
    }

    /// A deposit's mark sets the fee aside and does nothing else. Safe mode is started by a
    /// poke or a close, as it was before a deposit made a mark.
    function test_deposit_pastTheDrawdownLimit_doesNotStartSafeMode() public {
        // Two bounties of a little over 100 take more than the charter's 20% of 1,000.
        Charter memory c = _charter();
        c.executorBounty = 100e18 + 1;
        c.minRebalanceInterval = 0;
        uint256 id = _seeded(keyB, c, 0, 1_000e18);
        _payOneBounty(id);
        _payOneBounty(id);
        Strategy memory before = views.strategy(id);

        vm.prank(alice);
        vault.deposit(id, 1e18, type(uint256).max, type(uint256).max, alice);

        Strategy memory s = views.strategy(id);
        assertFalse(s.safeMode, "the deposit's mark tests no limit");
        assertEq(s.epoch, before.epoch, "and closes no epoch");
        assertEq(s.epochStart, before.epochStart);
        vault.poke(id);
        assertTrue(views.strategy(id).safeMode, "a poke does");
    }

    function testFuzz_deposit_afterAGain_isNotChargedForIt(uint256 gain, uint256 shares) public {
        gain = bound(gain, 1e12, 2_000e18);
        shares = bound(shares, 1e15, 100_000e18);
        uint256 id = _strategy(keyB, 1e18);
        _placeAroundReference(id, keyB);
        _donateQuote(keyB, gain);

        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, shares, type(uint256).max, type(uint256).max, alice);
        _passAnEpoch(keyB);
        _checkpoint(id);

        uint256 back = _exit(id, alice);
        assertLe(back, paid0 + paid1);
        assertApproxEqAbs(back, paid0 + paid1, DUST, "a deposit after the gain paid for it");
    }

    // ---------------------------------------------------------------------
    // A gain given back
    // ---------------------------------------------------------------------

    function test_poke_gainGivenBack_burnsTheEscrow() public {
        // Four bounties of 5.05 take 20.2: the 20 gained and a little more.
        uint256 id = _strategy(keyB, 5.05e18);
        _gainTo(id, keyB, 2_020e18);
        vault.poke(id);
        _fourBounties(id);

        vm.expectEmit(address(vault));
        emit CharterEpochs.FeeAccrued(id, 0, FEE_ON_ONE_PERCENT, 0);
        vault.poke(id);

        Strategy memory s = views.strategy(id);
        assertEq(s.feeEscrow, 0);
        assertEq(_shares(id).balanceOf(address(vault)), 0);
        assertEq(_shares(id).totalSupply(), 2_000e18, "the shares set aside are gone");
        // The record is back where it was before the gain.
        assertApproxEqAbs(s.highWaterMark, ONE, 2);
        assertApproxEqAbs(s.accrualMark, ONE, 2);
        assertApproxEqAbs(s.startSupply, 2_000e18, 2);

        _passAnEpoch(keyB);
        Closed memory closed = _checkpoint(id);
        assertEq(closed.record.feeShares, 0, "no fee on a gain that did not last");
        assertApproxEqAbs(closed.excess, 0.9999e18, 2);
        assertApproxEqAbs(closed.record.excessIndex, 0.9999e18, 2);
        assertEq(_shares(id).balanceOf(curator), 0);
        assertApproxEqAbs(_exit(id, address(this)), 1_999.8e18, DUST, "the holder keeps all that is left");
    }

    function test_poke_gainPartlyGivenBack_keepsTheFeeOnWhatStands() public {
        // Four bounties of 2.02 take 8.08 of the 20 gained. What stands is a gain of 0.596%.
        uint256 id = _strategy(keyB, 2.02e18);
        _gainTo(id, keyB, 2_020e18);
        vault.poke(id);
        _fourBounties(id);

        vault.poke(id);

        // The escrow is what one mark at 1.00596 would have set aside: 0.000596 of the index.
        uint256 fee = uint256(2_000e18) * 0.000596e18 / 1.005364e18;
        assertApproxEqAbs(views.strategy(id).feeEscrow, fee, DUST);
        assertApproxEqAbs(views.strategy(id).accrualMark, 1.005364e18, 10);

        _passAnEpoch(keyB);
        Closed memory closed = _checkpoint(id);
        assertApproxEqAbs(closed.record.feeShares, fee, DUST);
        assertApproxEqAbs(closed.record.excessIndex, 1.005364e18, 10);
        assertApproxEqAbs(closed.excess, 1.00596e18, 10);
        assertEq(views.strategy(id).feeEscrow, 0);
    }

    // ---------------------------------------------------------------------
    // Leaving
    // ---------------------------------------------------------------------

    function test_withdraw_afterAMark_leavesTheFeeBehind() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_020e18);
        vault.poke(id);

        // The holder takes 2,018: the 2,020 less the fee of 2, which stays in the vault.
        assertApproxEqAbs(_exit(id, address(this)), 2_018e18, DUST);

        _passAnEpoch(keyB);
        Closed memory closed = _checkpoint(id);
        assertEq(closed.record.feeShares, FEE_ON_ONE_PERCENT, "the curator is paid for the gain all the same");
        assertApproxEqAbs(_exit(id, curator) + _exit(id, treasury), 2e18, DUST);
    }

    function test_withdraw_withEscrowOutstanding_readsNoOracle() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_020e18);
        vault.poke(id);
        // The oracle loses the market, and the policy forbids marks as well.
        oracle.post(keyB.toId(), SQRT_PRICE_1_1, MarketStatus.Unknown);
        policy.setForbidsCheckpoints(true);
        vm.expectRevert(CharterReference.ReferenceUnavailable.selector);
        views.previewDeposit(id, 1e18);

        vm.expectRevert(CharterReference.ReferenceUnavailable.selector);
        vault.poke(id);
        vm.expectRevert(CharterReference.ReferenceUnavailable.selector);
        vm.prank(alice);
        vault.deposit(id, 1e18, type(uint256).max, type(uint256).max, alice);

        // The exit pays the holder's part of everything, with the escrow in the supply.
        assertApproxEqAbs(_exit(id, address(this)), 2_018e18, DUST);
    }

    /// What the escrow does not settle. A mark is what sets the fee aside, and a withdrawal
    /// makes none, because it must never wait on an oracle. A holder who leaves after a gain
    /// and before any mark takes the whole gain. Anyone may poke, and the curator has the
    /// reason to: `test_withdraw_afterAMark_leavesTheFeeBehind` is the same exit after one.
    function test_limit_withdrawBeforeAnyMark_paysNoFee() public {
        uint256 id = _strategy(keyB, 1e18);
        _gainTo(id, keyB, 2_020e18);

        assertApproxEqAbs(_exit(id, address(this)), 2_020e18, DUST, "the whole gain, with no fee");

        _passAnEpoch(keyB);
        assertEq(_checkpoint(id).record.feeShares, 0);
        assertEq(_shares(id).balanceOf(curator), 0);
    }

    /// What the escrow does not settle. The escrow is one pool for every share, not an account
    /// for each holder. When a gain is given back, what is kept is in proportion to how far the
    /// index still stands above the high-water mark, whoever the gain belonged to.
    ///
    /// A strategy gains 1% and Alice joins, doubling it. It gains another 1%, which is marked,
    /// and gives that back. The fee due is 2: 10% of the first holder's 20, and nothing from
    /// Alice, who ends where she began. The escrow keeps 3. Each of them pays about 0.5 too
    /// much, and the curator is paid 1 for a gain that did not last: a quarter of the fee the
    /// second 1% would have earned had it stayed.
    ///
    /// Minted at the close, as before, the fee would have been 4, 2 from each. So Alice is
    /// better off than she was and the first holder is worse off, by that 0.5. The most it can
    /// be is a quarter of the fee on the whole run above the high-water mark, when the deposit
    /// is large, comes halfway up, and the run falls back to where it came in.
    function test_limit_runUpGivenBack_isPartlyPaidForByEveryHolder() public {
        uint256 id = _strategy(keyB, 10.095e18);
        _gainTo(id, keyB, 2_020e18);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, 2_000e18, type(uint256).max, type(uint256).max, alice);
        assertApproxEqAbs(paid0 + paid1, 2_018e18, DUST);

        _gainTo(id, keyB, 4_078.38e18);
        vault.poke(id);
        _fourBounties(id); // 40.38: the second 1%, exactly
        _passAnEpoch(keyB);
        uint256 feeShares = _checkpoint(id).record.feeShares;

        emit log_named_decimal_uint("fee paid, where 2 was due", _worth(id, feeShares), 18);
        assertApproxEqAbs(_worth(id, feeShares), 3e18, 0.05e18);
        uint256 lost = paid0 + paid1 - _exit(id, alice);
        emit log_named_decimal_uint("the late depositor paid, where 0 was due", lost, 18);
        assertApproxEqAbs(lost, 0.5e18, 0.05e18);
        uint256 firstPaid = 2_020e18 - _exit(id, address(this));
        emit log_named_decimal_uint("the first holder paid, where 2 was due", firstPaid, 18);
        assertApproxEqAbs(firstPaid, 2.5e18, 0.05e18);
    }

    // ---------------------------------------------------------------------
    // With a fee wait
    // ---------------------------------------------------------------------

    function test_wait_depositDuringTheWait_paysNoFeeOnTheEarlierGain() public {
        uint256 id = _strategy(keyW, 1e18);
        _gainTo(id, keyW, 2_020e18);
        _passAnEpoch(keyW);
        Closed memory closed = _checkpoint(id);

        // The first close sets the fee aside and pays none of it: the gain has not lasted yet.
        assertEq(closed.record.feeShares, 0);
        assertEq(closed.record.excessIndex, 1.009e18, "the index is net of the fee in escrow");
        assertEq(views.strategy(id).feeEscrow, FEE_ON_ONE_PERCENT);
        assertEq(_shares(id).balanceOf(curator), 0);

        // Alice joins during the wait, at 1.009 a share.
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, 2_000e18, type(uint256).max, type(uint256).max, alice);
        assertApproxEqAbs(paid0 + paid1, 2_018e18, DUST);

        // Three more closes leave the gain inside the wait. The fifth finds that it lasted.
        for (uint256 i; i < 3; ++i) {
            _passAnEpoch(keyW);
            assertEq(_checkpoint(id).record.feeShares, 0, "still waiting");
        }
        _passAnEpoch(keyW);
        closed = _checkpoint(id);
        assertEq(closed.record.feeShares, FEE_ON_ONE_PERCENT, "paid once it has outlasted the wait");
        assertEq(views.strategy(id).feeEscrow, 0);

        // Paying it out of escrow takes nothing from her.
        assertApproxEqAbs(_exit(id, alice), paid0 + paid1, DUST, "the deposit made during the wait paid no fee");
        assertApproxEqAbs(_exit(id, address(this)), 2_018e18, DUST, "the first holder paid the 2");
    }

    function test_wait_gainGivenBackDuringTheWait_burnsTheEscrow() public {
        uint256 id = _strategy(keyW, 5.05e18);
        _gainTo(id, keyW, 2_020e18);
        _passAnEpoch(keyW);
        _checkpoint(id);
        assertEq(views.strategy(id).feeEscrow, FEE_ON_ONE_PERCENT);

        // The second epoch gives the gain back.
        _fourBounties(id);
        _passAnEpoch(keyW);
        Closed memory closed = _checkpoint(id);

        assertEq(closed.record.feeShares, 0);
        assertEq(views.strategy(id).feeEscrow, 0, "burned, not paid");
        assertEq(_shares(id).totalSupply(), 2_000e18);
        assertEq(_shares(id).balanceOf(curator), 0);
        for (uint256 i; i < 6; ++i) {
            _passAnEpoch(keyW);
            assertEq(_checkpoint(id).record.feeShares, 0, "nothing is paid later either");
        }
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev A strategy on `k` worth 2,000, which pays `bounty` for each directive and may run
    ///      four an epoch with no gap between them.
    function _strategy(PoolKey memory k, uint128 bounty) internal returns (uint256 id) {
        Charter memory c = _charter();
        c.executorBounty = bounty;
        c.minRebalanceInterval = 0;
        id = _seeded(k, c, 1_000e18, 1_000e18);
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

    /// @dev `who` redeems everything they hold. Returns its worth in quote tokens: at a price
    ///      of 1, the two amounts added.
    function _exit(uint256 id, address who) internal returns (uint256 worth) {
        uint256 balance = _shares(id).balanceOf(who);
        vm.prank(who);
        (uint256 amount0, uint256 amount1) = vault.withdraw(id, balance, 0, 0, who);
        worth = amount0 + amount1;
    }

    /// @dev What `shares` of a strategy are worth in quote tokens at the reference, fees not
    ///      yet collected left out.
    function _worth(uint256 id, uint256 shares) internal view returns (uint256) {
        return views.navOf(id) * shares / _shares(id).totalSupply();
    }
}
