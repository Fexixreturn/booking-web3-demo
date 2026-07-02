"""Read-only FastAPI facade over the on-chain BookingRegistry.

The chain is the source of truth; this service just decodes it for HTTP clients.

    RPC_URL=http://127.0.0.1:8545 CONTRACT_ADDRESS=0x... uvicorn app:app
"""

import json
import os
from pathlib import Path

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel
from web3 import Web3

ABI_PATH = Path(__file__).resolve().parent.parent / "out" / "BookingRegistry.sol" / "BookingRegistry.json"
ABI = json.loads(ABI_PATH.read_text())["abi"]

RPC_URL = os.environ.get("RPC_URL", "http://127.0.0.1:8545")
CONTRACT_ADDRESS = os.environ.get("CONTRACT_ADDRESS", "0x" + "0" * 40)

w3 = Web3(Web3.HTTPProvider(RPC_URL))
registry = w3.eth.contract(address=Web3.to_checksum_address(CONTRACT_ADDRESS), abi=ABI)

STATUS = {0: "none", 1: "active", 2: "cancelled", 3: "settled"}

app = FastAPI(title="booking-web3-demo", description="On-chain hotel booking reads")


class QuoteRequest(BaseModel):
    room_id: int
    check_in: int  # unix timestamps, matching the contract
    check_out: int


@app.get("/rooms/{room_id}")
def get_room(room_id: int):
    provider, price, active = registry.functions.rooms(room_id).call()
    if provider == "0x" + "0" * 40:
        raise HTTPException(404, "unknown room")
    return {"room_id": room_id, "provider": provider, "price": str(price), "active": active}


@app.get("/bookings/{booking_id}")
def get_booking(booking_id: int):
    room_id, check_in, check_out, amount, status = registry.functions.bookings(booking_id).call()
    if status == 0:
        raise HTTPException(404, "unknown booking")
    try:
        holder = registry.functions.ownerOf(booking_id).call()
    except Exception:  # pass burned on cancel
        holder = None
    return {
        "booking_id": booking_id,
        "room_id": room_id,
        "check_in": check_in,
        "check_out": check_out,
        "amount": str(amount),
        "status": STATUS.get(status, "unknown"),
        "holder": holder,
        # eth_call on the non-view verifyStay: free read, same return value
        "verified_for_holder": bool(holder) and registry.functions.verifyStay(booking_id, holder).call(),
    }


@app.post("/quote")
def quote(req: QuoteRequest):
    if req.check_in >= req.check_out:
        raise HTTPException(422, "check_in must precede check_out")
    provider, price, active = registry.functions.rooms(req.room_id).call()
    if provider == "0x" + "0" * 40:
        raise HTTPException(404, "unknown room")
    if not active:
        raise HTTPException(409, "room not bookable")
    return {
        "room_id": req.room_id,
        "check_in": req.check_in,
        "check_out": req.check_out,
        "total": str(price),  # flat per-stay pricing, mirrors the contract
        "token": registry.functions.paymentToken().call(),
    }
