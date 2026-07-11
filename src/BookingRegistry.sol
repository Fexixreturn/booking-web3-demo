// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC721} from "openzeppelin-contracts/contracts/token/ERC721/ERC721.sol";

/// @title BookingRegistry — hotel bookings paid in ERC-20, owned as ERC-721 StayPasses.
/// @notice Providers list rooms priced in a payment token. Guests book by paying the
///         token price; the booking is minted to them as a transferable StayPass NFT
///         (tokenId == bookingId). Whoever holds the pass owns the stay: they can be
///         verified on-chain and they receive the refund on cancellation.
contract BookingRegistry is ERC721 {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Active,
        Cancelled,
        Settled
    }

    struct Room {
        address provider;
        uint256 price; // flat price per stay, in paymentToken units
        bool active;
    }

    struct Booking {
        uint256 roomId;
        uint64 checkIn;
        uint64 checkOut;
        uint256 amount;
        Status status;
    }

    error UnknownRoom();
    error RoomInactive();
    error InvalidStayWindow();
    error SlotTaken();
    error BookingNotActive();
    error NotPassHolder();
    error TooLateToCancel();
    error StayNotOver();

    event RoomListed(uint256 indexed roomId, address indexed provider, uint256 price);
    event Booked(
        uint256 indexed bookingId,
        uint256 indexed roomId,
        address indexed guest,
        uint64 checkIn,
        uint64 checkOut,
        uint256 amount
    );
    event StayVerified(uint256 indexed bookingId, address indexed who, bool valid);
    event Cancelled(uint256 indexed bookingId, address indexed refundee, uint256 amount);
    event Settled(uint256 indexed bookingId, address indexed provider, uint256 amount);

    /// @dev Assumes a standard ERC-20; fee-on-transfer / rebasing tokens break the
    ///      escrowed `amount == received` invariant and are unsupported.
    IERC20 public immutable paymentToken;

    uint256 public nextRoomId = 1;
    uint256 public nextBookingId = 1;

    mapping(uint256 roomId => Room) public rooms;
    mapping(uint256 bookingId => Booking) public bookings;
    mapping(uint256 roomId => uint256[]) internal _roomBookings;

    constructor(IERC20 token) ERC721("StayPass", "STAY") {
        paymentToken = token;
    }

    // ---------------------------------------------------------------- rooms

    function listRoom(uint256 price) external returns (uint256 roomId) {
        roomId = nextRoomId++;
        rooms[roomId] = Room({provider: msg.sender, price: price, active: true});
        emit RoomListed(roomId, msg.sender, price);
    }

    function setRoomActive(uint256 roomId, bool active) external {
        Room storage room = rooms[roomId];
        if (room.provider != msg.sender) revert UnknownRoom();
        room.active = active;
    }

    // ------------------------------------------------------------- bookings

    /// @notice Pay the room's ERC-20 price and receive a StayPass NFT for the slot.
    function book(uint256 roomId, uint64 checkIn, uint64 checkOut) external returns (uint256 bookingId) {
        Room memory room = rooms[roomId];
        if (room.provider == address(0)) revert UnknownRoom();
        if (!room.active) revert RoomInactive();
        if (checkIn >= checkOut || checkIn < block.timestamp) revert InvalidStayWindow();

        // ponytail: O(n) scan over a room's LIVE bookings (cancel/settle prune the
        // array, so this stays bounded by concurrent active stays, not lifetime
        // volume); move to an interval tree / per-night bitmap only if a single
        // room ever holds thousands of *simultaneous* active stays.
        uint256[] storage ids = _roomBookings[roomId];
        for (uint256 i = 0; i < ids.length; i++) {
            Booking storage prior = bookings[ids[i]];
            if (prior.status == Status.Active && checkIn < prior.checkOut && prior.checkIn < checkOut) {
                revert SlotTaken();
            }
        }

        bookingId = nextBookingId++;
        bookings[bookingId] =
            Booking({roomId: roomId, checkIn: checkIn, checkOut: checkOut, amount: room.price, status: Status.Active});
        ids.push(bookingId);

        paymentToken.safeTransferFrom(msg.sender, address(this), room.price);
        _safeMint(msg.sender, bookingId); // tokenId == bookingId

        emit Booked(bookingId, roomId, msg.sender, checkIn, checkOut, room.price);
    }

    /// @notice On-chain proof that `who` currently owns the stay (holds its StayPass).
    /// @dev Attests pass ownership of an active booking, NOT live occupancy: true
    ///      before check-in and after check-out (until settle). Non-view so it emits
    ///      an auditable StayVerified event; use eth_call for a free read — same return.
    function verifyStay(uint256 bookingId, address who) external returns (bool valid) {
        valid = bookings[bookingId].status == Status.Active && _ownerOf(bookingId) == who;
        emit StayVerified(bookingId, who, valid);
    }

    /// @notice Current pass holder cancels before check-in: pass burns, tokens refund to them.
    /// @dev Full refund by design (demo); production would keep a cancellation fee.
    function cancel(uint256 bookingId) external {
        Booking storage b = bookings[bookingId];
        if (b.status != Status.Active) revert BookingNotActive();
        if (_ownerOf(bookingId) != msg.sender) revert NotPassHolder();
        if (block.timestamp >= b.checkIn) revert TooLateToCancel();

        b.status = Status.Cancelled;
        _removeRoomBooking(b.roomId, bookingId);
        _burn(bookingId);
        paymentToken.safeTransfer(msg.sender, b.amount);

        emit Cancelled(bookingId, msg.sender, b.amount);
    }

    /// @notice After check-out, release the escrowed payment to the room's provider.
    function settle(uint256 bookingId) external {
        Booking storage b = bookings[bookingId];
        if (b.status != Status.Active) revert BookingNotActive();
        if (block.timestamp < b.checkOut) revert StayNotOver();

        b.status = Status.Settled;
        _removeRoomBooking(b.roomId, bookingId);
        address provider = rooms[b.roomId].provider;
        paymentToken.safeTransfer(provider, b.amount);

        emit Settled(bookingId, provider, b.amount);
    }

    /// @dev Swap-remove a now-inactive booking from its room's overlap-scan list,
    ///      keeping book()'s loop bounded by concurrent active stays.
    function _removeRoomBooking(uint256 roomId, uint256 bookingId) internal {
        uint256[] storage ids = _roomBookings[roomId];
        for (uint256 i = 0; i < ids.length; i++) {
            if (ids[i] == bookingId) {
                ids[i] = ids[ids.length - 1];
                ids.pop();
                return;
            }
        }
    }
}
