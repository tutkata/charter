// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Range, Reference} from "../libraries/CharterTypes.sol";

/// @notice Pool-level rules: the swap fee, and extra constraints on directives.
/// @dev View logic only. A policy holds no funds and is fixed when the pool is created.
interface IPoolPolicy {
    /// @return feePips LP fee for this swap in hundredths of a bip
    /// @return halt true if the swap must revert
    function swapFee(PoolKey calldata key, bool zeroForOne, int24 poolTick, Reference calldata ref)
        external
        view
        returns (uint24 feePips, bool halt);

    /// @return ok false if the ranges are not acceptable in the current regime
    function checkDirective(PoolKey calldata key, Range[] calldata ranges, Reference calldata ref)
        external
        view
        returns (bool ok);

    /// @return true if an epoch may be closed against this reference
    function canCheckpoint(Reference calldata ref) external view returns (bool);
}
