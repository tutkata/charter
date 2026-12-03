// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TransientLock
/// @notice Reentrancy guard on transient storage.
/// @dev The assembly is marked memory-safe so the compiler can still move stack variables
///      to memory in contracts that inherit this.
abstract contract TransientLock {
    // bytes32(uint256(keccak256("charter.lock")) - 1)
    bytes32 private constant LOCK_SLOT = 0x864966e2ce708ecc4aa31bb5f90e727edfec2bec595b0a4b1437d6ba33a0a770;

    error Reentrancy();

    modifier nonReentrant() {
        bool locked;
        assembly ("memory-safe") {
            locked := tload(LOCK_SLOT)
        }
        if (locked) revert Reentrancy();
        assembly ("memory-safe") {
            tstore(LOCK_SLOT, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(LOCK_SLOT, 0)
        }
    }
}
