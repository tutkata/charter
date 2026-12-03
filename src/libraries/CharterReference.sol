// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/src/types/PoolId.sol";

import {PoolConfig} from "../interfaces/ICharterHook.sol";
import {MarketStatus, Reference} from "./CharterTypes.sol";

/// @title CharterReference
/// @notice The one test of whether a pool's reference price may be relied on.
/// @dev The function is internal, so it is compiled into whatever uses it. The vault and
///      CharterEpochs therefore apply the same rule from a single source.
library CharterReference {
    /// @notice The oracle has no price for the pool, or does not know the market's status.
    error ReferenceUnavailable();
    /// @notice The market is open and the reference is older than the pool allows.
    error ReferenceStale();

    /// @notice The reference for a pool, or a revert if it cannot be relied on.
    /// @dev A closed market's last price is accepted at any age; an open market's is not.
    /// @param cfg The pool's configuration
    /// @param poolId The pool
    /// @return ref The reference
    function usable(PoolConfig memory cfg, PoolId poolId) internal view returns (Reference memory ref) {
        ref = cfg.oracle.getReference(poolId);
        if (ref.status == MarketStatus.Unknown || ref.sqrtPriceX96 == 0) revert ReferenceUnavailable();
        if (ref.status == MarketStatus.Open && block.timestamp > uint256(ref.updatedAt) + cfg.maxReferenceAge) {
            revert ReferenceStale();
        }
    }
}
