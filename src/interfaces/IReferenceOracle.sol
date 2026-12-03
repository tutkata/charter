// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Reference} from "../libraries/CharterTypes.sol";

/// @notice Supplies the reference price and market status for a pool.
interface IReferenceOracle {
    /// @dev Must revert if no reference has ever been set for the pool.
    function getReference(PoolId id) external view returns (Reference memory);
}
