// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC721Errors} from "openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol";
import {BookingRegistry} from "../src/BookingRegistry.sol";
import {TestToken} from "../src/TestToken.sol";

contract BookingRegistryTest is Test {
    TestToken token;
    BookingRegistry registry;

    address provider = makeAddr("provider");
    address guest = makeAddr("guest");
    address other = makeAddr("other");

    uint256 constant PRICE = 100e18;
    uint256 roomId;
    uint64 checkIn;
    uint64 checkOut;

    function setUp() public {
        vm.warp(1_750_000_000);
        checkIn = uint64(block.timestamp + 1 days);
        checkOut = uint64(block.timestamp + 3 days);

        token = new TestToken();
        registry = new BookingRegistry(token);

        vm.prank(provider);
        roomId = registry.listRoom(PRICE);

        token.mint(guest, 1_000e18);
        vm.prank(guest);
        token.approve(address(registry), type(uint256).max);
    }

    function _book() internal returns (uint256 bookingId) {
        vm.prank(guest);
        bookingId = registry.book(roomId, checkIn, checkOut);
    }

    // ------------------------------------------------------------------ book

    function test_Book_PullsTokens_RecordsBooking_MintsPass() public {
        uint256 balBefore = token.balanceOf(guest);
        uint256 bookingId = _book();

        assertEq(token.balanceOf(guest), balBefore - PRICE, "guest paid price");
        assertEq(token.balanceOf(address(registry)), PRICE, "registry escrows price");

        (uint256 rId, uint64 cIn, uint64 cOut, uint256 amount, BookingRegistry.Status status) =
            registry.bookings(bookingId);
        assertEq(rId, roomId);
        assertEq(cIn, checkIn);
        assertEq(cOut, checkOut);
        assertEq(amount, PRICE);
        assertEq(uint8(status), uint8(BookingRegistry.Status.Active));

        assertEq(registry.ownerOf(bookingId), guest, "StayPass minted to guest");
    }

    function test_RevertWhen_UnknownRoom() public {
        vm.prank(guest);
        vm.expectRevert(BookingRegistry.UnknownRoom.selector);
        registry.book(999, checkIn, checkOut);
    }

    function test_RevertWhen_RoomInactive() public {
        vm.prank(provider);
        registry.setRoomActive(roomId, false);

        vm.prank(guest);
        vm.expectRevert(BookingRegistry.RoomInactive.selector);
        registry.book(roomId, checkIn, checkOut);
    }

    function test_RevertWhen_OverlappingBooking() public {
        _book();

        token.mint(other, PRICE);
        vm.startPrank(other);
        token.approve(address(registry), PRICE);
        // overlaps [checkIn, checkOut) from either side
        vm.expectRevert(BookingRegistry.SlotTaken.selector);
        registry.book(roomId, checkIn + 1 hours, checkOut + 1 days);
        vm.stopPrank();
    }

    function test_RevertWhen_OverlappingBooking_EndInsideAndEnclosing() public {
        _book(); // occupies [checkIn, checkOut)

        token.mint(other, 10 * PRICE);
        vm.startPrank(other);
        token.approve(address(registry), type(uint256).max);

        // new stay ends inside the existing window (starts before, ends mid-stay)
        vm.expectRevert(BookingRegistry.SlotTaken.selector);
        registry.book(roomId, checkIn - 1 days, checkIn + 1 hours);

        // new stay fully encloses the existing window
        vm.expectRevert(BookingRegistry.SlotTaken.selector);
        registry.book(roomId, checkIn - 1 days, checkOut + 1 days);
        vm.stopPrank();
    }

    function test_RevertWhen_CheckInInPast() public {
        vm.prank(guest);
        vm.expectRevert(BookingRegistry.InvalidStayWindow.selector);
        registry.book(roomId, uint64(block.timestamp - 1), checkOut);
    }

    function test_RevertWhen_InvertedOrZeroWindow() public {
        vm.startPrank(guest);
        // checkIn > checkOut
        vm.expectRevert(BookingRegistry.InvalidStayWindow.selector);
        registry.book(roomId, checkOut, checkIn);
        // checkIn == checkOut (zero-length stay)
        vm.expectRevert(BookingRegistry.InvalidStayWindow.selector);
        registry.book(roomId, checkIn, checkIn);
        vm.stopPrank();
    }

    function test_AdjacentBookingAllowed() public {
        _book();
        vm.prank(guest);
        uint256 second = registry.book(roomId, checkOut, checkOut + 2 days);
        assertEq(registry.ownerOf(second), guest, "back-to-back slot is free");
    }

    // ------------------------------------------------------------ verifyStay

    function test_VerifyStay_TrueForHolder_FalseForOthers() public {
        uint256 bookingId = _book();

        assertTrue(registry.verifyStay(bookingId, guest));
        assertFalse(registry.verifyStay(bookingId, other));
    }

    function test_VerifyStay_FollowsPassTransfer() public {
        uint256 bookingId = _book();

        vm.prank(guest);
        registry.transferFrom(guest, other, bookingId);

        assertFalse(registry.verifyStay(bookingId, guest), "seller no longer owns the stay");
        assertTrue(registry.verifyStay(bookingId, other), "buyer of the pass owns the stay");
    }

    // ---------------------------------------------------------------- cancel

    function test_Cancel_RefundsHolder_BurnsPass() public {
        uint256 bookingId = _book();
        uint256 balBefore = token.balanceOf(guest);

        vm.prank(guest);
        registry.cancel(bookingId);

        assertEq(token.balanceOf(guest), balBefore + PRICE, "full refund");
        assertFalse(registry.verifyStay(bookingId, guest), "cancelled stay does not verify");
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, bookingId));
        registry.ownerOf(bookingId);
    }

    function test_Cancel_RefundsCurrentHolder_NotOriginalGuest() public {
        uint256 bookingId = _book();
        vm.prank(guest);
        registry.transferFrom(guest, other, bookingId);

        vm.prank(other);
        registry.cancel(bookingId);
        assertEq(token.balanceOf(other), PRICE, "refund goes to current pass holder");
    }

    function test_RevertWhen_CancelByNonHolder() public {
        uint256 bookingId = _book();
        vm.prank(other);
        vm.expectRevert(BookingRegistry.NotPassHolder.selector);
        registry.cancel(bookingId);
    }

    function test_RevertWhen_CancelAfterCheckIn() public {
        uint256 bookingId = _book();
        vm.warp(checkIn);
        vm.prank(guest);
        vm.expectRevert(BookingRegistry.TooLateToCancel.selector);
        registry.cancel(bookingId);
    }

    function test_CancelFreesSlotForRebooking() public {
        uint256 bookingId = _book();
        vm.prank(guest);
        registry.cancel(bookingId);

        uint256 rebooked = _book();
        assertEq(registry.ownerOf(rebooked), guest, "cancelled slot can be rebooked");
    }

    // ---------------------------------------------------------------- settle

    function test_Settle_PaysProviderAfterCheckout() public {
        uint256 bookingId = _book();

        vm.expectRevert(BookingRegistry.StayNotOver.selector);
        registry.settle(bookingId);

        vm.warp(checkOut);
        registry.settle(bookingId);
        assertEq(token.balanceOf(provider), PRICE, "provider paid on settlement");

        vm.expectRevert(BookingRegistry.BookingNotActive.selector);
        registry.settle(bookingId);
    }
}
