// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/src/types/PoolId.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IReferenceOracle} from "../interfaces/IReferenceOracle.sol";
import {MarketStatus, Reference} from "../libraries/CharterTypes.sol";

/// @title ReplayOracle
/// @notice Reference prices and market status posted by a relayer key.
/// @dev For tests and demos: it replays a recorded price path. It is trusted completely
///      and must not be used with real funds.
contract ReplayOracle is IReferenceOracle {
    address public immutable relayer;

    mapping(PoolId => Reference) internal _refs;

    event ReferencePosted(PoolId indexed id, uint160 sqrtPriceX96, int24 tick, MarketStatus status, uint64 at);

    error OnlyRelayer();
    error NoReference();

    modifier onlyRelayer() {
        if (msg.sender != relayer) revert OnlyRelayer();
        _;
    }

    constructor(address relayer_) {
        relayer = relayer_;
    }

    /// @notice Post a new price together with the market status.
    function post(PoolId id, uint160 sqrtPriceX96, MarketStatus status) external onlyRelayer {
        Reference storage r = _refs[id];
        r.sqrtPriceX96 = sqrtPriceX96;
        r.tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        r.status = status;
        r.updatedAt = uint64(block.timestamp);
        if (status == MarketStatus.Open) r.lastOpenAt = uint64(block.timestamp);
        emit ReferencePosted(id, sqrtPriceX96, r.tick, status, uint64(block.timestamp));
    }

    /// @notice Change the market status and keep the last price, as at a market close.
    function setStatus(PoolId id, MarketStatus status) external onlyRelayer {
        Reference storage r = _refs[id];
        if (r.sqrtPriceX96 == 0) revert NoReference();
        if (r.status == MarketStatus.Open) r.lastOpenAt = uint64(block.timestamp);
        r.status = status;
        emit ReferencePosted(id, r.sqrtPriceX96, r.tick, status, uint64(block.timestamp));
    }

    function getReference(PoolId id) external view returns (Reference memory r) {
        r = _refs[id];
        if (r.sqrtPriceX96 == 0) revert NoReference();
    }
}
