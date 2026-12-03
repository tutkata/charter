// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "v4-core/src/types/PoolId.sol";
import {CharterShares} from "../CharterShares.sol";

/// @dev The most closes a pool may make a gain outlast before its performance fee is paid,
///      and so the number of recent closes a strategy keeps.
uint8 constant FEE_WAIT_CAPACITY = 8;

/// @notice State of the reference market for a pool's asset.
enum MarketStatus {
    Unknown,
    Closed,
    Open
}

/// @notice A reference price for a pool, in the pool's own token order.
struct Reference {
    uint160 sqrtPriceX96; // sqrt(token1/token0) * 2^96, decimals already adjusted
    int24 tick; // tick at sqrtPriceX96
    MarketStatus status;
    uint64 updatedAt; // time of the price
    uint64 lastOpenAt; // last time the market was seen open
}

/// @notice A strategy's on-chain rulebook. Changes only through the timelock.
struct Charter {
    // Range bounds, in ticks
    uint24 minWidth; // narrowest range a directive may set
    uint24 maxWidth; // widest range
    uint24 maxDistance; // nearest range edge must lie within this of the reference tick
    uint24 maxSpotDeviation; // pool tick must lie within this of the reference tick at execution
    uint8 maxRanges; // ranges per directive, hard cap 4
    // Rate limits
    uint16 maxRebalancesPerEpoch;
    uint32 minRebalanceInterval; // seconds
    // Accounting
    uint32 epochLength; // seconds
    uint16 performanceFeeBps; // share of excess return above the high-water mark
    uint16 maxDrawdownBps; // excess-index drawdown that triggers safe mode
    // Safety and change control
    uint24 safeWidth; // half-width of the safe-mode range
    uint32 timelock; // delay on any charter change, seconds
    uint128 executorBounty; // paid per executed directive, in the quote token
}

/// @notice One target range of a directive and the inventory budgeted to it.
struct Range {
    int24 tickLower;
    int24 tickUpper;
    uint16 share0Bps; // share of the strategy's token0 inventory budgeted to this range
    uint16 share1Bps; // share of its token1 inventory
}

/// @notice A rebalance instruction signed by the curator under a charter.
struct Directive {
    uint256 strategyId;
    bytes32 charterHash; // the charter the curator signed under
    uint64 nonce; // must equal the strategy's current nonce
    uint64 validAfter;
    uint64 deadline;
    int24 triggerTickLower; // executable only while the reference tick is inside this band, edges included
    int24 triggerTickUpper;
    Range[] ranges;
}

/// @notice A liquidity position the vault holds for a strategy.
struct Position {
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
}

/// @notice What the vault stores for one strategy, apart from its charter and its positions.
struct Strategy {
    PoolId poolId;
    address curator;
    address creator; // who opened the strategy; they or the curator make its first deposit
    CharterShares shares;
    bytes32 charterHash;
    uint256 idle0; // undeployed token0, held as claims in the PoolManager
    uint256 idle1;
    uint64 nonce;
    uint8 tier;
    bool safeMode;
    uint64 lastRebalanceAt; // when a directive last ran; 0 if none has
    uint64 epochStart; // when the current epoch began; 0 until the first deposit
    uint16 rebalancesThisEpoch;
    uint32 epoch; // epochs closed so far
    // What the current epoch began with. Holding this inventory is the benchmark.
    uint256 start0;
    uint256 start1;
    uint256 startSupply; // share supply at that moment; 0 until the first deposit
    // The track record, 1e18-scaled. Each starts at 1e18 with the first deposit.
    uint128 excessIndex; // cumulative return over holding, net of performance fees paid and in escrow
    uint128 highWaterMark; // a performance fee is due only on a lasting gain above this
    uint128 peakIndex; // the highest close, which a drawdown is measured from
    uint128 accrualMark; // the index the fee escrow is set aside up to; never below the high-water mark
    // The index at the most recent closes, net of fees: as many as the pool's fee wait. A
    // slot is 0 until a close fills it. A performance fee is due only on a gain that is
    // above all of them.
    uint128[FEE_WAIT_CAPACITY] recentCloses;
    // Shares the vault holds for a performance fee that is earned so far and not yet due.
    // They are minted when a gain is measured, at a deposit, a poke or a close, so that a
    // share minted later does not pay for it. A close pays the curator the part whose gain
    // has lasted; the part whose gain is given back is burned.
    uint256 feeEscrow;
}

/// @notice The performance entry written when an epoch closes.
struct Record {
    uint64 closedAt;
    uint160 refSqrtPriceX96; // reference price used for the mark
    uint128 navPerShare; // one share in whole quote tokens, 1e18-scaled, before any fee shares
    uint128 hodlPerShare; // the start-of-epoch inventory behind one share, at the same price
    uint128 excessIndex; // cumulative, net of performance fees paid and in escrow
    uint128 feeShares; // shares paid to the curator and protocol out of the fee escrow
    uint16 rebalances;
    uint8 tier;
}
