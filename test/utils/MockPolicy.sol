// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IPoolPolicy} from "../../src/interfaces/IPoolPolicy.sol";
import {Range, Reference} from "../../src/libraries/CharterTypes.sol";

/// @notice Test policy with a settable fee, halt switch and verdicts on directives and marks.
contract MockPolicy is IPoolPolicy {
    uint24 public fee = 3000;
    bool public halted;
    bool public rejectsDirectives;
    bool public forbidsCheckpoints;

    function setRejectsDirectives(bool rejects) external {
        rejectsDirectives = rejects;
    }

    function setForbidsCheckpoints(bool forbids) external {
        forbidsCheckpoints = forbids;
    }

    function set(uint24 fee_, bool halted_) external {
        fee = fee_;
        halted = halted_;
    }

    function swapFee(PoolKey calldata, bool, int24, Reference calldata) external view returns (uint24, bool) {
        return (fee, halted);
    }

    function checkDirective(PoolKey calldata, Range[] calldata, Reference calldata) external view returns (bool) {
        return !rejectsDirectives;
    }

    function canCheckpoint(Reference calldata) external view returns (bool) {
        return !forbidsCheckpoints;
    }
}
