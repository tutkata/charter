// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {ICharterHook, PoolConfig} from "../interfaces/ICharterHook.sol";
import {IProtocolFee} from "../interfaces/IProtocolFee.sol";
import {CharterLimits} from "./CharterLimits.sol";
import {CharterMath} from "./CharterMath.sol";
import {CharterReference} from "./CharterReference.sol";
import {Charter, FEE_WAIT_CAPACITY, Position, Record, Reference, Strategy} from "./CharterTypes.sol";

/// @title CharterEpochs
/// @notice A strategy's track record. Each epoch it is measured against holding the tokens it
///         began the epoch with, and that one number sets the curator's performance fee, the
///         strategy's capacity tier and whether it enters safe mode.
/// @dev Deployed as a linked library, like CharterMath and CharterDirectives, so this code does
///      not count against the vault's size. It runs by delegatecall: it writes the vault's
///      storage and mints the strategy's shares as the vault. Its events are emitted by the
///      vault but declared here, so a client needs this library's ABI to decode them.
///
///      The performance fee is set aside when a gain is measured and paid when it has lasted.
///      Every mark, before a deposit, at a poke and at a close, mints the fee on the gain since
///      the last one to the vault itself, as shares held in escrow. A share minted after that
///      is priced with those shares in the supply, so it does not pay for a gain it never had.
///      If the gain is given back, a later mark burns the escrow that was for it. A close pays
///      the curator the escrow whose gain has lasted.
///
///      Every index the strategy stores is per share with the escrow counted in the supply:
///      what a holder can redeem. Minting or burning escrow changes what one share is worth
///      without the strategy gaining or losing, so each time the stored indexes are restated
///      by the same factor and the epoch's starting supply is scaled with the supply. The
///      epoch's own result against holding is therefore unchanged by the escrow.
library CharterEpochs {
    /// @dev What a mark is for.
    enum Step {
        Accrue, // set the performance fee aside and nothing more: the start of a deposit
        Poke, // then test the drawdown limit
        Close // then close the epoch and test the drawdown limit

    }

    /// @dev One measurement of a strategy against holding its start-of-epoch inventory.
    struct Mark {
        uint256 amount0; // idle balances, uncollected fees and positions as if the pool sat at the reference price
        uint256 amount1;
        uint256 supply; // share supply now, the fee escrow included
        uint256 startSupply; // the supply the epoch began with, as it stood before this mark
        uint256 nav; // value of those amounts, in the quote token
        uint256 hodl; // value of the start-of-epoch inventory at the same price
        uint256 excess; // value per share over holding's value per share, 1e18-scaled
        uint256 index; // the strategy's index now, before this mark sets any fee aside
        bool measured; // false when all that is left is dust, which is not scored
    }

    uint256 internal constant ONE = 1e18;
    uint256 internal constant BPS = 10_000;
    /// @dev An epoch moves the capacity tier only if it beat or trailed holding by this much:
    ///      one basis point. Rounding in deposits, withdrawals and the mark itself leaves an
    ///      idle strategy a few units either side of exactly 1, which must not move a tier.
    uint256 internal constant TIER_BAND = 1e14;
    /// @dev The most of a performance fee the protocol may take, whatever its fee contract says.
    uint256 internal constant MAX_PROTOCOL_CUT_BPS = 2000;
    uint256 internal constant INDEX_CEILING = type(uint128).max;
    /// @dev Escrow is burned only once the index is below the level it was set aside at by
    ///      more than one part in this many. Rounding leaves a strategy that has not moved a
    ///      few units under that level, which is not a gain given back.
    uint256 internal constant ACCRUAL_SLACK = 1e9;

    /// @notice An epoch was closed and its record written.
    /// @param id The strategy
    /// @param epoch The number of the epoch that closed, counting from 1
    /// @param excess The epoch's value per share over what holding its starting inventory
    ///        would be worth, 1e18-scaled and before any performance fee
    /// @param record The epoch's record
    event EpochClosed(uint256 indexed id, uint32 indexed epoch, uint256 excess, Record record);
    /// @notice A strategy entered safe mode: directives and deposits stop, withdrawals do not.
    /// @dev Declared in the vault as well, which emits the same event for a curator's freeze.
    /// @param id The strategy
    /// @param by Who asked for the mark that found the drawdown limit broken
    event SafeModeEntered(uint256 indexed id, address indexed by);
    /// @notice The fee escrow changed at a mark: shares were minted into it for a gain, or
    ///         shares in it were burned because the gain they were for was given back.
    /// @param id The strategy
    /// @param minted Shares minted to the vault for the escrow
    /// @param burned Escrow shares burned
    /// @param escrow Shares in escrow afterwards
    event FeeAccrued(uint256 indexed id, uint256 minted, uint256 burned, uint256 escrow);

    /// @notice No strategy has this id.
    error UnknownStrategy();
    /// @notice The strategy has had no first deposit, so it has no epoch to measure.
    error NotSeeded();
    /// @notice The current epoch has not run its full length yet.
    error EpochNotElapsed();
    /// @notice The pool's policy does not allow a mark against the current reference.
    error MarkNotAllowed();

    /// @notice Start a strategy's first epoch with its first deposit.
    /// @param s The strategy
    /// @param amount0 token0 of the first deposit
    /// @param amount1 token1 of the first deposit
    /// @param supply Shares the first deposit minted, the locked minimum included
    function open(Strategy storage s, uint256 amount0, uint256 amount1, uint256 supply) external {
        s.start0 = amount0;
        s.start1 = amount1;
        s.startSupply = supply;
        s.excessIndex = uint128(ONE);
        s.highWaterMark = uint128(ONE);
        s.peakIndex = uint128(ONE);
        s.accrualMark = uint128(ONE);
        s.epochStart = uint64(block.timestamp);
    }

    /// @notice Measure a strategy against holding its start-of-epoch inventory and set the
    ///         performance fee on any new gain aside. Then, as `step` says, stop there, or test
    ///         the drawdown limit, or close the epoch and test it.
    /// @dev Everything is valued at the oracle reference, with positions taken as if the pool
    ///      sat at that price, so moving the pool price cannot raise the mark. Fees the
    ///      positions have earned are counted where they lie and are not collected: that
    ///      needs no PoolManager unlock, and they reach idle with the next deposit,
    ///      withdrawal or rebalance. The vault passes its mappings and immutables as they
    ///      are, which costs it less code than looking the strategy up itself.
    /// @param strategies The vault's strategies
    /// @param charters Their charters
    /// @param positionsOf Their positions
    /// @param manager The PoolManager that holds the positions
    /// @param hook The Charter hook, which holds the pool's configuration
    /// @param protocolFee Sets the protocol's cut of fee shares; zero if there is none
    /// @param id The strategy
    /// @param caller Who asked for the mark
    /// @param step What the mark is for
    function mark(
        mapping(uint256 => Strategy) storage strategies,
        mapping(uint256 => Charter) storage charters,
        mapping(uint256 => Position[]) storage positionsOf,
        IPoolManager manager,
        ICharterHook hook,
        IProtocolFee protocolFee,
        uint256 id,
        address caller,
        Step step
    ) external {
        Strategy storage s = strategies[id];
        if (s.curator == address(0)) revert UnknownStrategy();
        if (s.startSupply == 0) revert NotSeeded();
        Charter storage c = charters[id];
        if (step == Step.Close && block.timestamp < uint256(s.epochStart) + c.epochLength) revert EpochNotElapsed();

        (PoolConfig memory cfg, uint160 sqrtPriceX96) = _reference(hook, s.poolId, step != Step.Accrue);
        Mark memory m = _measure(s, positionsOf[id], manager, id, cfg, sqrtPriceX96);
        (uint256 index, uint256 supply) = _accrue(s, c.performanceFeeBps, m, id);
        if (step == Step.Accrue) return;
        if (step == Step.Close) _close(s, c.performanceFeeBps, cfg, sqrtPriceX96, m, index, supply, protocolFee, id);

        // Safe mode starts once the index has fallen more than the charter allows below its peak.
        if (!s.safeMode && index * BPS < uint256(s.peakIndex) * (BPS - c.maxDrawdownBps)) {
            s.safeMode = true;
            emit SafeModeEntered(id, caller);
        }
    }

    /// @notice The share supply a deposit made now would be priced against: the supply once
    ///         the mark that starts every deposit has minted or burned fee escrow.
    /// @dev Reverts where that mark would: on an unusable reference. The strategy must have
    ///      had its first deposit.
    /// @param strategies The vault's strategies
    /// @param charters Their charters
    /// @param positionsOf Their positions
    /// @param manager The PoolManager that holds the positions
    /// @param hook The Charter hook, which holds the pool's configuration
    /// @param id The strategy
    /// @return supply The supply after that mark
    function supplyAfterAccrual(
        mapping(uint256 => Strategy) storage strategies,
        mapping(uint256 => Charter) storage charters,
        mapping(uint256 => Position[]) storage positionsOf,
        IPoolManager manager,
        ICharterHook hook,
        uint256 id
    ) external view returns (uint256 supply) {
        Strategy storage s = strategies[id];
        (PoolConfig memory cfg, uint160 sqrtPriceX96) = _reference(hook, s.poolId, false);
        Mark memory m = _measure(s, positionsOf[id], manager, id, cfg, sqrtPriceX96);
        (uint256 minted, uint256 burned,) = _due(s, charters[id].performanceFeeBps, m);
        supply = m.supply + minted - burned;
    }

    /// @dev The pool's configuration and the reference price a mark may use, or a revert.
    ///      A poke and a close also need the pool's policy to allow a mark. The mark a
    ///      deposit starts with does not: it closes nothing and tests nothing, and whatever
    ///      it sets aside on a closed market's last price the next mark corrects. So a
    ///      deposit waits on the reference exactly as it did before it made a mark.
    function _reference(ICharterHook hook, PoolId poolId, bool needsPolicy)
        private
        view
        returns (PoolConfig memory cfg, uint160 sqrtPriceX96)
    {
        cfg = hook.poolConfig(poolId);
        Reference memory ref = CharterReference.usable(cfg, poolId);
        if (needsPolicy && !cfg.policy.canCheckpoint(ref)) revert MarkNotAllowed();
        sqrtPriceX96 = ref.sqrtPriceX96;
    }

    function _measure(
        Strategy storage s,
        Position[] storage positions,
        IPoolManager manager,
        uint256 id,
        PoolConfig memory cfg,
        uint160 sqrtPriceX96
    ) private view returns (Mark memory m) {
        (m.amount0, m.amount1) = CharterMath.positionAmounts(positions, sqrtPriceX96);
        (uint256 fees0, uint256 fees1) = CharterMath.uncollectedFees(manager, s.poolId, bytes32(id), positions);
        m.amount0 += s.idle0 + fees0;
        m.amount1 += s.idle1 + fees1;
        m.supply = s.shares.totalSupply();
        m.startSupply = s.startSupply;
        m.nav = CharterMath.quoteValue(cfg.quoteIsToken0, m.amount0, m.amount1, sqrtPriceX96);
        m.hodl = CharterMath.quoteValue(cfg.quoteIsToken0, s.start0, s.start1, sqrtPriceX96);

        // Shares minted or burned since the epoch began came and went in kind, so the
        // comparison is per share: today's value is scaled back to the supply the epoch
        // began with. Both steps round down, against the curator.
        //
        // Dust is not scored. Once every holder has left, the locked shares keep a few units,
        // and their ratio has read as a total loss and as a gain of a thousand million times.
        // Such an epoch counts as level; CharterLimits.isMeasured has the rule.
        m.excess = ONE;
        m.measured = CharterLimits.isMeasured(m.hodl, m.supply, m.startSupply, cfg.quoteDecimals);
        if (m.measured) {
            uint256 navAtStartSupply = FullMath.mulDiv(m.nav, m.startSupply, m.supply);
            m.excess = _min(FullMath.mulDiv(navAtStartSupply, ONE, m.hodl), INDEX_CEILING);
        }
        // Both factors are below 2^128, so the product cannot overflow.
        m.index = _min(uint256(s.excessIndex) * m.excess / ONE, INDEX_CEILING);
    }

    /// @dev What a mark would do to the fee escrow now. At most one of `minted` and `burned`
    ///      is not zero.
    ///
    ///      Above the level the escrow was last set aside at, the fee on the gain since is
    ///      due: `cut` of the index, which takes minting `cut / (index - cut)` of the supply.
    ///      Below that level, the escrow keeps the part that the gain still standing above the
    ///      high-water mark would have earned, and the rest is to burn. Both round against
    ///      the curator. A strategy that is not measured does neither.
    /// @return minted Shares to mint into escrow
    /// @return burned Escrow shares to burn
    /// @return cut The part of the index the minted shares take
    function _due(Strategy storage s, uint256 feeBps, Mark memory m)
        private
        view
        returns (uint256 minted, uint256 burned, uint256 cut)
    {
        if (!m.measured) return (0, 0, 0);
        uint256 index = m.index;
        uint256 level = s.accrualMark;
        if (index > level) {
            cut = (index - level) * feeBps / BPS;
            // The fee is at most 30%, so `cut` is less than `index`.
            minted = FullMath.mulDiv(m.supply, cut, index - cut);
        } else {
            uint256 escrow = s.feeEscrow;
            if (escrow != 0 && _isBelow(index, level)) {
                uint256 highWaterMark = s.highWaterMark;
                burned = escrow - (index > highWaterMark ? _partOf(escrow, highWaterMark, index, level, feeBps) : 0);
            }
        }
    }

    /// @dev Set the performance fee on a new gain aside, or burn the escrow for a gain that
    ///      was given back, and restate the record for it.
    /// @return index The index after the mint or the burn
    /// @return supply The share supply after it
    function _accrue(Strategy storage s, uint256 feeBps, Mark memory m, uint256 id)
        private
        returns (uint256 index, uint256 supply)
    {
        index = m.index;
        supply = m.supply;
        (uint256 minted, uint256 burned, uint256 cut) = _due(s, feeBps, m);
        if (minted != 0) {
            // Minting takes every share down by (index - cut) / index.
            _restate(s, index - cut, index, supply + minted, supply);
            index -= cut;
            supply += minted;
            s.accrualMark = uint128(index);
            uint256 escrow = s.feeEscrow + minted;
            s.feeEscrow = escrow;
            s.shares.mint(address(this), minted);
            emit FeeAccrued(id, minted, 0, escrow);
        } else if (burned != 0) {
            // Burning lifts every share by supply / (supply - burned). The locked shares
            // are never escrow, so some supply always remains.
            uint256 remaining = supply - burned;
            _restate(s, supply, remaining, remaining, supply);
            index = _min(FullMath.mulDiv(index, supply, remaining), INDEX_CEILING);
            supply = remaining;
            // What is left in escrow is for the gain that still stands, up to here.
            s.accrualMark = uint128(_max(index, s.highWaterMark));
            uint256 escrow = s.feeEscrow - burned;
            s.feeEscrow = escrow;
            s.shares.burn(address(this), burned);
            emit FeeAccrued(id, 0, burned, escrow);
        } else if (m.measured) {
            uint256 level = s.accrualMark;
            if (index > level) {
                // No fee, or a gain too small to mint one share for: nothing is set aside.
                s.accrualMark = uint128(index);
            } else if (index < level && s.feeEscrow == 0) {
                // With nothing in escrow, a fee is due again on any gain above the
                // high-water mark.
                s.accrualMark = uint128(_max(index, s.highWaterMark));
            }
        }
    }

    /// @dev Restate the record after the supply changed and the holdings did not: every
    ///      stored index is multiplied by `numerator / denominator`, and the epoch's starting
    ///      supply by `supplyAfter / supplyBefore`, so that the epoch's result against holding
    ///      reads as it did. The index and the closes round down, the high-water mark and the
    ///      peak up: each against the curator. The caller sets the accrual mark.
    function _restate(
        Strategy storage s,
        uint256 numerator,
        uint256 denominator,
        uint256 supplyAfter,
        uint256 supplyBefore
    ) private {
        s.excessIndex = _scaled(s.excessIndex, numerator, denominator, false);
        s.highWaterMark = _scaled(s.highWaterMark, numerator, denominator, true);
        s.peakIndex = _scaled(s.peakIndex, numerator, denominator, true);
        for (uint256 i; i < FEE_WAIT_CAPACITY; ++i) {
            uint128 close = s.recentCloses[i];
            if (close != 0) s.recentCloses[i] = _scaled(close, numerator, denominator, false);
        }
        // Never 0: the mark divides by it.
        s.startSupply = _max(FullMath.mulDiv(s.startSupply, supplyAfter, supplyBefore), 1);
    }

    function _scaled(uint256 value, uint256 numerator, uint256 denominator, bool roundUp)
        private
        pure
        returns (uint128)
    {
        uint256 scaled = roundUp
            ? FullMath.mulDivRoundingUp(value, numerator, denominator)
            : FullMath.mulDiv(value, numerator, denominator);
        return uint128(_min(scaled, INDEX_CEILING));
    }

    /// @dev The part of `escrow` that belongs to the gain between `highWaterMark` and `level`,
    ///      when the whole of it belongs to the gain up to `top`. The fee on a gain up to an
    ///      index x is x - highWaterMark times the fee rate, and takes fee / (x - fee) of the
    ///      supply; the part is the ratio of that at `level` to that at `top`. Rounds down.
    ///      Needs highWaterMark < level <= top.
    function _partOf(uint256 escrow, uint256 highWaterMark, uint256 level, uint256 top, uint256 feeBps)
        private
        pure
        returns (uint256)
    {
        uint256 part = FullMath.mulDiv(escrow, level - highWaterMark, top - highWaterMark);
        return FullMath.mulDiv(
            part, BPS * top - feeBps * (top - highWaterMark), BPS * level - feeBps * (level - highWaterMark)
        );
    }

    /// @dev Close the epoch: pay the performance fee that is due out of the escrow, move the
    ///      tier, write the record and start the next epoch from what the strategy holds now.
    ///
    ///      The fee is paid on a gain that has lasted: the lowest of this close and the closes
    ///      inside the pool's fee wait, above the high-water mark. The escrow for the gain up
    ///      to that level goes to the curator and the protocol, and the rest stays in escrow
    ///      until its gain has lasted too, or is burned by a later mark if it is given back.
    ///      A close not yet made reads as 0, so nothing is paid before the wait has run once.
    ///      Without a wait the lowest close is this one, and the whole escrow is paid.
    /// @param index The index after this mark's accrual
    /// @param supply The share supply after it
    function _close(
        Strategy storage s,
        uint256 feeBps,
        PoolConfig memory cfg,
        uint160 sqrtPriceX96,
        Mark memory m,
        uint256 index,
        uint256 supply,
        IProtocolFee protocolFee,
        uint256 id
    ) private {
        uint256 wait = cfg.feeWaitEpochs;
        uint256 lasting = index;
        for (uint256 i; i < wait; ++i) {
            lasting = _min(lasting, s.recentCloses[i]);
        }

        uint256 paid;
        uint256 highWaterMark = s.highWaterMark;
        if (lasting > highWaterMark) {
            uint256 escrow = s.feeEscrow;
            uint256 level = s.accrualMark;
            if (escrow != 0) {
                // A level within rounding of the one the escrow was set aside at has all of it.
                paid = _isBelow(lasting, level) ? _partOf(escrow, highWaterMark, lasting, level, feeBps) : escrow;
                if (paid != 0) {
                    s.feeEscrow = escrow - paid;
                    _pay(s, paid, protocolFee);
                }
            }
            s.highWaterMark = uint128(lasting);
            if (lasting > level) s.accrualMark = uint128(lasting);
        }
        // This close takes the place of the oldest one kept.
        if (wait != 0) s.recentCloses[s.epoch % wait] = uint128(index);
        if (index > s.peakIndex) s.peakIndex = uint128(index);
        s.excessIndex = uint128(index);

        uint8 tier = _nextTier(s.tier, cfg.maxTier, m.excess);
        s.tier = tier;

        // The record gives one share and the inventory behind it as they stood before this
        // mark set any fee aside, so that their ratio is the epoch's result.
        uint32 epoch = s.epoch + 1;
        emit EpochClosed(
            id,
            epoch,
            m.excess,
            Record({
                closedAt: uint64(block.timestamp),
                refSqrtPriceX96: sqrtPriceX96,
                navPerShare: _perShare(m.nav, m.supply, cfg.quoteDecimals),
                hodlPerShare: _perShare(m.hodl, m.startSupply, cfg.quoteDecimals),
                excessIndex: uint128(index),
                feeShares: uint128(_min(paid, INDEX_CEILING)),
                rebalances: s.rebalancesThisEpoch,
                tier: tier
            })
        );

        s.epoch = epoch;
        s.epochStart = uint64(block.timestamp);
        s.rebalancesThisEpoch = 0;
        s.start0 = m.amount0;
        s.start1 = m.amount1;
        s.startSupply = supply;
    }

    /// @dev Pay fee shares out of the escrow the vault holds. The protocol takes its cut and
    ///      the curator the rest. The cut is held to the maximum here as well, so the limit
    ///      does not rest on the fee contract. The share token reverts on a failed transfer.
    function _pay(Strategy storage s, uint256 feeShares, IProtocolFee protocolFee) private {
        uint256 toTreasury;
        if (address(protocolFee) != address(0)) {
            (address treasury, uint16 cutBps) = protocolFee.protocolCut();
            if (treasury != address(0)) {
                toTreasury = feeShares * _min(cutBps, MAX_PROTOCOL_CUT_BPS) / BPS;
                if (toTreasury != 0) s.shares.transfer(treasury, toTreasury);
            }
        }
        if (feeShares != toTreasury) s.shares.transfer(s.curator, feeShares - toTreasury);
    }

    /// @dev One tier up after an epoch that beat holding by the band or more, one down after an
    ///      epoch that trailed it by as much, between 0 and the pool's highest tier.
    function _nextTier(uint8 tier, uint8 maxTier, uint256 excess) private pure returns (uint8) {
        if (excess >= ONE + TIER_BAND) return tier < maxTier ? tier + 1 : tier;
        if (excess + TIER_BAND <= ONE) return tier > 0 ? tier - 1 : tier;
        return tier;
    }

    /// @dev What one share is worth in whole quote tokens, 1e18-scaled, when `supply` shares
    ///      are worth `value` of the quote token's smallest units.
    function _perShare(uint256 value, uint256 supply, uint8 quoteDecimals) private pure returns (uint128) {
        return uint128(_min(FullMath.mulDiv(value, 10 ** (36 - quoteDecimals), supply), INDEX_CEILING));
    }

    /// @dev Whether `index` is below `level` by more than rounding leaves.
    function _isBelow(uint256 index, uint256 level) private pure returns (bool) {
        return index < level && (level - index) * ACCRUAL_SLACK > level;
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function _max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }
}
