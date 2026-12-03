// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CharterShares} from "./CharterShares.sol";

/// @title CharterSharesFactory
/// @notice Deploys a strategy's share token on the vault's behalf.
/// @dev Kept outside the vault so the token's creation code does not count against the
///      vault's size. Anyone may call it; a token is only meaningful if the vault it names
///      records it for a strategy.
contract CharterSharesFactory {
    function deploy(string calldata name, string calldata symbol, uint256 strategyId)
        external
        returns (CharterShares)
    {
        return new CharterShares(name, symbol, strategyId, msg.sender);
    }
}
