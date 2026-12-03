// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Where the vault learns the protocol's cut of a performance fee.
interface IProtocolFee {
    /// @return treasury Who receives the cut
    /// @return cutBps Its size, in basis points of the fee shares a checkpoint mints
    function protocolCut() external view returns (address treasury, uint16 cutBps);
}
