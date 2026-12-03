// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title CharterShares
/// @notice ERC-20 share token for one Charter strategy. Only the vault mints and burns.
contract CharterShares is ERC20 {
    address public immutable vault;
    uint256 public immutable strategyId;

    error OnlyVault();

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    constructor(string memory name_, string memory symbol_, uint256 strategyId_, address vault_)
        ERC20(name_, symbol_)
    {
        vault = vault_;
        strategyId = strategyId_;
    }

    function mint(address to, uint256 amount) external onlyVault {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyVault {
        _burn(from, amount);
    }
}
