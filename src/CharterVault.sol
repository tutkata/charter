// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "v4-core/src/libraries/SafeCast.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {SafeCallback} from "v4-periphery/src/base/SafeCallback.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {CharterShares} from "./CharterShares.sol";
import {CharterSharesFactory} from "./CharterSharesFactory.sol";
import {CharterVaultViews} from "./CharterVaultViews.sol";
import {CharterDirectives} from "./libraries/CharterDirectives.sol";
import {CharterEpochs} from "./libraries/CharterEpochs.sol";
import {CharterLimits} from "./libraries/CharterLimits.sol";
import {CharterMath} from "./libraries/CharterMath.sol";
import {CharterReference} from "./libraries/CharterReference.sol";
import {CharterVaultBase} from "./base/CharterVaultBase.sol";
import {TransientLock} from "./base/TransientLock.sol";
import {ICharterHook, PoolConfig} from "./interfaces/ICharterHook.sol";
import {IProtocolFee} from "./interfaces/IProtocolFee.sol";
import {Charter, Directive, Position, Range, Reference, Strategy} from "./libraries/CharterTypes.sol";

/// @title CharterVault
/// @notice Holds every Charter strategy's liquidity positions and idle balances.
///         Depositors mint and redeem shares in kind and pro rata. A curator can only
///         change where a strategy's liquidity sits, and only within its charter.
/// @dev Built so far: strategies, in-kind deposits and withdrawals, signed directives with
///      their charter checks, the curator's freeze, and the epoch record with its performance
///      fee, capacity tiers and drawdown limit. The rest of safe mode, the charter timelock
///      and migration are not implemented yet.
///
///      Idle balances are held as ERC-6909 claims in the PoolManager, so rebalances move
///      no ERC-20 tokens. Positions are owned by this contract with salt = strategy id.
///
///      The vault's views and getters are not in this contract. They are in
///      CharterVaultViews, which the constructor creates and the fallback forwards to, so
///      they are called on this address like any other function. That keeps about 3.7 KB
///      of read-only code out of the 24 KB this contract may be. CharterVaultBase holds the
///      storage the two share, and is inherited first so that its slots come first.
contract CharterVault is CharterVaultBase, SafeCallback, TransientLock {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    // ---------------------------------------------------------------------
    // Constants and immutables
    // ---------------------------------------------------------------------

    uint256 internal constant BPS = 10_000;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // CharterVaultViews holds a copy of each of these and serves their getters.

    /// @dev The Charter hook. A strategy can only be created on a pool registered with it.
    ICharterHook internal immutable hook;
    /// @dev Deploys each strategy's share token.
    CharterSharesFactory internal immutable sharesFactory;
    /// @dev Sets the protocol's cut of performance fees. The zero address means there is none.
    IProtocolFee internal immutable protocolFee;
    /// @dev Shortest timelock a charter may set.
    uint32 internal immutable minTimelock;
    /// @dev Shortest epoch a charter may set.
    uint32 internal immutable minEpochLength;
    /// @dev The contract the fallback forwards to. Created in the constructor, never changed.
    address internal immutable views;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    enum Action {
        Seed,
        Deposit,
        Withdraw,
        Rebalance
    }

    /// @dev What a rebalance pays whoever submitted it. `max` of 0 pays nothing.
    struct Bounty {
        address executor;
        uint256 max;
        bool inToken0; // the pool's quote token is token0
    }

    // ---------------------------------------------------------------------
    // Events and errors
    // ---------------------------------------------------------------------

    event StrategyCreated(
        uint256 indexed id,
        PoolId indexed poolId,
        address indexed curator,
        address shares,
        bytes32 charterHash,
        Charter charter
    );
    event Deposited(
        uint256 indexed id,
        address indexed payer,
        address indexed recipient,
        uint256 shares,
        uint256 amount0,
        uint256 amount1
    );
    event Withdrawn(
        uint256 indexed id,
        address indexed owner,
        address indexed recipient,
        uint256 shares,
        uint256 amount0,
        uint256 amount1
    );
    event Rebalanced(uint256 indexed id, uint256 positions, uint256 idle0, uint256 idle1);
    /// @notice A curator's signed directive was executed.
    /// @param id The strategy
    /// @param nonce The nonce the directive used up
    /// @param executor Who submitted it, and was paid the bounty
    /// @param poolTick The pool's tick when it ran
    /// @param referenceTick The oracle reference's tick when it ran
    /// @param bounty Quote tokens paid to the executor
    /// @param ranges The ranges the curator signed
    /// @param positions The positions placed, with the liquidity each received
    event DirectiveExecuted(
        uint256 indexed id,
        uint64 nonce,
        address indexed executor,
        int24 poolTick,
        int24 referenceTick,
        uint256 bounty,
        Range[] ranges,
        Position[] positions
    );
    /// @notice The curator voided every directive signed under the previous nonce.
    /// @param id The strategy
    /// @param nonce The strategy's new nonce
    event DirectivesCancelled(uint256 indexed id, uint64 nonce);
    /// @notice A strategy entered safe mode: directives and deposits stop, withdrawals do not.
    /// @param id The strategy
    /// @param by Who triggered it
    event SafeModeEntered(uint256 indexed id, address indexed by);

    error PoolNotRegistered();
    error InvalidCharter();
    /// @notice The charter's bounty, paid on every rebalance it allows in an epoch, is more than the pool permits.
    error BountyAboveLimit();
    error ZeroAddress();
    error AlreadySeeded();
    error DepositTooSmall();
    error SlippageExceeded();
    error CapacityExceeded();
    error SafeModeActive();
    error TooManyRanges();
    /// @notice The caller is not the strategy's curator.
    error OnlyCurator();
    /// @notice Only the account that opened the strategy, or its curator, makes the first deposit.
    error OnlyCreatorOrCurator();

    constructor(
        IPoolManager poolManager_,
        ICharterHook hook_,
        CharterSharesFactory sharesFactory_,
        uint32 minTimelock_,
        uint32 minEpochLength_,
        IProtocolFee protocolFee_
    ) SafeCallback(poolManager_) {
        if (address(hook_) == address(0) || address(sharesFactory_) == address(0)) {
            revert ZeroAddress();
        }
        hook = hook_;
        sharesFactory = sharesFactory_;
        minTimelock = minTimelock_;
        minEpochLength = minEpochLength_;
        protocolFee = protocolFee_;
        // Built here, from this constructor's own arguments, so that the views can never be
        // deployed with other settings than the vault's or swapped for other code.
        views = address(
            new CharterVaultViews(poolManager_, hook_, sharesFactory_, minTimelock_, minEpochLength_, protocolFee_)
        );
    }

    // ---------------------------------------------------------------------
    // Strategies
    // ---------------------------------------------------------------------

    /// @notice Open a strategy on a Charter pool. Permissionless.
    /// @param key The pool, which must have been created through the Charter hook
    /// @param charter_ The strategy's rulebook
    /// @param curator The address whose signature authorises directives
    function createStrategy(
        PoolKey calldata key,
        Charter calldata charter_,
        address curator,
        string calldata name,
        string calldata symbol
    ) external returns (uint256 id) {
        if (curator == address(0)) revert ZeroAddress();
        PoolId poolId = key.toId();
        if (address(key.hooks) != address(hook) || !hook.isRegistered(poolId)) revert PoolNotRegistered();
        _validateCharter(charter_, key.tickSpacing, poolId);

        id = ++_strategyCount;
        bytes32 charterHash = keccak256(abi.encode(charter_));
        CharterShares shares = sharesFactory.deploy(name, symbol, id);

        Strategy storage s = _strategies[id];
        s.poolId = poolId;
        s.curator = curator;
        s.creator = msg.sender;
        s.shares = shares;
        s.charterHash = charterHash;
        _charters[id] = charter_;
        _poolKeys[poolId] = key;

        emit StrategyCreated(id, poolId, curator, address(shares), charterHash, charter_);
    }

    // ---------------------------------------------------------------------
    // Deposits and withdrawals
    // ---------------------------------------------------------------------

    /// @notice First deposit into a strategy. Tokens start as idle inventory. Only the account
    ///         that opened the strategy, or its curator, may make it, and it must be worth at
    ///         least one whole quote token.
    /// @dev Shares equal the deposit's value at the reference price, in 18 decimals. The worth
    ///      of CharterLimits.MINIMUM_SHARES units of the quote token is locked. This is the only
    ///      mint that reads the oracle price. The strategy's first epoch starts here.
    ///      A first deposit sets the token mix every later deposit must match and the inventory
    ///      the first epoch is measured against, so it is not left to any caller or any size.
    /// @return shares Shares minted to `recipient`
    function seed(uint256 id, uint256 amount0, uint256 amount1, address recipient)
        external
        nonReentrant
        returns (uint256 shares)
    {
        Strategy storage s = _get(id);
        if (msg.sender != s.creator && msg.sender != s.curator) revert OnlyCreatorOrCurator();
        if (s.safeMode) revert SafeModeActive();
        if (s.shares.totalSupply() != 0) revert AlreadySeeded();

        PoolConfig memory cfg = hook.poolConfig(s.poolId);
        Reference memory ref = CharterReference.usable(cfg, s.poolId);
        uint256 value = CharterMath.quoteValue(cfg.quoteIsToken0, amount0, amount1, ref.sqrtPriceX96);
        if (value > _capacity(cfg, s.tier)) revert CapacityExceeded();

        uint256 total = FullMath.mulDiv(value, 1e18, 10 ** cfg.quoteDecimals);
        uint256 locked = CharterLimits.lockedShares(cfg.quoteDecimals);
        if (total < CharterLimits.MINIMUM_FIRST_DEPOSIT || total <= locked) revert DepositTooSmall();

        poolManager.unlock(abi.encode(Action.Seed, abi.encode(id, amount0, amount1, msg.sender)));

        shares = total - locked;
        s.shares.mint(DEAD, locked);
        s.shares.mint(recipient, shares);
        CharterEpochs.open(s, amount0, amount1, total);
        emit Deposited(id, msg.sender, recipient, shares, amount0, amount1);
    }

    /// @notice Mint `shares` by adding the same fraction to every position and idle balance.
    /// @dev The mint itself uses no price: the depositor contributes exactly their share of
    ///      everything, so it is neutral at any pool price. Rounding goes against the depositor.
    ///
    ///      A deposit starts with a mark, which sets aside in escrow the performance fee on any
    ///      gain made so far. The new shares are priced with that escrow in the supply, so they
    ///      do not pay the fee on a gain made before they existed. The mark needs a usable
    ///      reference, as the capacity check does, so deposits pause without one.
    ///      Withdrawals do not.
    /// @return amount0 token0 paid
    /// @return amount1 token1 paid
    function deposit(uint256 id, uint256 shares, uint256 amount0Max, uint256 amount1Max, address recipient)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        Strategy storage s = _get(id);
        if (shares == 0) revert ZeroShares();
        if (s.safeMode) revert SafeModeActive();
        // Reverts NotSeeded before a first deposit.
        _mark(id);
        uint256 supply = s.shares.totalSupply();

        bytes memory out = poolManager.unlock(abi.encode(Action.Deposit, abi.encode(id, shares, supply, msg.sender)));
        (amount0, amount1) = abi.decode(out, (uint256, uint256));
        if (amount0 > amount0Max || amount1 > amount1Max) revert SlippageExceeded();

        s.shares.mint(recipient, shares);

        // Capacity is checked on the state after the deposit. It reads the oracle,
        // so deposits pause while the reference is unavailable. Withdrawals do not.
        PoolConfig memory cfg = hook.poolConfig(s.poolId);
        Reference memory ref = CharterReference.usable(cfg, s.poolId);
        (uint256 a0, uint256 a1) = _amountsAt(id, ref.sqrtPriceX96);
        if (CharterMath.quoteValue(cfg.quoteIsToken0, a0, a1, ref.sqrtPriceX96) > _capacity(cfg, s.tier)) {
            revert CapacityExceeded();
        }

        // A strategy every holder has left keeps only the locked shares' dust, which is not
        // scored. The deposit that finds it so starts the comparison with holding again, from
        // what the strategy holds now. `supply` is the supply before this deposit.
        uint256 hodl = CharterMath.quoteValue(cfg.quoteIsToken0, s.start0, s.start1, ref.sqrtPriceX96);
        if (!CharterLimits.isMeasured(hodl, supply, s.startSupply, cfg.quoteDecimals)) {
            s.start0 = a0;
            s.start1 = a1;
            s.startSupply = supply + shares;
        }

        emit Deposited(id, msg.sender, recipient, shares, amount0, amount1);
    }

    /// @notice Burn `shares` for the same fraction of every position and idle balance.
    /// @dev Reads no oracle, has no pause and triggers no hook callback. Nothing in Charter
    ///      can block it. The caller receives the strategy's current token mix.
    function withdraw(uint256 id, uint256 shares, uint256 amount0Min, uint256 amount1Min, address recipient)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        Strategy storage s = _get(id);
        if (shares == 0) revert ZeroShares();
        if (recipient == address(0)) revert ZeroAddress();
        uint256 supply = s.shares.totalSupply();
        s.shares.burn(msg.sender, shares);

        bytes memory out = poolManager.unlock(abi.encode(Action.Withdraw, abi.encode(id, shares, supply, recipient)));
        (amount0, amount1) = abi.decode(out, (uint256, uint256));
        if (amount0 < amount0Min || amount1 < amount1Min) revert SlippageExceeded();

        emit Withdrawn(id, msg.sender, recipient, shares, amount0, amount1);
    }

    // ---------------------------------------------------------------------
    // Directives
    // ---------------------------------------------------------------------

    /// @notice Run a rebalance the curator has signed. Anyone may submit it, for the charter's bounty.
    /// @dev It runs only if every check passes, in this order: the strategy is not in safe
    ///      mode; the directive was signed under the current charter; the signature is the
    ///      curator's; the nonce is current; the time window is open; the rate limits allow
    ///      it; the reference is usable and the pool price is close to it; the reference is
    ///      inside the trigger band; the ranges fit the charter; the pool policy accepts them.
    ///      Several directives may share a nonce: the first to run voids the rest.
    /// @param d The directive
    /// @param signature The curator's EIP-712 signature over it
    function execute(Directive calldata d, bytes calldata signature) external nonReentrant {
        uint256 id = d.strategyId;
        Strategy storage s = _get(id);
        if (s.safeMode) revert SafeModeActive();
        Charter storage c = _charters[id];

        // The rebalance limit counts within an epoch, and only `checkpoint` ends one.
        uint16 rebalances = s.rebalancesThisEpoch;
        uint64 nonce = s.nonce;
        CharterDirectives.checkAuthority(
            d, signature, CharterDirectives.Authority(s.curator, s.charterHash, nonce, s.lastRebalanceAt, rebalances), c
        );

        PoolConfig memory cfg = hook.poolConfig(s.poolId);
        Reference memory ref = CharterReference.usable(cfg, s.poolId);
        (, int24 poolTick,,) = poolManager.getSlot0(s.poolId);
        CharterDirectives.checkPlacement(d, c, _poolKeys[s.poolId], poolTick, ref, cfg.policy);

        s.nonce = nonce + 1;
        s.lastRebalanceAt = uint64(block.timestamp);
        s.rebalancesThisEpoch = rebalances + 1;

        Bounty memory bounty = Bounty(msg.sender, c.executorBounty, cfg.quoteIsToken0);
        bytes memory out = poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(id, d.ranges, bounty)));
        emit DirectiveExecuted(
            id, nonce, msg.sender, poolTick, ref.tick, abi.decode(out, (uint256)), d.ranges, _positions[id]
        );
    }

    /// @notice Void every directive signed under the strategy's current nonce. Curator only.
    /// @param id The strategy
    function cancel(uint256 id) external {
        Strategy storage s = _get(id);
        if (msg.sender != s.curator) revert OnlyCurator();
        uint64 nonce = s.nonce + 1;
        s.nonce = nonce;
        emit DirectivesCancelled(id, nonce);
    }

    /// @notice Put the strategy into safe mode at once. Curator only.
    /// @dev The curator's answer to a leaked key: it stops every directive and deposit without
    ///      waiting for a timelock. It only tightens, so it needs no notice. Withdrawals stay
    ///      open. Nothing reopens a strategy yet; that arrives with the rest of safe mode.
    /// @param id The strategy
    function freeze(uint256 id) external {
        Strategy storage s = _get(id);
        if (msg.sender != s.curator) revert OnlyCurator();
        if (s.safeMode) revert SafeModeActive();
        s.safeMode = true;
        emit SafeModeEntered(id, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Track record
    // ---------------------------------------------------------------------

    /// @notice Close a strategy's epoch once it has run its length. Anyone may call.
    /// @dev Measures the strategy against holding the tokens it began the epoch with, at the
    ///      oracle reference and with the fees its positions have earned counted in. The
    ///      result mints the curator's performance fee, moves the capacity tier, starts safe
    ///      mode if the drawdown limit is broken, and resets the rebalance count. It reverts
    ///      while the reference is unusable or the pool's policy forbids a mark. The lock
    ///      keeps a mark from running in the middle of a deposit, withdrawal or rebalance.
    ///      See CharterEpochs.
    /// @param id The strategy
    function checkpoint(uint256 id) external nonReentrant {
        _mark(id);
    }

    /// @notice Test a strategy's drawdown limit on live values, without waiting for its epoch
    ///         to end. Anyone may call. It starts safe mode if the limit is broken.
    /// @param id The strategy
    function poke(uint256 id) external nonReentrant {
        _mark(id);
    }

    /// @dev `checkpoint`, `poke` and `deposit` share this one call, and which of them was called
    ///      decides what the mark does after it has set the performance fee aside: close the
    ///      epoch, test the drawdown limit, or nothing more. Written so, they compile to a
    ///      single copy of the call, which saves the vault code. Call it from nowhere else.
    function _mark(uint256 id) internal {
        CharterEpochs.mark(
            _strategies,
            _charters,
            _positions,
            poolManager,
            hook,
            protocolFee,
            id,
            msg.sender,
            msg.sig == this.checkpoint.selector
                ? CharterEpochs.Step.Close
                : msg.sig == this.poke.selector ? CharterEpochs.Step.Poke : CharterEpochs.Step.Accrue
        );
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Serves every view and getter of the vault: `strategy`, `charterOf`, `navOf`,
    ///         `previewDeposit` and the rest. CharterVaultViews lists them.
    /// @dev A call the vault does not implement is run by `views` against this contract's
    ///      storage. Every function of that contract is `view` or `pure`, which the compiler
    ///      holds to changing no state, so nothing reached through here can alter the vault.
    ///      A selector neither contract has reverts with no data, as it would without this.
    ///      It takes no ether.
    fallback() external {
        address target = views;
        assembly ("memory-safe") {
            // Memory past the free pointer is scratch space here: the call ends in this block.
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := delegatecall(gas(), target, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if iszero(ok) { revert(p, returndatasize()) }
            return(p, returndatasize())
        }
    }

    // ---------------------------------------------------------------------
    // PoolManager callback
    // ---------------------------------------------------------------------

    function _unlockCallback(bytes calldata data) internal override returns (bytes memory) {
        (Action action, bytes memory payload) = abi.decode(data, (Action, bytes));

        if (action == Action.Deposit) {
            (uint256 id, uint256 shares, uint256 supply, address payer) =
                abi.decode(payload, (uint256, uint256, uint256, address));
            (uint256 pay0, uint256 pay1) = _doDeposit(id, shares, supply, payer);
            return abi.encode(pay0, pay1);
        }
        if (action == Action.Withdraw) {
            (uint256 id, uint256 shares, uint256 supply, address recipient) =
                abi.decode(payload, (uint256, uint256, uint256, address));
            (uint256 out0, uint256 out1) = _doWithdraw(id, shares, supply, recipient);
            return abi.encode(out0, out1);
        }
        if (action == Action.Seed) {
            (uint256 id, uint256 amount0, uint256 amount1, address payer) =
                abi.decode(payload, (uint256, uint256, uint256, address));
            _doSeed(id, amount0, amount1, payer);
            return "";
        }
        // Action.Rebalance
        (uint256 rid, Range[] memory ranges, Bounty memory bounty) = abi.decode(payload, (uint256, Range[], Bounty));
        return abi.encode(_doRebalance(rid, ranges, bounty));
    }

    function _doSeed(uint256 id, uint256 amount0, uint256 amount1, address payer) internal {
        Strategy storage s = _strategies[id];
        PoolKey memory key = _poolKeys[s.poolId];

        s.idle0 += amount0;
        s.idle1 += amount1;
        _adjustClaims(key.currency0, amount0.toInt256());
        _adjustClaims(key.currency1, amount1.toInt256());
        _pull(key.currency0, payer, amount0);
        _pull(key.currency1, payer, amount1);
    }

    function _doDeposit(uint256 id, uint256 shares, uint256 supply, address payer)
        internal
        returns (uint256 pay0, uint256 pay1)
    {
        Strategy storage s = _strategies[id];
        PoolKey memory key = _poolKeys[s.poolId];
        Position[] storage ps = _positions[id];

        uint256 fees0;
        uint256 fees1;
        for (uint256 i; i < ps.length; ++i) {
            Position storage p = ps[i];
            if (p.liquidity == 0) continue;
            uint128 add = FullMath.mulDivRoundingUp(p.liquidity, shares, supply).toUint128();
            (BalanceDelta delta, BalanceDelta fees) = _modify(key, p.tickLower, p.tickUpper, int256(uint256(add)), id);
            // delta = principal (owed by the depositor, negative) + fees (owed to the strategy)
            pay0 += uint256(int256(fees.amount0()) - int256(delta.amount0()));
            pay1 += uint256(int256(fees.amount1()) - int256(delta.amount1()));
            fees0 += uint256(uint128(fees.amount0()));
            fees1 += uint256(uint128(fees.amount1()));
            p.liquidity += add;
        }

        // Fees collected above belong to existing holders, so they enter idle before
        // the depositor's share of idle is computed.
        uint256 idle0 = s.idle0 + fees0;
        uint256 idle1 = s.idle1 + fees1;
        uint256 add0 = FullMath.mulDivRoundingUp(idle0, shares, supply);
        uint256 add1 = FullMath.mulDivRoundingUp(idle1, shares, supply);
        s.idle0 = idle0 + add0;
        s.idle1 = idle1 + add1;
        _adjustClaims(key.currency0, (fees0 + add0).toInt256());
        _adjustClaims(key.currency1, (fees1 + add1).toInt256());

        pay0 += add0;
        pay1 += add1;
        _pull(key.currency0, payer, pay0);
        _pull(key.currency1, payer, pay1);
    }

    function _doWithdraw(uint256 id, uint256 shares, uint256 supply, address recipient)
        internal
        returns (uint256 out0, uint256 out1)
    {
        Strategy storage s = _strategies[id];
        PoolKey memory key = _poolKeys[s.poolId];
        Position[] storage ps = _positions[id];

        uint256 fees0;
        uint256 fees1;
        for (uint256 i; i < ps.length; ++i) {
            Position storage p = ps[i];
            if (p.liquidity == 0) continue;
            uint128 remove = FullMath.mulDiv(p.liquidity, shares, supply).toUint128();
            // A zero delta still collects the position's fees.
            (BalanceDelta delta, BalanceDelta fees) =
                _modify(key, p.tickLower, p.tickUpper, -int256(uint256(remove)), id);
            // delta = principal (owed to the withdrawer) + fees (owed to the strategy)
            out0 += uint256(int256(delta.amount0()) - int256(fees.amount0()));
            out1 += uint256(int256(delta.amount1()) - int256(fees.amount1()));
            fees0 += uint256(uint128(fees.amount0()));
            fees1 += uint256(uint128(fees.amount1()));
            p.liquidity -= remove;
        }

        uint256 idle0 = s.idle0 + fees0;
        uint256 idle1 = s.idle1 + fees1;
        uint256 take0 = FullMath.mulDiv(idle0, shares, supply);
        uint256 take1 = FullMath.mulDiv(idle1, shares, supply);
        s.idle0 = idle0 - take0;
        s.idle1 = idle1 - take1;
        _adjustClaims(key.currency0, fees0.toInt256() - take0.toInt256());
        _adjustClaims(key.currency1, fees1.toInt256() - take1.toInt256());

        out0 += take0;
        out1 += take1;
        if (out0 > 0) poolManager.take(key.currency0, recipient, out0);
        if (out1 > 0) poolManager.take(key.currency1, recipient, out1);
    }

    /// @dev The no-swap rebalance: remove every position, pay the bounty in the quote token,
    ///      then place what is left into `ranges` by budget. Whatever does not fit stays idle.
    ///      Callers must have checked the ranges against the charter; this function only
    ///      moves liquidity.
    /// @return paid Quote tokens sent to the executor: the bounty, or all the strategy holds if that is less
    function _doRebalance(uint256 id, Range[] memory ranges, Bounty memory bounty) internal returns (uint256 paid) {
        if (ranges.length > CharterLimits.MAX_RANGES) revert TooManyRanges();
        Strategy storage s = _strategies[id];
        PoolKey memory key = _poolKeys[s.poolId];

        (uint256 total0, uint256 total1) = _removeAll(id, key);
        total0 += s.idle0;
        total1 += s.idle1;
        if (bounty.max != 0) {
            uint256 held = bounty.inToken0 ? total0 : total1;
            paid = bounty.max < held ? bounty.max : held;
            if (bounty.inToken0) total0 -= paid;
            else total1 -= paid;
            if (paid != 0) poolManager.take(bounty.inToken0 ? key.currency0 : key.currency1, bounty.executor, paid);
        }
        (uint256 used0, uint256 used1) = _placeAll(id, key, ranges, total0, total1);

        uint256 idle0 = total0 - used0;
        uint256 idle1 = total1 - used1;
        _adjustClaims(key.currency0, idle0.toInt256() - s.idle0.toInt256());
        _adjustClaims(key.currency1, idle1.toInt256() - s.idle1.toInt256());
        s.idle0 = idle0;
        s.idle1 = idle1;

        emit Rebalanced(id, _positions[id].length, idle0, idle1);
    }

    /// @dev Remove every position of a strategy. Returns principal plus fees credited.
    function _removeAll(uint256 id, PoolKey memory key) internal returns (uint256 credit0, uint256 credit1) {
        Position[] storage old = _positions[id];
        uint256 n = old.length;
        for (uint256 i; i < n; ++i) {
            Position memory p = old[i];
            if (p.liquidity == 0) continue;
            (BalanceDelta delta,) = _modify(key, p.tickLower, p.tickUpper, -int256(uint256(p.liquidity)), id);
            credit0 += uint256(uint128(delta.amount0()));
            credit1 += uint256(uint128(delta.amount1()));
        }
        delete _positions[id];
    }

    /// @dev Mint each range with the liquidity its budgets allow at the current pool price.
    function _placeAll(uint256 id, PoolKey memory key, Range[] memory ranges, uint256 total0, uint256 total1)
        internal
        returns (uint256 used0, uint256 used1)
    {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        for (uint256 i; i < ranges.length; ++i) {
            Range memory r = ranges[i];
            (uint256 u0, uint256 u1) =
                _place(id, key, r, sqrtPriceX96, total0 * r.share0Bps / BPS, total1 * r.share1Bps / BPS);
            used0 += u0;
            used1 += u1;
        }
    }

    function _place(
        uint256 id,
        PoolKey memory key,
        Range memory r,
        uint160 sqrtPriceX96,
        uint256 budget0,
        uint256 budget1
    ) internal returns (uint256 used0, uint256 used1) {
        uint128 liquidity = CharterMath.fitLiquidity(sqrtPriceX96, r.tickLower, r.tickUpper, budget0, budget1);
        if (liquidity == 0) return (0, 0);
        (BalanceDelta delta,) = _modify(key, r.tickLower, r.tickUpper, int256(uint256(liquidity)), id);
        used0 = uint256(uint128(-delta.amount0()));
        used1 = uint256(uint128(-delta.amount1()));
        _positions[id].push(Position(r.tickLower, r.tickUpper, liquidity));
    }

    /// @dev Change one of a strategy's positions. Positions are salted with the strategy id.
    function _modify(PoolKey memory key, int24 tickLower, int24 tickUpper, int256 liquidityDelta, uint256 id)
        internal
        returns (BalanceDelta delta, BalanceDelta fees)
    {
        return poolManager.modifyLiquidity(
            key, ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(id)), ""
        );
    }

    // ---------------------------------------------------------------------
    // Internal helpers
    // ---------------------------------------------------------------------

    /// @dev Every charter a strategy takes on must pass here, at creation and at any later change.
    function _validateCharter(Charter calldata c, int24 tickSpacing, PoolId poolId) internal view {
        uint24 spacing = uint24(tickSpacing);
        // A zero-length epoch would restart the rebalance count on every call.
        if (
            c.maxRanges == 0 || c.maxRanges > CharterLimits.MAX_RANGES || c.minWidth < spacing
                || c.minWidth > c.maxWidth || c.maxSpotDeviation == 0 || c.maxRebalancesPerEpoch == 0 || c.epochLength == 0
                || c.epochLength < minEpochLength || c.performanceFeeBps > CharterLimits.MAX_PERFORMANCE_FEE_BPS
                || c.maxDrawdownBps == 0 || c.maxDrawdownBps > BPS || c.safeWidth < spacing || c.timelock < minTimelock
        ) revert InvalidCharter();
        // The bounty is the one payment a rebalance makes, and the curator may collect it by
        // executing their own directives. So the pool bounds what an epoch of them can cost.
        if (uint256(c.executorBounty) * c.maxRebalancesPerEpoch > hook.poolConfig(poolId).maxBountyPerEpoch) {
            revert BountyAboveLimit();
        }
    }

    /// @dev Mint (positive) or burn (negative) the vault's ERC-6909 claims on a currency.
    function _adjustClaims(Currency currency, int256 amount) internal {
        if (amount > 0) {
            poolManager.mint(address(this), currency.toId(), uint256(amount));
        } else if (amount < 0) {
            poolManager.burn(address(this), currency.toId(), uint256(-amount));
        }
    }

    /// @dev Pay the PoolManager with ERC-20 tokens pulled from `payer`.
    function _pull(Currency currency, address payer, uint256 amount) internal {
        if (amount == 0) return;
        poolManager.sync(currency);
        IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(poolManager), amount);
        poolManager.settle();
    }
}
