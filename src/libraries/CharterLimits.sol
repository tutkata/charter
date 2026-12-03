// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @title CharterLimits
/// @notice Limits every strategy is held to, whatever its charter says.
/// @dev The vault enforces them and CharterVaultViews reports them, both from this one place.
library CharterLimits {
    /// @dev Most ranges a strategy may hold at once.
    uint8 internal constant MAX_RANGES = 4;
    /// @dev Highest performance fee a charter may set.
    uint16 internal constant MAX_PERFORMANCE_FEE_BPS = 3000;
    /// @dev Smallest units of the quote token whose worth of shares is locked forever at the
    ///      first deposit: against share-inflation attacks, and so that a strategy every holder
    ///      has left still holds something for the next deposit to match.
    uint256 internal constant MINIMUM_SHARES = 1000;
    /// @dev Fewest shares a first deposit may mint: one whole quote token's worth.
    uint256 internal constant MINIMUM_FIRST_DEPOSIT = 1e18;

    /// @dev Shares locked at the first deposit on a pool whose quote token has `quoteDecimals`
    ///      decimals. A first deposit mints 1e18 shares for each whole quote token, so on an
    ///      18-decimal quote token this is MINIMUM_SHARES itself and on a 6-decimal one it is
    ///      1e15: in both, the worth of 1,000 of the token's smallest units.
    function lockedShares(uint8 quoteDecimals) internal pure returns (uint256) {
        return quoteDecimals < 18 ? MINIMUM_SHARES * 10 ** (18 - quoteDecimals) : MINIMUM_SHARES;
    }

    /// @dev Whether a strategy can be measured against holding. It is measured per share, so
    ///      what counts is the inventory the epoch began with, scaled to the shares now at
    ///      issue. Once every holder has left, that is the locked shares' few units, and a ratio
    ///      of a few units is rounding, not performance. It must be worth at least one whole
    ///      quote token.
    ///
    ///      A real loss does not hide here: it leaves the shares at issue, so the inventory
    ///      behind them is as large as before and the loss is measured.
    /// @param hodl The epoch's starting inventory at the reference price, in the quote token
    /// @param supply Shares at issue now
    /// @param startSupply Shares at issue when the epoch began
    /// @param quoteDecimals The quote token's decimals
    function isMeasured(uint256 hodl, uint256 supply, uint256 startSupply, uint8 quoteDecimals)
        internal
        pure
        returns (bool)
    {
        return FullMath.mulDiv(hodl, supply, startSupply) >= 10 ** quoteDecimals;
    }
}
