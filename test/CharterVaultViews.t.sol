// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CharterVault} from "../src/CharterVault.sol";
import {CharterVaultViews} from "../src/CharterVaultViews.sol";
import {CharterVaultBase} from "../src/base/CharterVaultBase.sol";
import {ICharterHook} from "../src/interfaces/ICharterHook.sol";
import {Charter} from "../src/libraries/CharterTypes.sol";
import {CharterFixture, CharterVaultHarness} from "./utils/CharterFixture.sol";

/// @notice The vault serves its views and getters from a second contract, through its
///         fallback. These tests cover that arrangement. What each view returns is tested
///         where the view is used, and every such test reads through the same fallback.
contract CharterVaultViewsTest is CharterFixture {
    string internal constant VIEWS_ARTIFACT = "out/CharterVaultViews.sol/CharterVaultViews.json";
    string internal constant VAULT_ARTIFACT = "out/CharterVault.sol/CharterVault.json";
    /// @dev Ten views and nine getters.
    uint256 internal constant VIEW_COUNT = 20;

    uint256 internal id;
    /// @dev The views contract at its own address, as opposed to `views`, which is the vault's.
    CharterVaultViews internal companion;

    function setUp() public override {
        super.setUp();
        id = _createStrategy();
        // The views contract is the only contract the vault itself creates, and a contract's
        // nonce starts at 1.
        companion = CharterVaultViews(vm.computeCreateAddress(address(vault), 1));
        assertGt(address(companion).code.length, 0, "the vault's first creation is its views");
    }

    // ---------------------------------------------------------------------
    // What the views contract may contain
    // ---------------------------------------------------------------------

    /// @dev The claim that nothing reached through the fallback can change the vault rests on
    ///      this: the compiler refuses a state change in a `view` or `pure` function, so a
    ///      contract made only of them cannot write.
    function test_views_everyFunctionOnlyReads() public view {
        string memory json = vm.readFile(VIEWS_ARTIFACT);
        uint256 functions;
        for (uint256 i; vm.keyExistsJson(json, _abiItem(i, "type")); ++i) {
            string memory kind = vm.parseJsonString(json, _abiItem(i, "type"));
            if (_same(kind, "error") || _same(kind, "constructor")) continue;
            // Anything else that is not a function would be a fallback, a receive or an event.
            assertTrue(_same(kind, "function"), string.concat("the views contract has a ", kind));
            string memory name = vm.parseJsonString(json, _abiItem(i, "name"));
            string memory mutability = vm.parseJsonString(json, _abiItem(i, "stateMutability"));
            assertTrue(_same(mutability, "view") || _same(mutability, "pure"), string.concat(name, " may change state"));
            ++functions;
        }
        assertEq(functions, VIEW_COUNT, "functions in the views contract");
    }

    /// @dev The vault answers a selector it has itself, so a function of the same selector in
    ///      the views contract would never be reached.
    function test_views_noFunctionIsHiddenByOneOfTheVaults() public view {
        string[] memory served = vm.parseJsonKeys(vm.readFile(VIEWS_ARTIFACT), ".methodIdentifiers");
        string[] memory own = vm.parseJsonKeys(vm.readFile(VAULT_ARTIFACT), ".methodIdentifiers");
        assertEq(served.length, VIEW_COUNT, "functions in the views contract");
        assertGt(own.length, 0, "functions in the vault");
        for (uint256 i; i < served.length; ++i) {
            for (uint256 j; j < own.length; ++j) {
                assertTrue(bytes4(keccak256(bytes(served[i]))) != bytes4(keccak256(bytes(own[j]))), served[i]);
            }
        }
    }

    // ---------------------------------------------------------------------
    // The fallback
    // ---------------------------------------------------------------------

    function test_fallback_unknownSelector_revertsWithNoData() public {
        (bool ok, bytes memory data) = address(vault).call(abi.encodeWithSignature("noSuchFunction()"));
        assertFalse(ok, "unknown selector");
        assertEq(data.length, 0, "unknown selector: revert data");

        (ok, data) = address(vault).call("");
        assertFalse(ok, "no calldata");
        assertEq(data.length, 0, "no calldata: revert data");
    }

    function test_fallback_takesNoEther() public {
        vm.deal(address(this), 2);
        (bool ok,) = address(vault).call{value: 1}("");
        assertFalse(ok, "ether alone");
        (ok,) = address(vault).call{value: 1}(abi.encodeCall(CharterVaultViews.strategyCount, ()));
        assertFalse(ok, "ether with a view");
        assertEq(address(vault).balance, 0);
    }

    function test_fallback_passesAViewsRevertThrough() public {
        vm.expectRevert(CharterVaultBase.UnknownStrategy.selector);
        views.strategy(id + 1);

        (bool ok, bytes memory data) = address(vault).call(abi.encodeCall(CharterVaultViews.strategy, (id + 1)));
        assertFalse(ok);
        assertEq(data, abi.encodeWithSelector(CharterVaultBase.UnknownStrategy.selector));
    }

    // ---------------------------------------------------------------------
    // Whose state the views read
    // ---------------------------------------------------------------------

    function test_views_readTheVaultsStorage_andCalledDirectlyReadNone() public {
        assertEq(views.strategyCount(), 1, "through the vault");
        assertEq(views.strategy(id).curator, curator, "through the vault");

        assertEq(companion.strategyCount(), 0, "called directly");
        vm.expectRevert(CharterVaultBase.UnknownStrategy.selector);
        companion.strategy(id);
        // Directives are signed under the vault's domain. The views contract's own names
        // another address, so nothing signed under it is valid at the vault.
        assertTrue(views.domainSeparator() != companion.domainSeparator(), "domain separator");
    }

    function test_views_gettersReportTheVaultsOwnSettings() public {
        assertEq(address(views.hook()), address(hook), "hook");
        assertEq(address(views.sharesFactory()), address(factory), "shares factory");
        assertEq(address(views.protocolFee()), address(protocolFee), "protocol fee");
        assertEq(views.minTimelock(), MIN_TIMELOCK, "shortest timelock");
        assertEq(views.minEpochLength(), MIN_EPOCH, "shortest epoch");
        assertEq(address(vault.poolManager()), address(manager), "pool manager, which the vault serves itself");

        // A second vault's views report that vault's settings, not the first one's.
        CharterVaultHarness other = new CharterVaultHarness(
            manager, ICharterHook(address(hook)), factory, MIN_TIMELOCK + 1, MIN_EPOCH + 2, protocolFee
        );
        assertEq(CharterVaultViews(address(other)).minTimelock(), MIN_TIMELOCK + 1, "second vault: timelock");
        assertEq(CharterVaultViews(address(other)).minEpochLength(), MIN_EPOCH + 2, "second vault: epoch");
        assertEq(CharterVaultViews(address(other)).strategyCount(), 0, "second vault: strategies");
    }

    /// @dev The vault enforces its limits and the views contract reports them. A charter at
    ///      every reported limit is accepted, and one step past any of them is refused.
    function test_views_reportedLimitsAreTheOnesTheVaultEnforces() public {
        assertEq(views.MAX_RANGES(), 4);
        assertEq(views.MAX_PERFORMANCE_FEE_BPS(), 3000);
        assertEq(views.MINIMUM_SHARES(), 1000);

        Charter memory atLimits = _charter();
        atLimits.maxRanges = views.MAX_RANGES();
        atLimits.performanceFeeBps = views.MAX_PERFORMANCE_FEE_BPS();
        atLimits.timelock = views.minTimelock();
        atLimits.epochLength = views.minEpochLength();
        assertEq(vault.createStrategy(key, atLimits, curator, "x", "x"), id + 1, "a charter at every limit");

        Charter memory c = _charterAtLimits(atLimits);
        c.maxRanges += 1;
        _expectInvalid(c);

        c = _charterAtLimits(atLimits);
        c.performanceFeeBps += 1;
        _expectInvalid(c);

        c = _charterAtLimits(atLimits);
        c.timelock -= 1;
        _expectInvalid(c);

        c = _charterAtLimits(atLimits);
        c.epochLength -= 1;
        _expectInvalid(c);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _expectInvalid(Charter memory c) internal {
        vm.expectRevert(CharterVault.InvalidCharter.selector);
        vault.createStrategy(key, c, curator, "x", "x");
    }

    /// @dev A fresh copy, so that one changed field does not carry into the next case.
    function _charterAtLimits(Charter memory atLimits) internal pure returns (Charter memory) {
        return abi.decode(abi.encode(atLimits), (Charter));
    }

    function _abiItem(uint256 index, string memory field) internal pure returns (string memory) {
        return string.concat(".abi[", vm.toString(index), "].", field);
    }

    function _same(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
