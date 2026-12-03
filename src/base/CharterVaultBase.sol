// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {PoolConfig} from "../interfaces/ICharterHook.sol";
import {CharterMath} from "../libraries/CharterMath.sol";
import {Charter, Position, Strategy} from "../libraries/CharterTypes.sol";

/// @title CharterVaultBase
/// @notice What the vault and its views share: the storage layout, the strategy lookup and
///         the errors both raise.
/// @dev CharterVaultViews runs by delegatecall from the vault, so it reads the vault's storage
///      with its own idea of where each variable lives. Both contracts take that idea from
///      here, and both inherit this contract first, so that no other base can shift the slots
///      in one of them only. Storage that a view reads must be declared here.
abstract contract CharterVaultBase {
    uint256 internal _strategyCount;

    mapping(uint256 => Strategy) internal _strategies;
    mapping(uint256 => Charter) internal _charters;
    mapping(uint256 => Position[]) internal _positions;
    mapping(PoolId => PoolKey) internal _poolKeys;

    /// @notice No strategy has this id.
    error UnknownStrategy();
    error ZeroShares();
    /// @notice The strategy has had no first deposit.
    error NotSeeded();
    // Raised by CharterReference, and declared here so that they are in both ABIs.
    error ReferenceUnavailable();
    error ReferenceStale();

    function _get(uint256 id) internal view returns (Strategy storage s) {
        s = _strategies[id];
        if (s.curator == address(0)) revert UnknownStrategy();
    }

    function _capacity(PoolConfig memory cfg, uint8 tier) internal pure returns (uint256) {
        return uint256(cfg.baseCapacity) << tier;
    }

    /// @dev Idle balances plus position amounts as if the pool sat at `sqrtPriceX96`.
    function _amountsAt(uint256 id, uint160 sqrtPriceX96) internal view returns (uint256 amount0, uint256 amount1) {
        Strategy storage s = _strategies[id];
        (amount0, amount1) = CharterMath.positionAmounts(_positions[id], sqrtPriceX96);
        amount0 += s.idle0;
        amount1 += s.idle1;
    }
}
