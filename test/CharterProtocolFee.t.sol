// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {CharterProtocolFee} from "../src/CharterProtocolFee.sol";

/// @notice The protocol's cut of performance fees: who may set it and how large it may be.
contract CharterProtocolFeeTest is Test {
    CharterProtocolFee internal fee;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        fee = new CharterProtocolFee(owner);
    }

    function test_constructor_startsWithAnOwnerAndNoCut() public {
        vm.expectEmit();
        emit CharterProtocolFee.OwnerSet(owner);
        CharterProtocolFee fresh = new CharterProtocolFee(owner);

        assertEq(fresh.owner(), owner);
        (address to, uint16 cutBps) = fresh.protocolCut();
        assertEq(to, address(0));
        assertEq(cutBps, 0);
    }

    function test_setCut_setsTheCutAndWhoReceivesIt() public {
        vm.expectEmit(address(fee));
        emit CharterProtocolFee.CutSet(treasury, 1_000);
        vm.prank(owner);
        fee.setCut(treasury, 1_000);

        (address to, uint16 cutBps) = fee.protocolCut();
        assertEq(to, treasury);
        assertEq(cutBps, 1_000);
        assertEq(fee.treasury(), treasury);
        assertEq(fee.cutBps(), 1_000);
    }

    function test_setCut_byAnyoneElse_reverts() public {
        vm.expectRevert(CharterProtocolFee.OnlyOwner.selector);
        vm.prank(stranger);
        fee.setCut(stranger, 1_000);
    }

    function test_setCut_atTheMaximum_isAccepted() public {
        vm.prank(owner);
        fee.setCut(treasury, 2_000);
        assertEq(fee.cutBps(), fee.MAX_CUT_BPS());
    }

    function test_setCut_aboveTheMaximum_reverts() public {
        vm.expectRevert(CharterProtocolFee.InvalidCut.selector);
        vm.prank(owner);
        fee.setCut(treasury, 2_001);
    }

    function test_setCut_withNobodyToReceiveIt_reverts() public {
        vm.expectRevert(CharterProtocolFee.InvalidCut.selector);
        vm.prank(owner);
        fee.setCut(address(0), 1);
    }

    function test_setCut_backToNothing_needsNoTreasury() public {
        vm.startPrank(owner);
        fee.setCut(treasury, 1_000);
        fee.setCut(address(0), 0);
        vm.stopPrank();

        (address to, uint16 cutBps) = fee.protocolCut();
        assertEq(to, address(0));
        assertEq(cutBps, 0);
    }

    function test_setOwner_handsTheRoleOn() public {
        vm.expectEmit(address(fee));
        emit CharterProtocolFee.OwnerSet(stranger);
        vm.prank(owner);
        fee.setOwner(stranger);
        assertEq(fee.owner(), stranger);

        // The old owner has no say any more, and the new one has.
        vm.expectRevert(CharterProtocolFee.OnlyOwner.selector);
        vm.prank(owner);
        fee.setCut(treasury, 1_000);
        vm.prank(stranger);
        fee.setCut(treasury, 1_000);
        assertEq(fee.cutBps(), 1_000);
    }

    function test_setOwner_byAnyoneElse_reverts() public {
        vm.expectRevert(CharterProtocolFee.OnlyOwner.selector);
        vm.prank(stranger);
        fee.setOwner(stranger);
    }

    function test_setOwner_toNobody_freezesTheCut() public {
        vm.startPrank(owner);
        fee.setCut(treasury, 1_000);
        fee.setOwner(address(0));
        vm.expectRevert(CharterProtocolFee.OnlyOwner.selector);
        fee.setCut(treasury, 0);
        vm.stopPrank();

        assertEq(fee.cutBps(), 1_000);
    }

    function testFuzz_setCut_neverExceedsTheMaximum(address to, uint16 cutBps) public {
        vm.prank(owner);
        try fee.setCut(to, cutBps) {
            assertLe(cutBps, 2_000);
            assertTrue(cutBps == 0 || to != address(0));
        } catch {
            assertTrue(cutBps > 2_000 || to == address(0));
        }
        assertLe(fee.cutBps(), 2_000);
    }
}
