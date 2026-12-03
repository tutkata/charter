// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";

/// @title DemoTrader
/// @notice The market of the demo scenario: it trades the demo pool with its own tokens, for
///         the account that plays the scenario and for nobody else.
/// @dev It exists so that a whole run of trades is one transaction and not forty.
contract DemoTrader {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager public immutable manager;
    PoolSwapTest public immutable router;
    address public immutable owner;

    /// @notice The caller is not the account that plays the scenario.
    error OnlyOwner();

    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    constructor(IPoolManager manager_, PoolSwapTest router_, address owner_, address token0, address token1) {
        manager = manager_;
        router = router_;
        owner = owner_;
        MockERC20(token0).approve(address(router_), type(uint256).max);
        MockERC20(token1).approve(address(router_), type(uint256).max);
    }

    /// @notice Trade the pool to `target`, as an arbitrageur does when the market has moved.
    /// @param key The pool
    /// @param target The price to trade it to
    function tradeTo(PoolKey calldata key, uint160 target) public onlyOwner {
        (uint160 current,,,) = manager.getSlot0(key.toId());
        if (current == target) return;
        _swap(key, target < current, -1e30, target);
    }

    /// @notice Sell `size` of one token and then trade the price back to where it was, `rounds`
    ///         times. Every leg pays the pool's swap fee.
    /// @param key The pool
    /// @param sellToken0 Whether the token sold on the way out is token0
    /// @param size How much of it to sell each time
    /// @param rounds How many round trips to make
    function roundTrips(PoolKey calldata key, bool sellToken0, uint256 size, uint256 rounds) external onlyOwner {
        (uint160 home,,,) = manager.getSlot0(key.toId());
        uint160 limit = sellToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        for (uint256 i; i < rounds; ++i) {
            _swap(key, sellToken0, -int256(size), limit);
            tradeTo(key, home);
        }
    }

    function _swap(PoolKey calldata key, bool zeroForOne, int256 amountSpecified, uint160 limit) internal {
        router.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
