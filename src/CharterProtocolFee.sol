// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IProtocolFee} from "./interfaces/IProtocolFee.sol";

/// @title CharterProtocolFee
/// @notice The protocol's cut of the performance fees Charter curators earn, and the one
///         account that may set it.
/// @dev Kept outside the vault so that the owner role costs the vault no code. The owner can
///      change the cut and where it goes, and nothing else: this contract holds no funds and
///      the vault reads it only when a checkpoint mints fee shares. The cut comes out of the
///      curator's fee, never out of depositors. The vault applies the same maximum itself, so
///      the limit does not rest on this contract.
contract CharterProtocolFee is IProtocolFee {
    /// @notice Largest part of a performance fee the protocol may take, in basis points.
    uint16 public constant MAX_CUT_BPS = 2000;

    /// @notice May set the cut and hand this role on.
    address public owner;
    /// @notice Receives the cut.
    address public treasury;
    /// @notice The protocol's part of the fee shares a checkpoint mints, in basis points.
    uint16 public cutBps;

    /// @notice The owner role passed to another address, or to none.
    /// @param owner The new owner
    event OwnerSet(address indexed owner);
    /// @notice The cut was set.
    /// @param treasury Who receives it
    /// @param cutBps Its size, in basis points of the fee shares
    event CutSet(address indexed treasury, uint16 cutBps);

    /// @notice The caller is not the owner.
    error OnlyOwner();
    /// @notice The cut is above the maximum, or it has no treasury to go to.
    error InvalidCut();

    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    /// @param owner_ The first owner. The cut starts at zero.
    constructor(address owner_) {
        owner = owner_;
        emit OwnerSet(owner_);
    }

    /// @notice Hand the owner role to another address. The zero address gives it up for good,
    ///         which freezes the cut where it stands.
    /// @param newOwner The new owner
    function setOwner(address newOwner) external onlyOwner {
        owner = newOwner;
        emit OwnerSet(newOwner);
    }

    /// @notice Set the cut and who receives it.
    /// @dev It applies from the next checkpoint of every strategy, with no notice.
    /// @param treasury_ Who receives the cut
    /// @param cutBps_ Its size, in basis points of the fee shares
    function setCut(address treasury_, uint16 cutBps_) external onlyOwner {
        if (cutBps_ > MAX_CUT_BPS || (cutBps_ != 0 && treasury_ == address(0))) revert InvalidCut();
        treasury = treasury_;
        cutBps = cutBps_;
        emit CutSet(treasury_, cutBps_);
    }

    /// @inheritdoc IProtocolFee
    function protocolCut() external view returns (address, uint16) {
        return (treasury, cutBps);
    }
}
