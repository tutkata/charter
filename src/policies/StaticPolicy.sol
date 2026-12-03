// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {IPoolPolicy} from "../interfaces/IPoolPolicy.sol";
import {Range, Reference} from "../libraries/CharterTypes.sol";

/// @title StaticPolicy
/// @notice Fixed swap fee and no extra directive rules. The baseline policy.
contract StaticPolicy is IPoolPolicy {
    uint24 public immutable fee;

    error FeeTooHigh();

    constructor(uint24 fee_) {
        if (fee_ > LPFeeLibrary.MAX_LP_FEE) revert FeeTooHigh();
        fee = fee_;
    }

    function swapFee(PoolKey calldata, bool, int24, Reference calldata) external view returns (uint24, bool) {
        return (fee, false);
    }

    function checkDirective(PoolKey calldata, Range[] calldata, Reference calldata) external pure returns (bool) {
        return true;
    }

    function canCheckpoint(Reference calldata) external pure returns (bool) {
        return true;
    }
}
