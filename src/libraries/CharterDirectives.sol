// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import {IPoolPolicy} from "../interfaces/IPoolPolicy.sol";
import {Charter, Directive, Range, Reference} from "./CharterTypes.sol";

/// @title CharterDirectives
/// @notice Checks a curator's signed directive against a strategy's state and its charter.
/// @dev Deployed as a linked library, like CharterMath, so this code does not count against
///      the vault's size. It runs by delegatecall: `address(this)` is the vault, which is what
///      binds a signature to one vault on one chain (EIP-712).
library CharterDirectives {
    /// @notice The strategy state that decides whether a directive may run at all.
    struct Authority {
        address curator;
        bytes32 charterHash;
        uint64 nonce;
        uint64 lastRebalanceAt; // 0 if no directive has run yet
        uint16 rebalancesThisEpoch;
    }

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant RANGE_TYPEHASH =
        keccak256("Range(int24 tickLower,int24 tickUpper,uint16 share0Bps,uint16 share1Bps)");
    // EIP-712: the primary type, then the types it refers to in alphabetical order.
    bytes32 internal constant DIRECTIVE_TYPEHASH = keccak256(
        "Directive(uint256 strategyId,bytes32 charterHash,uint64 nonce,uint64 validAfter,uint64 deadline,int24 triggerTickLower,int24 triggerTickUpper,Range[] ranges)Range(int24 tickLower,int24 tickUpper,uint16 share0Bps,uint16 share1Bps)"
    );
    bytes32 internal constant NAME_HASH = keccak256("Charter");
    bytes32 internal constant VERSION_HASH = keccak256("1");

    uint256 internal constant BPS = 10_000;

    /// @notice The directive was signed under a charter the strategy no longer has.
    error CharterMismatch();
    /// @notice The signature is not the curator's for this directive, vault and chain.
    error InvalidSignature();
    /// @notice The directive's nonce is not the strategy's current one: it was used, voided or is early.
    error NonceMismatch();
    /// @notice The directive's `validAfter` time has not come.
    error NotYetValid();
    /// @notice The directive's deadline has passed.
    error DirectiveExpired();
    /// @notice The charter's rebalances for this epoch are used up.
    error RebalanceLimitReached();
    /// @notice The charter's minimum gap since the last rebalance has not passed.
    error RebalanceTooSoon();
    /// @notice The pool price is further from the reference than the charter tolerates.
    error SpotDeviationExceeded();
    /// @notice The reference tick is outside the directive's trigger band.
    error TriggerNotMet();
    /// @notice The directive names more ranges than the charter allows.
    error TooManyRanges();
    /// @notice A range edge is not a multiple of the pool's tick spacing.
    error RangeMisaligned();
    /// @notice A range is narrower or wider than the charter allows, or its edges are out of order.
    error RangeWidthOutOfBounds();
    /// @notice A range lies further from the reference tick than the charter allows.
    error RangeTooFar();
    /// @notice The ranges budget more than all of one token.
    error BudgetExceeded();
    /// @notice The pool's policy does not accept these ranges in the current regime.
    error PolicyRejected();

    /// @notice The EIP-712 domain separator for the calling vault on the current chain.
    /// @return The domain separator
    function domainSeparator() external view returns (bytes32) {
        return _domainSeparator();
    }

    /// @notice The EIP-712 digest a curator signs to authorise `d`.
    /// @param d The directive
    /// @return The digest, bound to the calling vault and the current chain
    function digest(Directive calldata d) external view returns (bytes32) {
        return _digest(d);
    }

    /// @notice Reverts unless the curator authorised `d` and the strategy may rebalance now.
    /// @dev Checks, in order: the charter the directive was signed under, the signature
    ///      (ECDSA, or ERC-1271 for a contract curator), the nonce, the time window and the
    ///      charter's rate limits.
    /// @param d The directive
    /// @param signature The curator's signature over the directive's digest
    /// @param a The strategy state to check against
    /// @param c The strategy's charter
    function checkAuthority(Directive calldata d, bytes calldata signature, Authority memory a, Charter storage c)
        external
        view
    {
        if (d.charterHash != a.charterHash) revert CharterMismatch();
        if (!SignatureChecker.isValidSignatureNow(a.curator, _digest(d), signature)) revert InvalidSignature();
        if (d.nonce != a.nonce) revert NonceMismatch();
        if (block.timestamp < d.validAfter) revert NotYetValid();
        if (block.timestamp > d.deadline) revert DirectiveExpired();
        if (a.rebalancesThisEpoch >= c.maxRebalancesPerEpoch) revert RebalanceLimitReached();
        if (a.lastRebalanceAt != 0 && block.timestamp < uint256(a.lastRebalanceAt) + c.minRebalanceInterval) {
            revert RebalanceTooSoon();
        }
    }

    /// @notice Reverts unless the directive's ranges may be placed now.
    /// @dev Checks, in order: the pool price against the reference, the trigger band, the
    ///      charter's range bounds and the pool policy. The trigger reads the reference tick,
    ///      not the pool tick, which a trader can nudge.
    /// @param d The directive
    /// @param c The strategy's charter
    /// @param key The strategy's pool
    /// @param poolTick The pool's current tick
    /// @param ref A reference the vault has already found usable
    /// @param policy The pool's policy
    function checkPlacement(
        Directive calldata d,
        Charter storage c,
        PoolKey memory key,
        int24 poolTick,
        Reference memory ref,
        IPoolPolicy policy
    ) external view {
        if (_gap(poolTick, ref.tick) > c.maxSpotDeviation) revert SpotDeviationExceeded();
        if (ref.tick < d.triggerTickLower || ref.tick > d.triggerTickUpper) revert TriggerNotMet();
        _checkRanges(d.ranges, c, key.tickSpacing, ref.tick);
        if (!policy.checkDirective(key, d.ranges, ref)) revert PolicyRejected();
    }

    function _checkRanges(Range[] calldata ranges, Charter storage c, int24 tickSpacing, int24 refTick) private view {
        uint256 count = ranges.length;
        if (count > c.maxRanges) revert TooManyRanges();
        uint256 minWidth = c.minWidth;
        uint256 maxWidth = c.maxWidth;
        uint256 maxDistance = c.maxDistance;

        uint256 budget0;
        uint256 budget1;
        for (uint256 i; i < count; ++i) {
            Range calldata r = ranges[i];
            if (r.tickLower % tickSpacing != 0 || r.tickUpper % tickSpacing != 0) revert RangeMisaligned();
            // Edges in the wrong order give a width below any allowed minimum.
            int256 width = int256(r.tickUpper) - int256(r.tickLower);
            if (width < int256(minWidth) || width > int256(maxWidth)) revert RangeWidthOutOfBounds();
            if (_distance(r, refTick) > maxDistance) revert RangeTooFar();
            budget0 += r.share0Bps;
            budget1 += r.share1Bps;
        }
        if (budget0 > BPS || budget1 > BPS) revert BudgetExceeded();
    }

    /// @dev How far a range lies from the reference tick: nothing if it holds the reference,
    ///      otherwise the gap to its nearer edge.
    function _distance(Range calldata r, int24 refTick) private pure returns (uint256) {
        if (refTick < r.tickLower) return _gap(r.tickLower, refTick);
        if (refTick > r.tickUpper) return _gap(refTick, r.tickUpper);
        return 0;
    }

    function _gap(int24 a, int24 b) private pure returns (uint256) {
        int256 difference = int256(a) - int256(b);
        return uint256(difference < 0 ? -difference : difference);
    }

    function _domainSeparator() private view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function _digest(Directive calldata d) private view returns (bytes32) {
        uint256 count = d.ranges.length;
        bytes32[] memory rangeHashes = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            Range calldata r = d.ranges[i];
            rangeHashes[i] = keccak256(abi.encode(RANGE_TYPEHASH, r.tickLower, r.tickUpper, r.share0Bps, r.share1Bps));
        }
        bytes32 structHash = keccak256(
            abi.encode(
                DIRECTIVE_TYPEHASH,
                d.strategyId,
                d.charterHash,
                d.nonce,
                d.validAfter,
                d.deadline,
                d.triggerTickLower,
                d.triggerTickUpper,
                // EIP-712 hashes an array as the hash of its members' hashes, concatenated.
                keccak256(abi.encodePacked(rangeHashes))
            )
        );
        return MessageHashUtils.toTypedDataHash(_domainSeparator(), structHash);
    }
}
