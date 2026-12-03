// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";

import {CharterSharesFactory} from "./CharterSharesFactory.sol";
import {CharterVaultBase} from "./base/CharterVaultBase.sol";
import {ICharterHook, PoolConfig} from "./interfaces/ICharterHook.sol";
import {IProtocolFee} from "./interfaces/IProtocolFee.sol";
import {CharterDirectives} from "./libraries/CharterDirectives.sol";
import {CharterEpochs} from "./libraries/CharterEpochs.sol";
import {CharterLimits} from "./libraries/CharterLimits.sol";
import {CharterMath} from "./libraries/CharterMath.sol";
import {CharterReference} from "./libraries/CharterReference.sol";
import {Charter, Directive, Position, Reference, Strategy} from "./libraries/CharterTypes.sol";

/// @title CharterVaultViews
/// @notice Every view and getter of CharterVault. Call them on the vault's address, not on
///         this contract's.
/// @dev The vault creates this contract in its constructor and forwards to it, by
///      delegatecall, any call it does not implement itself. The functions here therefore
///      read the vault's storage, and `address(this)` is the vault. They live here because
///      together they are about 3.7 KB of code that the vault's 24 KB limit has no room for.
///
///      Every function must stay `view` or `pure`. The compiler refuses a state change in
///      such a function, so nothing reached through the vault's fallback can alter the vault.
///      A function that writes must never be added here; a test reads this contract's ABI
///      and fails if one is.
///
///      Called directly, this contract reads its own empty storage: it has no strategies, and
///      `domainSeparator` names this address, under which no directive is valid.
contract CharterVaultViews is CharterVaultBase {
    using StateLibrary for IPoolManager;

    /// @notice Most ranges a strategy may hold at once.
    uint8 public constant MAX_RANGES = CharterLimits.MAX_RANGES;
    /// @notice Highest performance fee a charter may set.
    uint16 public constant MAX_PERFORMANCE_FEE_BPS = CharterLimits.MAX_PERFORMANCE_FEE_BPS;
    /// @notice Smallest units of the quote token whose worth of shares is locked forever at a
    ///         first deposit. `lockedShares` gives the share count for a strategy.
    uint256 public constant MINIMUM_SHARES = CharterLimits.MINIMUM_SHARES;

    // A contract's immutables are part of its own code, so the vault's cannot be read from
    // here. These are copies, set from the same constructor arguments as the vault's.

    /// @dev The vault serves `poolManager()` itself.
    IPoolManager internal immutable poolManager;
    /// @notice The Charter hook. A strategy can only be created on a pool registered with it.
    ICharterHook public immutable hook;
    /// @notice Deploys each strategy's share token.
    CharterSharesFactory public immutable sharesFactory;
    /// @notice Sets the protocol's cut of performance fees. The zero address means there is none.
    IProtocolFee public immutable protocolFee;
    /// @notice Shortest timelock a charter may set.
    uint32 public immutable minTimelock;
    /// @notice Shortest epoch a charter may set.
    uint32 public immutable minEpochLength;

    /// @dev Takes the vault's own constructor arguments, in the same order.
    constructor(
        IPoolManager poolManager_,
        ICharterHook hook_,
        CharterSharesFactory sharesFactory_,
        uint32 minTimelock_,
        uint32 minEpochLength_,
        IProtocolFee protocolFee_
    ) {
        poolManager = poolManager_;
        hook = hook_;
        sharesFactory = sharesFactory_;
        minTimelock = minTimelock_;
        minEpochLength = minEpochLength_;
        protocolFee = protocolFee_;
    }

    /// @notice How many strategies have been created. Their ids run from 1 to this number.
    function strategyCount() external view returns (uint256) {
        return _strategyCount;
    }

    /// @notice A strategy's state: its pool, curator, share token, idle balances and record.
    /// @param id The strategy
    function strategy(uint256 id) external view returns (Strategy memory) {
        return _get(id);
    }

    /// @notice A strategy's charter.
    /// @param id The strategy
    function charterOf(uint256 id) external view returns (Charter memory) {
        _get(id);
        return _charters[id];
    }

    /// @notice The positions a strategy holds, with the liquidity of each.
    /// @param id The strategy
    function positionsOf(uint256 id) external view returns (Position[] memory) {
        _get(id);
        return _positions[id];
    }

    /// @notice The pool a strategy provides liquidity to.
    /// @param id The strategy
    function poolKeyOf(uint256 id) external view returns (PoolKey memory) {
        return _poolKeys[_get(id).poolId];
    }

    /// @notice Deposit capacity of a strategy at its current tier, in the quote token.
    /// @param id The strategy
    function capacityOf(uint256 id) external view returns (uint256) {
        Strategy storage s = _get(id);
        return _capacity(hook.poolConfig(s.poolId), s.tier);
    }

    /// @notice Strategy value at the oracle reference price, in the quote token.
    /// @dev Positions are valued as if the pool sat at the reference price, which is their
    ///      value after arbitrage. Fees not yet collected are excluded.
    /// @param id The strategy
    function navOf(uint256 id) external view returns (uint256 nav) {
        Strategy storage s = _get(id);
        PoolConfig memory cfg = hook.poolConfig(s.poolId);
        Reference memory ref = CharterReference.usable(cfg, s.poolId);
        (uint256 a0, uint256 a1) = _amountsAt(id, ref.sqrtPriceX96);
        nav = CharterMath.quoteValue(cfg.quoteIsToken0, a0, a1, ref.sqrtPriceX96);
    }

    /// @notice Token amounts a strategy holds at the pool's current price, fees excluded.
    /// @param id The strategy
    function totalAmounts(uint256 id) external view returns (uint256 amount0, uint256 amount1) {
        Strategy storage s = _get(id);
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(s.poolId);
        return _amountsAt(id, sqrtPriceX96);
    }

    /// @notice The EIP-712 domain separator that directives for this vault are signed under.
    /// @return The domain separator for the vault on the current chain
    function domainSeparator() external view returns (bytes32) {
        return CharterDirectives.domainSeparator();
    }

    /// @notice The EIP-712 digest a curator signs to authorise `d` on this vault and chain.
    /// @param d The directive
    /// @return The digest
    function directiveDigest(Directive calldata d) external view returns (bytes32) {
        return CharterDirectives.digest(d);
    }

    /// @notice Shares locked forever at a strategy's first deposit: the worth of
    ///         MINIMUM_SHARES of the smallest units of its pool's quote token.
    /// @param id The strategy
    function lockedShares(uint256 id) external view returns (uint256) {
        return CharterLimits.lockedShares(hook.poolConfig(_get(id).poolId).quoteDecimals);
    }

    /// @notice Tokens a `deposit` of `shares` would take if it ran now.
    /// @dev Exact for the current state, including the depositor's share of fees the positions
    ///      have earned and not yet collected, and the fee escrow the deposit's own mark would
    ///      mint or burn first. A trade or a new reference before the deposit changes the
    ///      amounts, so leave a margin in `amount0Max` and `amount1Max`. Like the deposit, it
    ///      reverts while the reference is unusable. Capacity and safe mode are not checked
    ///      here; the deposit can still revert on them.
    /// @param id The strategy
    /// @param shares Shares to mint
    /// @return amount0 token0 the deposit would take
    /// @return amount1 token1 the deposit would take
    function previewDeposit(uint256 id, uint256 shares) external view returns (uint256 amount0, uint256 amount1) {
        Strategy storage s = _get(id);
        if (shares == 0) revert ZeroShares();
        if (s.shares.totalSupply() == 0) revert NotSeeded();
        uint256 supply = CharterEpochs.supplyAfterAccrual(_strategies, _charters, _positions, poolManager, hook, id);

        uint256 fees0;
        uint256 fees1;
        (amount0, amount1, fees0, fees1) =
            CharterMath.depositCost(poolManager, s.poolId, bytes32(id), _positions[id], shares, supply);
        amount0 += FullMath.mulDivRoundingUp(s.idle0 + fees0, shares, supply);
        amount1 += FullMath.mulDivRoundingUp(s.idle1 + fees1, shares, supply);
    }
}
