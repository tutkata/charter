// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {CharterVault} from "../src/CharterVault.sol";
import {CharterShares} from "../src/CharterShares.sol";
import {CharterDirectives} from "../src/libraries/CharterDirectives.sol";
import {CharterMath} from "../src/libraries/CharterMath.sol";
import {Charter, Directive, MarketStatus, Range, Strategy} from "../src/libraries/CharterTypes.sol";
import {EpochFixture} from "./utils/EpochFixture.sol";

/// @notice Evidence for what Charter claims, on fees earned from real trades.
/// @dev The epoch tests make gains by donation so that the arithmetic can be checked against
///      round numbers. These tests do the opposite: traders swap, an arbitrageur keeps the pool
///      at the reference, and curators act through signed directives. Their assertions are
///      therefore inequalities, and each test logs the figures it measured (run with -vv).
///
///      A test named `test_claim_` carries a control: the same situation with the defence
///      taken away, in which the attack works. A test named `test_limit_` records something
///      Charter does not prevent.
///
///      The pool is the fixture's: two 18-decimal tokens at price 1, token1 as quote, a 0.30%
///      swap fee. Every valuation below is at the reference price.
contract CharterEvidenceTest is EpochFixture {
    using StateLibrary for IPoolManager;

    uint256 internal constant CAREFUL_KEY = uint256(keccak256("careful curator"));
    uint256 internal constant RECKLESS_KEY = uint256(keccak256("reckless curator"));
    /// @dev The fixture policy's swap fee, in pips.
    uint256 internal constant FEE_PIPS = 3000;

    address internal carefulCurator;
    address internal recklessCurator;

    function setUp() public override {
        super.setUp();
        carefulCurator = vm.addr(CAREFUL_KEY);
        recklessCurator = vm.addr(RECKLESS_KEY);
        assertEq(policy.fee(), FEE_PIPS, "fixture swap fee");
    }

    // ---------------------------------------------------------------------
    // The scenario: two curators, one pool, the same market
    // ---------------------------------------------------------------------

    /// Two curators run strategies on one pool under the same charter, through a market that
    /// rises 5% and falls back. One keeps a wide range and re-centres it. The other keeps the
    /// narrowest range the charter allows and then chases the price. The record tells them
    /// apart, pays only the first, stops the second, and its depositor still gets out.
    function test_scenario_twoCuratorsOnePool() public {
        Charter memory c = _charter();
        c.maxDrawdownBps = 400; // a strategy stops once it has fallen 4% against holding
        uint256 careful = _open(carefulCurator, c, alice, "Careful", "CARE");
        uint256 reckless = _open(recklessCurator, c, bob, "Reckless", "RECK");

        // A range narrower than the charter allows is refused by name.
        (Directive memory tooNarrow, bytes memory signature) = _signed(RECKLESS_KEY, reckless, _oneRange(0, 60));
        vm.expectRevert(CharterDirectives.RangeWidthOutOfBounds.selector);
        vm.prank(executor);
        vault.execute(tooNarrow, signature);

        // Both place everything around the price: 12% either side, and 1.2% either side.
        _executeAs(CAREFUL_KEY, careful, _oneRange(-1200, 1200));
        _executeAs(RECKLESS_KEY, reckless, _oneRange(-120, 120));

        // Epoch 1. The market rises 5%, which leaves the narrow range behind, and traders
        // then trade back and forth at the new price.
        skip(2 hours);
        _moveMarketTo(480);
        _noise(20, 200e18);
        _passAnEpoch(key);

        Closed memory careful1 = _checkpoint(careful);
        Closed memory reckless1 = _checkpoint(reckless);

        assertGt(careful1.excess, ONE + 1e14, "the wide range beat holding");
        assertGt(careful1.record.feeShares, 0, "and its curator is paid");
        assertEq(careful1.record.tier, 1, "and its capacity doubles");
        assertLt(reckless1.excess, ONE - 1e14, "the narrow range trailed holding");
        assertEq(reckless1.record.feeShares, 0, "so its curator is paid nothing");
        assertEq(reckless1.record.tier, 0);
        assertFalse(views.strategy(reckless).safeMode, "one bad epoch is inside the 4% limit");

        // Epoch 2. The careful curator re-centres on the new price. The reckless one puts
        // everything into bids just under it. Both directives fit the charter and both run.
        _executeAs(CAREFUL_KEY, careful, _oneRange(-720, 1680));
        _executeAs(RECKLESS_KEY, reckless, _oneRange(240, 480));
        skip(2 hours);
        _moveMarketTo(0);

        // The fall fills every bid and carries on down. Anyone can now test the drawdown
        // limit, without waiting for the epoch to end.
        vm.prank(alice);
        vault.poke(reckless);
        Strategy memory frozen = views.strategy(reckless);
        assertTrue(frozen.safeMode, "the second loss broke the drawdown limit");
        assertEq(frozen.epoch, 1, "a poke does not close the epoch");

        // The frozen strategy takes no more directives. Its liquidity stays where it was.
        (Directive memory late, bytes memory lateSignature) = _signed(RECKLESS_KEY, reckless, _oneRange(-120, 120));
        vm.expectRevert(CharterVault.SafeModeActive.selector);
        vm.prank(executor);
        vault.execute(late, lateSignature);

        // The careful strategy goes on earning from the trades that follow. They are smaller
        // this time and stay below the frozen strategy's range, which earns nothing from them.
        _noise(40, 100e18);
        _passAnEpoch(key);

        Closed memory careful2 = _checkpoint(careful);
        Closed memory reckless2 = _checkpoint(reckless);

        assertGt(careful2.excess, ONE + 1e14, "the careful strategy beat holding again");
        assertEq(careful2.record.tier, 2);
        assertGt(careful2.record.excessIndex, careful1.record.excessIndex, "its index rose");
        assertGt(careful2.record.feeShares, 0, "a second fee, on the gain above the old mark");
        assertLt(reckless2.record.excessIndex, 0.96e18, "the reckless index closed below the limit");
        assertEq(reckless2.record.feeShares, 0);
        assertTrue(views.strategy(reckless).safeMode, "and it is still frozen");

        // Its depositor leaves with everything that is there. He put in 2,000.
        uint256 bobShares = _shares(reckless).balanceOf(bob);
        vm.prank(bob);
        (uint256 out0, uint256 out1) = vault.withdraw(reckless, bobShares, 0, 0, bob);
        uint256 exitValue = _valueAtReference(out0, out1);
        assertEq(_shares(reckless).balanceOf(bob), 0);
        assertLt(exitValue, 1_960e18, "he lost more than 2%");
        assertGt(exitValue, 1_900e18, "and less than 5%");

        CharterShares careShares = _shares(careful);
        assertEq(
            careShares.balanceOf(carefulCurator) + careShares.balanceOf(treasury),
            uint256(careful1.record.feeShares) + careful2.record.feeShares,
            "fee shares went to the careful curator and the protocol"
        );
        assertEq(_shares(reckless).balanceOf(recklessCurator), 0, "the reckless curator earned nothing");
        assertGt(careful2.record.navPerShare, ONE, "a careful share is worth more than the 1 it cost");
        _assertClaimsCoverIdle(careful);
        _assertClaimsCoverIdle(reckless);

        emit log_named_decimal_uint("careful  epoch 1 excess over holding", careful1.excess, 18);
        emit log_named_decimal_uint("careful  epoch 2 excess over holding", careful2.excess, 18);
        emit log_named_decimal_uint("careful  index after two epochs     ", careful2.record.excessIndex, 18);
        emit log_named_decimal_uint("careful  value of one share         ", careful2.record.navPerShare, 18);
        emit log_named_decimal_uint("careful  fee shares, both epochs    ", careShares.totalSupply() - 2_000e18, 18);
        emit log_named_decimal_uint("reckless epoch 1 excess over holding", reckless1.excess, 18);
        emit log_named_decimal_uint("reckless epoch 2 excess over holding", reckless2.excess, 18);
        emit log_named_decimal_uint("reckless index after two epochs     ", reckless2.record.excessIndex, 18);
        emit log_named_decimal_uint("reckless depositor's exit, of 2,000 ", exitValue, 18);
    }

    // ---------------------------------------------------------------------
    // Claims, each with a control
    // ---------------------------------------------------------------------

    /// Claim: nobody can move a strategy's record, or freeze it, by pushing the pool price.
    /// Control: the same strategy marked at the pool's own price falls past its drawdown limit.
    function test_claim_pushingThePoolPrice_cannotLowerARecordOrFreezeAStrategy() public {
        Charter memory c = _charter();
        c.maxDrawdownBps = 100; // a fall of 1% against holding would freeze this strategy
        uint256 id = _seeded(key, c, 1_000e18, 1_000e18);
        _placeAroundReference(id, key);
        _passAnEpoch(key);

        uint256 untouched = vm.snapshotState();
        Closed memory clean = _checkpoint(id);
        vm.revertToState(untouched);

        // Someone sells 900 quote tokens into the pool, which lifts its price about 5%.
        uint256 feePaid = 900e18 * FEE_PIPS / 1e6;
        swap(key, false, -900e18, ZERO_BYTES);

        uint256 atPoolPrice = _excessAtPoolPrice(id);
        assertLt(atPoolPrice, 0.99e18, "control: marked at the pool price, it is past the 1% limit");

        vault.poke(id);
        assertFalse(views.strategy(id).safeMode, "marked at the reference, the push froze nothing");

        Closed memory pushed = _checkpoint(id);
        assertGe(pushed.excess, clean.excess, "and the record is no lower for it");
        assertLe(
            pushed.excess - clean.excess,
            feePaid * ONE / 2_000e18 + 1,
            "it is higher only by the swap fee the pusher paid into the strategy"
        );

        emit log_named_decimal_uint("record without the push            ", clean.excess, 18);
        emit log_named_decimal_uint("record with the push               ", pushed.excess, 18);
        emit log_named_decimal_uint("control: marked at the pool price  ", atPoolPrice, 18);
    }

    /// Claim: a curator who trades through their own ranges to inflate the record pays more in
    /// swap fees than the performance fee returns, as long as other people hold the shares.
    /// Control: `test_limit_aCuratorHoldingEveryShare_buysATierForAlmostNothing`.
    function test_claim_washTrading_costsTheCuratorMoreThanItEarns() public {
        uint256 id = _seeded(key, _charter(), 1_000e18, 1_000e18); // depositors' money, none of it the curator's
        _placeAroundReference(id, key);
        _fundTrader(curator);

        uint256 walletBefore = _walletValue(curator);
        _washTrade(curator, 10, 200e18);
        uint256 cost = walletBefore - _walletValue(curator);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);

        // The curator turns the fee shares into tokens at once.
        uint256 feeShares = _shares(id).balanceOf(curator);
        vm.prank(curator);
        vault.withdraw(id, feeShares, 0, 0, curator);
        uint256 earned = _walletValue(curator) + cost - walletBefore;

        assertGt(cost, 0);
        assertGt(feeShares, 0, "the wash did mint a fee");
        assertLt(earned * 10, cost, "which returned less than a tenth of what the trades cost");
        assertEq(closed.record.tier, 1, "it also bought a tier, at that price");

        emit log_named_decimal_uint("swap fees the curator paid         ", cost, 18);
        emit log_named_decimal_uint("performance fee the curator got    ", earned, 18);
        emit log_named_decimal_uint("record the wash produced           ", closed.excess, 18);
    }

    // ---------------------------------------------------------------------
    // Limits: what Charter does not prevent
    // ---------------------------------------------------------------------

    /// Limit: a curator who holds every share of a strategy gets the swap fees back, so a wash
    /// costs only the protocol's cut. A tier is therefore not proof of skill.
    function test_limit_aCuratorHoldingEveryShare_buysATierForAlmostNothing() public {
        _fundTrader(curator);
        uint256 walletBefore = _walletValue(curator);
        uint256 id = vault.createStrategy(key, _charter(), curator, "Own money", "OWN");
        vm.prank(curator);
        vault.seed(id, 1_000e18, 1_000e18, curator);
        _placeAroundReference(id, key);

        uint256 walletBeforeWash = _walletValue(curator);
        _washTrade(curator, 10, 200e18);
        uint256 swapFees = walletBeforeWash - _walletValue(curator);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);

        uint256 allShares = _shares(id).balanceOf(curator);
        vm.prank(curator);
        vault.withdraw(id, allShares, 0, 0, curator);
        uint256 netCost = walletBefore - _walletValue(curator);

        assertEq(closed.record.tier, 1, "the tier rose");
        assertLt(netCost * 50, swapFees, "for less than 2% of the swap fees: the protocol's cut and dust");

        emit log_named_decimal_uint("swap fees paid, and earned back    ", swapFees, 18);
        emit log_named_decimal_uint("what the tier cost in the end      ", netCost, 18);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    /// @dev A strategy for `curator_` under `c`, opened by `depositor` with a first deposit of
    ///      1,000 of each token: 2,000 quote tokens of value at the fixture's price.
    function _open(address curator_, Charter memory c, address depositor, string memory name, string memory symbol)
        internal
        returns (uint256 id)
    {
        vm.prank(depositor);
        id = vault.createStrategy(key, c, curator_, name, symbol);
        vm.prank(depositor);
        vault.seed(id, 1_000e18, 1_000e18, depositor);
    }

    /// @dev A directive for `ranges` that may run now, signed with `signerKey`.
    function _signed(uint256 signerKey, uint256 id, Range[] memory ranges)
        internal
        view
        returns (Directive memory d, bytes memory signature)
    {
        Strategy memory s = views.strategy(id);
        d = Directive({
            strategyId: id,
            charterHash: s.charterHash,
            nonce: s.nonce,
            validAfter: uint64(block.timestamp),
            deadline: uint64(block.timestamp),
            triggerTickLower: TickMath.MIN_TICK,
            triggerTickUpper: TickMath.MAX_TICK,
            ranges: ranges
        });
        (uint8 v, bytes32 r, bytes32 sValue) = vm.sign(signerKey, views.directiveDigest(d));
        signature = abi.encodePacked(r, sValue, v);
    }

    /// @dev `executor` runs a directive the holder of `signerKey` signed, for the charter's bounty.
    function _executeAs(uint256 signerKey, uint256 id, Range[] memory ranges) internal {
        (Directive memory d, bytes memory signature) = _signed(signerKey, id, ranges);
        vm.prank(executor);
        vault.execute(d, signature);
    }

    /// @dev The market moves: the oracle posts the new price and an arbitrageur trades the
    ///      pool to it.
    function _moveMarketTo(int24 tick) internal {
        uint160 price = TickMath.getSqrtPriceAtTick(tick);
        oracle.post(poolId, price, MarketStatus.Open);
        _arbitrageTo(price);
    }

    /// @dev Trade the pool to `target`, paying the swap fee on the way. The caller of this
    ///      function is the trader, so a prank makes it someone else's trade.
    function _arbitrageTo(uint160 target) internal {
        (uint160 current,,,) = manager.getSlot0(poolId);
        if (current == target) return;
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: target < current, amountSpecified: -1e30, sqrtPriceLimitX96: target}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /// @dev Traders buy with `size` quote tokens and the price is then traded back to where it
    ///      was, `roundTrips` times. Every leg pays the swap fee.
    function _noise(uint256 roundTrips, uint256 size) internal {
        (uint160 home,,,) = manager.getSlot0(poolId);
        for (uint256 i; i < roundTrips; ++i) {
            swap(key, false, -int256(size), ZERO_BYTES);
            _arbitrageTo(home);
        }
    }

    /// @dev The same round trips, traded by `who` with their own tokens.
    function _washTrade(address who, uint256 roundTrips, uint256 size) internal {
        vm.startPrank(who);
        _noise(roundTrips, size);
        vm.stopPrank();
    }

    /// @dev Tokens for `who`, and approvals for the vault and the swap router.
    function _fundTrader(address who) internal {
        _fund(who);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _valueAtReference(uint256 amount0, uint256 amount1) internal view returns (uint256) {
        return CharterMath.quoteValue(false, amount0, amount1, oracle.getReference(poolId).sqrtPriceX96);
    }

    /// @dev What `who` holds in tokens, in quote tokens at the reference price. Shares are not counted.
    function _walletValue(address who) internal view returns (uint256) {
        return _valueAtReference(_balance(currency0, who), _balance(currency1, who));
    }

    /// @dev The control for the pool-price claim: the strategy against holding its starting
    ///      inventory, with both valued at the pool's own price. Fees not yet collected are left
    ///      out, which changes the figure by far less than the claim depends on. The share
    ///      supply has not changed since the epoch began.
    function _excessAtPoolPrice(uint256 id) internal view returns (uint256) {
        (uint160 poolPrice,,,) = manager.getSlot0(poolId);
        (uint256 amount0, uint256 amount1) = views.totalAmounts(id);
        Strategy memory s = views.strategy(id);
        uint256 nav = CharterMath.quoteValue(false, amount0, amount1, poolPrice);
        uint256 hodl = CharterMath.quoteValue(false, s.start0, s.start1, poolPrice);
        return nav * ONE / hodl;
    }
}
