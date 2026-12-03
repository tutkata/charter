// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CharterShares} from "../src/CharterShares.sol";
import {CharterVault} from "../src/CharterVault.sol";
import {Strategy} from "../src/libraries/CharterTypes.sol";
import {PoolSetup} from "./utils/CharterFixture.sol";
import {EpochFixture} from "./utils/EpochFixture.sol";

/// @notice The first deposit, and what is left once every holder has gone, on a pool quoted in a
///         6-decimal token: a stock at 100 USDC, with USDC as token0.
/// @dev This is where both went wrong. A first deposit of one unit, from anyone, made a 0.1%
///      cost read as a total loss and froze the strategy for good. And a share was worth so
///      little of a unit that the locked shares kept one unit or none when the last holder
///      left, which read as a gain of a thousand million times or as a total loss. Each test
///      here is one of those paths, with what it must do now.
contract CharterFirstDepositTest is EpochFixture {
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant MAX = type(uint256).max;

    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        _fund(stranger);
        _fund(curator);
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

    // ---------------------------------------------------------------------
    // Who makes the first deposit, and how small it may be
    // ---------------------------------------------------------------------

    function test_seed_byAStranger_reverts() public {
        uint256 id = _createStrategy();

        vm.prank(stranger);
        vm.expectRevert(CharterVault.OnlyCreatorOrCurator.selector);
        vault.seed(id, 1_000e6, 10e18, stranger);

        // The strategy is untouched, and its creator's first deposit goes through.
        assertEq(_shares(id).totalSupply(), 0);
        vault.seed(id, 1_000e6, 10e18, address(this));
    }

    function test_seed_byTheCreator_isAllowed() public {
        uint256 id = _createStrategy();
        assertEq(views.strategy(id).creator, address(this));

        vault.seed(id, 1_000e6, 10e18, address(this));

        assertEq(views.strategy(id).startSupply, 2_000e18);
    }

    function test_seed_byTheCurator_isAllowed() public {
        uint256 id = _createStrategy();

        vm.prank(curator);
        vault.seed(id, 1_000e6, 10e18, curator);

        assertEq(views.strategy(id).startSupply, 2_000e18);
    }

    function test_seed_worthLessThanOneQuoteToken_reverts() public {
        uint256 id = _createStrategy();

        // One unit short of a whole USDC, in USDC and then in stock.
        vm.expectRevert(CharterVault.DepositTooSmall.selector);
        vault.seed(id, 1e6 - 1, 0, address(this));
        vm.expectRevert(CharterVault.DepositTooSmall.selector);
        vault.seed(id, 0, 0.01e18 - 1e10, address(this));
        // Stock worth a unit and a half, which was once enough to freeze a strategy.
        vm.expectRevert(CharterVault.DepositTooSmall.selector);
        vault.seed(id, 0, 1.5e10, address(this));
    }

    function test_seed_ofOneQuoteToken_locksTheWorthOfAThousandUnits() public {
        uint256 id = _createStrategy();

        uint256 shares = vault.seed(id, 1e6, 0, address(this));

        // A share is 1e-12 of a unit here, so a thousand units' worth is 1e15 shares.
        assertEq(views.lockedShares(id), 1e15);
        assertEq(_shares(id).balanceOf(DEAD), 1e15);
        assertEq(shares, 1e18 - 1e15);
    }

    // ---------------------------------------------------------------------
    // A small strategy is measured for what happened to it
    // ---------------------------------------------------------------------

    function test_bountyOnASmallFirstDeposit_readsAsWhatItCost() public {
        // The least a first deposit may be, then 1,000 USDC from a depositor.
        uint256 id = _createStrategy();
        vault.seed(id, 1e6, 0, address(this));
        vm.prank(alice);
        vault.deposit(id, 1_000e18, MAX, MAX, alice);

        _payOneBounty(id); // one USDC of 1,001
        vault.poke(id);
        assertFalse(views.strategy(id).safeMode, "a 0.1% cost is inside a 20% limit");

        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);
        assertApproxEqAbs(closed.excess, ONE * 1_000 / 1_001, 1e12, "the epoch lost one part in 1,001");
        assertFalse(views.strategy(id).safeMode);
    }

    // ---------------------------------------------------------------------
    // Once every holder has left
    // ---------------------------------------------------------------------

    function test_lastHolderLeaves_lockedSharesKeepAThousandUnits() public {
        uint256 id = _seeded(key, _charter(), 100e6, 0);

        _withdrawAll(id);

        (uint256 left0, uint256 left1) = views.totalAmounts(id);
        assertEq(left0, 1_000);
        assertEq(left1, 0);
        assertEq(_shares(id).totalSupply(), 1e15);
    }

    function test_lastHolderLeaves_theCloseScoresLevel() public {
        uint256 id = _seeded(key, _charter(), 100e6, 0);
        _withdrawAll(id);

        vault.poke(id);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, ONE);
        assertEq(closed.record.excessIndex, ONE);
        assertEq(closed.record.tier, 0);
        assertEq(closed.record.feeShares, 0);
        assertFalse(views.strategy(id).safeMode);
    }

    function test_lastHolderLeaves_withARangeOpen_theCloseScoresLevel() public {
        uint256 id = _seeded(key, _charter(), 1_000e6, 10e18);
        _placeAroundReference(id, key);
        _withdrawAll(id);

        vault.poke(id);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, ONE);
        assertEq(closed.record.tier, 0);
        assertEq(closed.record.feeShares, 0);
        assertFalse(views.strategy(id).safeMode);

        // And the epoch after it, which begins with the dust.
        _passAnEpoch(key);
        closed = _checkpoint(id);
        assertEq(closed.excess, ONE);
        assertFalse(views.strategy(id).safeMode);
    }

    function test_depositIntoAnEmptiedStrategy_startsTheComparisonAgain() public {
        uint256 id = _seeded(key, _charter(), 100e6, 0);
        _withdrawAll(id);
        _passAnEpoch(key);
        _checkpoint(id); // the next epoch begins with a thousand units

        vm.prank(alice);
        (uint256 paid0,) = vault.deposit(id, 1_000e18, MAX, MAX, alice);
        assertEq(paid0, 1_000e6, "a share still costs what it did at the first deposit");

        Strategy memory s = views.strategy(id);
        (uint256 total0, uint256 total1) = views.totalAmounts(id);
        assertEq(s.start0, total0);
        assertEq(s.start1, total1);
        assertEq(s.startSupply, _shares(id).totalSupply());

        // A cost is then measured for what it is: one USDC of bounty on 1,000.
        _payOneBounty(id);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);
        assertApproxEqAbs(closed.excess, 0.999e18, 1e12);
    }

    function test_emptiedAndRefilledWithinAnEpoch_isMeasuredFromTheRefill() public {
        uint256 id = _seeded(key, _charter(), 100e6, 1e18);
        _placeAroundReference(id, key);
        _withdrawAll(id);

        vm.prank(alice);
        vault.deposit(id, 1_000e18, MAX, MAX, alice);
        assertEq(views.strategy(id).startSupply, _shares(id).totalSupply());

        // Whatever rounding the leaver left behind is not a gain: the epoch is level.
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);
        assertApproxEqAbs(closed.excess, ONE, 1e12);
        assertEq(closed.record.tier, 0);
        assertEq(closed.record.feeShares, 0);
    }

    function test_donationToAnEmptiedStrategy_doesNotStopALaterDepositBeingMeasured() public {
        // Fees paid to the dust of an emptied strategy raise its share price a millionfold.
        // The depositor who then comes in must still have a record and a drawdown limit.
        uint256 id = _seeded(key, _charter(), 100e6, 1e18);
        _placeAroundReference(id, key);
        _withdrawAll(id);
        _donateQuote(key, 1_000e6);

        uint256 locked = views.lockedShares(id);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = vault.deposit(id, locked, MAX, MAX, alice); // as many shares again
        // What the locked shares hold: the thousand units they kept and the 1,000 USDC of fees.
        assertApproxEqAbs(paid0 + paid1 / 1e10, 1_000e6 + 1_000, 10, "the locked shares' worth, again");

        // One USDC of bounty on about 2,000 is measured as that.
        _payOneBounty(id);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);
        assertApproxEqAbs(closed.excess, 0.9995e18, 1e13);
        assertEq(closed.record.tier, 0, "a loss of 5 basis points earns no tier");
    }

    /// @dev The test contract withdraws every share it holds.
    function _withdrawAll(uint256 id) internal {
        CharterShares shares = _shares(id);
        vault.withdraw(id, shares.balanceOf(address(this)), 0, 0, address(this));
    }
}

/// @notice The same limits on the fixture's own pool, where both tokens have 18 decimals.
contract CharterFirstDepositEighteenDecimalsTest is EpochFixture {
    function test_seed_worthLessThanOneQuoteToken_reverts() public {
        uint256 id = _createStrategy();
        vm.expectRevert(CharterVault.DepositTooSmall.selector);
        vault.seed(id, 0.5e18, 0.5e18 - 1, address(this));
    }

    function test_seed_ofOneQuoteToken_locksAThousandShares() public {
        uint256 id = _createStrategy();

        uint256 shares = vault.seed(id, 0.5e18, 0.5e18, address(this));

        assertEq(views.lockedShares(id), 1_000);
        assertEq(shares, 1e18 - 1_000);
    }

    function test_lastHolderLeaves_theCloseScoresLevel() public {
        uint256 id = _seeded(key, _charter(), 100e18, 100e18);
        _placeAroundReference(id, key);
        vault.withdraw(id, _shares(id).balanceOf(address(this)), 0, 0, address(this));

        vault.poke(id);
        _passAnEpoch(key);
        Closed memory closed = _checkpoint(id);

        assertEq(closed.excess, ONE);
        assertEq(closed.record.tier, 0);
        assertEq(closed.record.feeShares, 0);
        assertFalse(views.strategy(id).safeMode);
    }
}
