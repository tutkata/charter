// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/src/types/PoolId.sol";
import {IReferenceOracle} from "./IReferenceOracle.sol";
import {IPoolPolicy} from "./IPoolPolicy.sol";

/// @notice Per-pool configuration, fixed when the pool is created.
struct PoolConfig {
    IReferenceOracle oracle;
    IPoolPolicy policy;
    bool quoteIsToken0; // which currency the record is denominated in
    uint8 quoteDecimals;
    uint8 maxTier; // capacity doubles per tier up to this
    uint8 feeWaitEpochs; // closes a gain must outlast before its performance fee is paid; 0 pays at once
    uint32 maxReferenceAge; // seconds a reference may age while the market is open
    uint128 baseCapacity; // tier 0 deposit cap, in the quote token
    uint128 maxBountyPerEpoch; // most a strategy may pay executors in one epoch, in the quote token
}

interface ICharterHook {
    function vault() external view returns (address);
    function isRegistered(PoolId id) external view returns (bool);
    function poolConfig(PoolId id) external view returns (PoolConfig memory);
}
