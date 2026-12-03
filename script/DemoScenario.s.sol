// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {FixedPoint96} from "v4-core/src/libraries/FixedPoint96.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

import {CharterHook} from "../src/CharterHook.sol";
import {CharterShares} from "../src/CharterShares.sol";
import {CharterVault} from "../src/CharterVault.sol";
import {CharterVaultViews} from "../src/CharterVaultViews.sol";
import {PoolConfig} from "../src/interfaces/ICharterHook.sol";
import {CharterDirectives} from "../src/libraries/CharterDirectives.sol";
import {Charter, Directive, MarketStatus, Position, Range, Strategy} from "../src/libraries/CharterTypes.sol";
import {ReplayOracle} from "../src/oracles/ReplayOracle.sol";
import {DemoTrader} from "./DemoTrader.sol";

/// @title DemoScenario
/// @notice Plays the two-curator scenario on a deployment made by DeployTestnet: two strategies
///         on the demo pool under one charter, a market that rises 5% and falls back, a record
///         that tells the two curators apart, a freeze, and an exit.
/// @dev Test networks only: it mints the demo pool's mock tokens. It is the scenario of
///      `test/CharterEvidence.t.sol`, split into steps because a live chain cannot be moved
///      forward in time. Run them in this order, each with `--sig "<step>()"`:
///
///      open     two strategies, a first deposit in each, a refused directive, first ranges
///      rise     the market rises 5%; traders trade at the new price
///      close    once the epoch has run its length: close it for both strategies
///      fall     new ranges, the market falls back, a poke, a refused directive
///      close    once the second epoch has run its length
///      leave    the reckless strategy's depositor withdraws everything while it is frozen
///      close    again, once per epoch, for as long as you want to follow the record
///      status   read-only: both records, and how long until the epoch can be closed
///
///      One account plays every part that sends a transaction: the oracle's relayer, the
///      depositor in both strategies, the executor of every directive, and the caller of
///      `checkpoint` and `poke`. It must be the relayer of the deployment's oracle. The two
///      curators only sign. Their keys default to values derived from a published phrase, so
///      anyone can sign for these two demo strategies: set CAREFUL_KEY and RECKLESS_KEY to
///      use keys of your own.
///
///      On a pool with a fee wait, the careful curator's fee is minted only once its gain
///      has lasted that many closes, so keep closing epochs to see it arrive.
contract DemoScenario is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant CAREFUL_DEMO_KEY = uint256(keccak256("charter demo: careful curator"));
    uint256 internal constant RECKLESS_DEMO_KEY = uint256(keccak256("charter demo: reckless curator"));
    bytes32 internal constant SALT = keccak256("charter demo scenario");

    /// @dev Whole stock tokens in each strategy's first deposit, matched by their value in the quote token.
    uint256 internal constant SEED_STOCK = 1_000;
    /// @dev Round trips of trading after the rise and after the fall, and how many go in one transaction.
    uint256 internal constant ROUNDS_AFTER_RISE = 20;
    uint256 internal constant ROUNDS_AFTER_FALL = 40;
    uint256 internal constant ROUNDS_PER_TRANSACTION = 10;
    /// @dev How far the market moves, in ticks: about 5%.
    int24 internal constant MOVE = 480;
    /// @dev Half the width of the careful curator's range, in ticks: about 12% either side.
    int24 internal constant WIDE = 1200;
    /// @dev Half the width of the reckless curator's first range: about 1.2% either side.
    int24 internal constant NARROW = 120;
    uint256 internal constant ONE = 1e18;

    /// @notice What a step works with, read from the deployment file and the chain.
    struct Stage {
        address player;
        IPoolManager manager;
        CharterHook hook;
        CharterVault vault;
        CharterVaultViews views;
        ReplayOracle oracle;
        PoolKey key;
        PoolId poolId;
        bool quoteIsToken0;
        MockERC20 stock;
        MockERC20 quote;
        uint256 stockUnit;
        uint256 quoteUnit;
        uint256 carefulKey;
        uint256 recklessKey;
        address careful;
        address reckless;
    }

    /// @notice No deployment file exists for this chain. Run DeployTestnet with --broadcast first.
    /// @param path Where it was looked for
    error DeploymentNotFound(string path);
    /// @notice The deployment has no demo pool.
    error NoDemoPool();
    /// @notice The account running the scenario is not the relayer of the deployment's oracle.
    /// @param relayer The oracle's relayer
    error OnlyTheRelayerCanPlay(address relayer);
    /// @notice The scenario's two strategies do not exist yet. Run `open` first.
    error ScenarioNotOpened();
    /// @notice A strategy's epoch has not run its length yet.
    /// @param id The strategy
    /// @param secondsLeft How long until it can be closed
    error EpochStillRunning(uint256 id, uint256 secondsLeft);
    /// @notice The step was run out of order.
    /// @param expected What must have happened first
    error OutOfOrder(string expected);

    // ---------------------------------------------------------------------
    // Steps
    // ---------------------------------------------------------------------

    /// @notice Step 1: two strategies under one charter, a first deposit in each, and first ranges.
    function open() external {
        Stage memory st = _load();
        (uint160 price, int24 tick,,) = st.manager.getSlot0(st.poolId);
        int24 home = _aligned(tick, st.key.tickSpacing);
        uint256 seedStock = SEED_STOCK * st.stockUnit;
        uint256 seedQuote = _valueOfStock(st, seedStock, price);

        vm.startBroadcast();
        DemoTrader trader = _trader(st);
        st.stock.mint(address(trader), 1_000 * seedStock);
        st.quote.mint(address(trader), 1_000 * seedQuote);
        st.stock.mint(st.player, 2 * seedStock);
        st.quote.mint(st.player, 2 * seedQuote);
        st.stock.approve(address(st.vault), type(uint256).max);
        st.quote.approve(address(st.vault), type(uint256).max);

        // The scenario starts where the pool is: the reference is posted at the pool's own price.
        st.oracle.post(st.poolId, price, MarketStatus.Open);
        Charter memory c = _charter(st);
        uint256 careful = st.vault.createStrategy(st.key, c, st.careful, "Careful", "CARE");
        uint256 reckless = st.vault.createStrategy(st.key, c, st.reckless, "Reckless", "RECK");
        (uint256 amount0, uint256 amount1) = st.quoteIsToken0 ? (seedQuote, seedStock) : (seedStock, seedQuote);
        st.vault.seed(careful, amount0, amount1, st.player);
        st.vault.seed(reckless, amount0, amount1, st.player);
        vm.stopBroadcast();

        bytes4 refusal = _refusal(st, st.recklessKey, reckless, _oneRange(home, home + st.key.tickSpacing));

        vm.startBroadcast();
        _execute(st, st.carefulKey, careful, _oneRange(home - WIDE, home + WIDE));
        _execute(st, st.recklessKey, reckless, _oneRange(home - NARROW, home + NARROW));
        vm.stopBroadcast();

        console2.log("Opened two strategies on the demo pool.");
        console2.log("  careful  curator, strategy", st.careful, careful);
        console2.log("  reckless curator, strategy", st.reckless, reckless);
        console2.log("  first deposit in each, in quote tokens:", _fixed(2 * seedQuote, st.quoteUnit));
        console2.log("  a range narrower than the charter allows was refused:", _name(refusal));
        console2.log("  epoch length in seconds:", c.epochLength);
        console2.log("Next: rise");
    }

    /// @notice Step 2: the market rises about 5%, which leaves the narrow range behind, and
    ///         traders then trade back and forth at the new price.
    function rise() external {
        Stage memory st = _load();
        (uint256 careful,) = _strategies(st);
        Strategy memory s = st.views.strategy(careful);
        if (s.epoch != 0 || s.rebalancesThisEpoch != 1) revert OutOfOrder("open, and nothing since");
        int24 home = _home(st, careful);
        uint160 target = TickMath.getSqrtPriceAtTick(home + _up(st) * MOVE);

        vm.startBroadcast();
        DemoTrader trader = _trader(st);
        st.oracle.post(st.poolId, target, MarketStatus.Open);
        trader.tradeTo(st.key, target);
        _trade(st, trader, ROUNDS_AFTER_RISE, _valueOfStock(st, SEED_STOCK * st.stockUnit / 5, target));
        vm.stopBroadcast();

        console2.log("The market rose 5% and traders traded at the new price.");
        _status(st);
        console2.log("Next: close, once the epoch has run its length");
    }

    /// @notice Close the epoch of both strategies, once it has run its length.
    function close() external {
        Stage memory st = _load();
        (uint256 careful, uint256 reckless) = _strategies(st);
        // A strategy whose depositors have all left holds only the shares locked at its first
        // deposit. There is nothing in it to measure, so it is left alone.
        bool recklessIsHeld = st.views.strategy(reckless).shares.totalSupply() > st.views.lockedShares(reckless);
        _requireElapsed(st, careful);
        if (recklessIsHeld) _requireElapsed(st, reckless);
        uint160 price = st.oracle.getReference(st.poolId).sqrtPriceX96;

        vm.startBroadcast();
        st.oracle.post(st.poolId, price, MarketStatus.Open);
        st.vault.checkpoint(careful);
        if (recklessIsHeld) st.vault.checkpoint(reckless);
        vm.stopBroadcast();

        console2.log(
            recklessIsHeld ? "Closed an epoch for both strategies." : "Closed an epoch for the careful strategy."
        );
        _status(st);
        uint256 closed = st.views.strategy(careful).epoch;
        if (closed == 1) {
            console2.log("Next: fall");
        } else if (closed == 2 && recklessIsHeld) {
            console2.log("Next: leave");
        } else {
            console2.log("Next: close again after another epoch, for as long as you want to follow the record.");
            uint256 wait = st.hook.poolConfig(st.poolId).feeWaitEpochs;
            if (wait != 0) {
                console2.log("  The pool makes a gain outlast this many closes before its fee is paid:", wait);
            }
        }
    }

    /// @notice Step 4: the careful curator re-centres, the reckless one puts everything into
    ///         bids just under the price, and the market falls back. A poke then freezes the
    ///         reckless strategy and its depositor leaves.
    function fall() external {
        Stage memory st = _load();
        (uint256 careful, uint256 reckless) = _strategies(st);
        Strategy memory s = st.views.strategy(careful);
        if (s.epoch != 1 || s.rebalancesThisEpoch != 0) revert OutOfOrder("rise, then one close, and nothing since");
        int24 home = _home(st, careful);
        uint160 high = st.oracle.getReference(st.poolId).sqrtPriceX96;
        uint160 homePrice = TickMath.getSqrtPriceAtTick(home);

        vm.startBroadcast();
        DemoTrader trader = _trader(st);
        st.oracle.post(st.poolId, high, MarketStatus.Open);
        _execute(st, st.carefulKey, careful, _rangeAbove(st, home, MOVE - WIDE, MOVE + WIDE));
        _execute(st, st.recklessKey, reckless, _rangeAbove(st, home, MOVE / 2, MOVE));
        st.oracle.post(st.poolId, homePrice, MarketStatus.Open);
        trader.tradeTo(st.key, homePrice);
        st.vault.poke(reckless);
        vm.stopBroadcast();

        bool frozen = st.views.strategy(reckless).safeMode;
        bytes4 refusal = _refusal(st, st.recklessKey, reckless, _oneRange(home - NARROW, home + NARROW));

        vm.startBroadcast();
        _trade(st, trader, ROUNDS_AFTER_FALL, _valueOfStock(st, SEED_STOCK * st.stockUnit / 10, homePrice));
        vm.stopBroadcast();

        console2.log("The market fell back. The reckless strategy's bids were filled on the way down.");
        console2.log("  a poke froze the reckless strategy:", frozen);
        console2.log("  its next directive was refused:", _name(refusal));
        _status(st);
        console2.log("Next: close, once the epoch has run its length. Then: leave");
    }

    /// @notice Step 6: the reckless strategy's depositor withdraws everything. The strategy is
    ///         frozen, and that does not stand in the way.
    /// @dev Run it after the second close, so that the close measures the strategy while its
    ///      depositor is still in it. A strategy nobody is left in has nothing to measure.
    function leave() external {
        Stage memory st = _load();
        (, uint256 reckless) = _strategies(st);
        Strategy memory s = st.views.strategy(reckless);
        if (!s.safeMode || s.epoch < 2) revert OutOfOrder("fall, then one close");
        uint256 held = s.shares.balanceOf(st.player);
        if (held == 0) revert OutOfOrder("a depositor still in the reckless strategy");
        uint160 price = st.oracle.getReference(st.poolId).sqrtPriceX96;

        vm.startBroadcast();
        (uint256 out0, uint256 out1) = st.vault.withdraw(reckless, held, 0, 0, st.player);
        vm.stopBroadcast();

        (uint256 outStock, uint256 outQuote) = st.quoteIsToken0 ? (out1, out0) : (out0, out1);
        console2.log("The reckless strategy's depositor withdrew everything while it was frozen.");
        console2.log(
            "  received, in quote tokens:", _fixed(outQuote + _valueOfStock(st, outStock, price), st.quoteUnit)
        );
        console2.log("Next: close again after another epoch, to follow the careful strategy's record.");
    }

    /// @notice Read-only: both records, and how long until the epoch can be closed.
    function status() external {
        _status(_load());
    }

    // ---------------------------------------------------------------------
    // The stage
    // ---------------------------------------------------------------------

    function _load() internal returns (Stage memory st) {
        string memory path = string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
        if (!vm.exists(path)) revert DeploymentNotFound(path);
        string memory json = vm.readFile(path);

        st.player = msg.sender;
        st.manager = IPoolManager(vm.parseJsonAddress(json, ".poolManager"));
        st.hook = CharterHook(vm.parseJsonAddress(json, ".hook"));
        st.vault = CharterVault(vm.parseJsonAddress(json, ".vault"));
        st.views = CharterVaultViews(address(st.vault));
        st.oracle = ReplayOracle(vm.parseJsonAddress(json, ".oracle"));
        st.stock = MockERC20(vm.parseJsonAddress(json, ".demoStockToken"));
        st.quote = MockERC20(vm.parseJsonAddress(json, ".demoQuoteToken"));
        if (address(st.stock) == address(0)) revert NoDemoPool();
        if (st.oracle.relayer() != st.player) revert OnlyTheRelayerCanPlay(st.oracle.relayer());

        bool quoteFirst = address(st.quote) < address(st.stock);
        st.key = PoolKey({
            currency0: Currency.wrap(quoteFirst ? address(st.quote) : address(st.stock)),
            currency1: Currency.wrap(quoteFirst ? address(st.stock) : address(st.quote)),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: int24(vm.parseJsonInt(json, ".demoTickSpacing")),
            hooks: IHooks(address(st.hook))
        });
        st.poolId = st.key.toId();
        if (!st.hook.isRegistered(st.poolId)) revert NoDemoPool();
        st.quoteIsToken0 = st.hook.poolConfig(st.poolId).quoteIsToken0;
        st.stockUnit = 10 ** st.stock.decimals();
        st.quoteUnit = 10 ** st.quote.decimals();

        st.carefulKey = vm.envOr("CAREFUL_KEY", CAREFUL_DEMO_KEY);
        st.recklessKey = vm.envOr("RECKLESS_KEY", RECKLESS_DEMO_KEY);
        st.careful = vm.addr(st.carefulKey);
        st.reckless = vm.addr(st.recklessKey);
    }

    /// @dev The charter both strategies run under. Epochs are as short as the vault allows, and
    ///      a strategy stops once it has fallen 4% against holding.
    function _charter(Stage memory st) internal view returns (Charter memory) {
        uint32 minEpoch = st.views.minEpochLength();
        uint128 bountyLimit = st.hook.poolConfig(st.poolId).maxBountyPerEpoch;
        uint128 bounty = uint128(st.quoteUnit);
        return Charter({
            minWidth: uint24(2 * st.key.tickSpacing),
            maxWidth: 12_000,
            maxDistance: 6_000,
            maxSpotDeviation: 100,
            maxRanges: 3,
            maxRebalancesPerEpoch: 4,
            minRebalanceInterval: 0,
            epochLength: minEpoch == 0 ? 60 : minEpoch,
            performanceFeeBps: 1000,
            maxDrawdownBps: 400,
            safeWidth: 6_000,
            timelock: st.views.minTimelock(),
            executorBounty: 4 * bounty <= bountyLimit ? bounty : bountyLimit / 4
        });
    }

    /// @dev The scenario's two strategies: the latest one of each curator.
    function _strategies(Stage memory st) internal view returns (uint256 careful, uint256 reckless) {
        for (uint256 id = st.views.strategyCount(); id != 0 && (careful == 0 || reckless == 0); --id) {
            address curator = st.views.strategy(id).curator;
            if (careful == 0 && curator == st.careful) careful = id;
            if (reckless == 0 && curator == st.reckless) reckless = id;
        }
        if (careful == 0 || reckless == 0) revert ScenarioNotOpened();
    }

    /// @dev The tick the scenario opened at, read back from the careful curator's first range.
    function _home(Stage memory st, uint256 careful) internal view returns (int24) {
        Position[] memory positions = st.views.positionsOf(careful);
        if (positions.length != 1) revert OutOfOrder("open");
        return positions[0].tickLower + WIDE;
    }

    /// @dev The scenario's trader and its swap router, at addresses fixed by the deployment and
    ///      the player. They are deployed the first time they are asked for.
    function _trader(Stage memory st) internal returns (DemoTrader trader) {
        bytes memory routerArgs = abi.encode(st.manager);
        PoolSwapTest router = PoolSwapTest(_create2Address(type(PoolSwapTest).creationCode, routerArgs));
        if (address(router).code.length == 0) router = new PoolSwapTest{salt: SALT}(st.manager);

        (address token0, address token1) = (Currency.unwrap(st.key.currency0), Currency.unwrap(st.key.currency1));
        bytes memory traderArgs = abi.encode(st.manager, router, st.player, token0, token1);
        trader = DemoTrader(_create2Address(type(DemoTrader).creationCode, traderArgs));
        if (address(trader).code.length == 0) {
            trader = new DemoTrader{salt: SALT}(st.manager, router, st.player, token0, token1);
        }
    }

    function _create2Address(bytes memory creationCode, bytes memory args) internal pure returns (address) {
        return vm.computeCreate2Address(SALT, keccak256(abi.encodePacked(creationCode, args)), CREATE2_FACTORY);
    }

    // ---------------------------------------------------------------------
    // Directives and trades
    // ---------------------------------------------------------------------

    /// @dev A directive for `ranges` that may run for the next hour, signed with `signerKey`.
    function _signed(Stage memory st, uint256 signerKey, uint256 id, Range[] memory ranges)
        internal
        view
        returns (Directive memory d, bytes memory signature)
    {
        Strategy memory s = st.views.strategy(id);
        d = Directive({
            strategyId: id,
            charterHash: s.charterHash,
            nonce: s.nonce,
            validAfter: 0,
            deadline: uint64(block.timestamp + 1 hours),
            triggerTickLower: TickMath.MIN_TICK,
            triggerTickUpper: TickMath.MAX_TICK,
            ranges: ranges
        });
        (uint8 v, bytes32 r, bytes32 sValue) = vm.sign(signerKey, st.views.directiveDigest(d));
        signature = abi.encodePacked(r, sValue, v);
    }

    /// @dev The player submits a directive the curator signed, and is paid the charter's bounty.
    function _execute(Stage memory st, uint256 signerKey, uint256 id, Range[] memory ranges) internal {
        (Directive memory d, bytes memory signature) = _signed(st, signerKey, id, ranges);
        st.vault.execute(d, signature);
    }

    /// @dev Try a directive without sending it, and return the error it is refused with. Call
    ///      it outside a broadcast. Whatever it did is undone, so the run stays in step with
    ///      the chain.
    function _refusal(Stage memory st, uint256 signerKey, uint256 id, Range[] memory ranges)
        internal
        returns (bytes4 selector)
    {
        (Directive memory d, bytes memory signature) = _signed(st, signerKey, id, ranges);
        uint256 before = vm.snapshotState();
        try st.vault.execute(d, signature) {}
        catch (bytes memory reason) {
            if (reason.length >= 4) selector = bytes4(reason);
        }
        vm.revertToState(before);
    }

    /// @dev Traders buy the stock with `size` quote tokens and the price is traded back, `rounds` times.
    function _trade(Stage memory st, DemoTrader trader, uint256 rounds, uint256 size) internal {
        for (uint256 done; done < rounds; done += ROUNDS_PER_TRANSACTION) {
            uint256 batch = rounds - done < ROUNDS_PER_TRANSACTION ? rounds - done : ROUNDS_PER_TRANSACTION;
            trader.roundTrips(st.key, st.quoteIsToken0, size, batch);
        }
    }

    function _oneRange(int24 lower, int24 upper) internal pure returns (Range[] memory ranges) {
        ranges = new Range[](1);
        ranges[0] = Range(lower, upper, 10_000, 10_000);
    }

    /// @dev A range from `low` to `high` ticks above `home` in the stock's price. A pool prices
    ///      token1 in token0, so when the quote token is token0 a higher stock price is a lower tick.
    function _rangeAbove(Stage memory st, int24 home, int24 low, int24 high) internal pure returns (Range[] memory) {
        return st.quoteIsToken0 ? _oneRange(home - high, home - low) : _oneRange(home + low, home + high);
    }

    /// @dev Which way the pool's tick moves when the stock's price rises.
    function _up(Stage memory st) internal pure returns (int24) {
        return st.quoteIsToken0 ? int24(-1) : int24(1);
    }

    // ---------------------------------------------------------------------
    // Reading and reporting
    // ---------------------------------------------------------------------

    function _requireElapsed(Stage memory st, uint256 id) internal view {
        uint256 ends = uint256(st.views.strategy(id).epochStart) + st.views.charterOf(id).epochLength;
        if (block.timestamp < ends) revert EpochStillRunning(id, ends - block.timestamp);
    }

    function _status(Stage memory st) internal view {
        (uint256 careful, uint256 reckless) = _strategies(st);
        _record(st, "careful ", careful, st.careful);
        _record(st, "reckless", reckless, st.reckless);
    }

    function _record(Stage memory st, string memory label, uint256 id, address curator) internal view {
        Strategy memory s = st.views.strategy(id);
        uint256 ends = uint256(s.epochStart) + st.views.charterOf(id).epochLength;
        console2.log(string.concat("  ", label, " epochs closed:"), s.epoch);
        console2.log("    index against holding:", _fixed(s.excessIndex, ONE));
        console2.log("    capacity tier:", s.tier);
        console2.log("    frozen:", s.safeMode);
        console2.log("    curator's fee shares:", _fixed(s.shares.balanceOf(curator), ONE));
        console2.log("    seconds until this epoch can be closed:", block.timestamp < ends ? ends - block.timestamp : 0);
    }

    /// @dev The value of `amount` of the stock token in the quote token at a pool price.
    function _valueOfStock(Stage memory st, uint256 amount, uint160 sqrtPriceX96) internal pure returns (uint256) {
        if (st.quoteIsToken0) {
            return
                FullMath.mulDiv(FullMath.mulDiv(amount, FixedPoint96.Q96, sqrtPriceX96), FixedPoint96.Q96, sqrtPriceX96);
        }
        return FullMath.mulDiv(FullMath.mulDiv(amount, sqrtPriceX96, FixedPoint96.Q96), sqrtPriceX96, FixedPoint96.Q96);
    }

    /// @dev The largest multiple of `spacing` at or below `tick`.
    function _aligned(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 compressed = tick / spacing;
        if (tick < 0 && tick % spacing != 0) --compressed;
        return compressed * spacing;
    }

    /// @dev `value` in whole units, with six decimal places.
    function _fixed(uint256 value, uint256 unit) internal pure returns (string memory) {
        string memory fraction = vm.toString(value % unit * 1_000_000 / unit);
        while (bytes(fraction).length < 6) {
            fraction = string.concat("0", fraction);
        }
        return string.concat(vm.toString(value / unit), ".", fraction);
    }

    function _name(bytes4 selector) internal pure returns (string memory) {
        if (selector == CharterDirectives.RangeWidthOutOfBounds.selector) return "RangeWidthOutOfBounds";
        if (selector == CharterVault.SafeModeActive.selector) return "SafeModeActive";
        if (selector == bytes4(0)) return "NOT REFUSED";
        return vm.toString(selector);
    }
}
