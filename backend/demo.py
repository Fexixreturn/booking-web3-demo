"""Offline self-check: fails if the backend<->contract wiring breaks.

No node needed — verifies the compiled ABI still matches what app.py calls,
and that calldata encoding for the core functions is sane.

    cd backend && python3 demo.py
"""

from eth_utils import keccak
from web3 import Web3

from app import ABI, app, registry

EXPECTED_SIGNATURES = [
    "book(uint256,uint64,uint64)",
    "verifyStay(uint256,address)",
    "cancel(uint256)",
    "settle(uint256)",
    "listRoom(uint256)",
    "rooms(uint256)",
    "bookings(uint256)",
    "ownerOf(uint256)",
    "paymentToken()",
]


def selector(sig: str) -> str:
    return "0x" + keccak(text=sig)[:4].hex()


def encode(fn: str, args: list) -> str:
    # web3 v6 uses encodeABI, v7 renamed it to encode_abi
    enc = getattr(registry, "encode_abi", None) or registry.encodeABI
    return enc(fn, args=args)


def main() -> None:
    # 1. Every function app.py (or a writer client) relies on exists in the ABI.
    abi_names = {e["name"] for e in ABI if e["type"] == "function"}
    for sig in EXPECTED_SIGNATURES:
        name = sig.split("(")[0]
        assert name in abi_names, f"ABI missing {name} — contract/backend drift"

    # 2. Calldata encoding round-trips to the right 4-byte selectors.
    guest = Web3.to_checksum_address("0x" + "ab" * 20)
    checks = [
        ("book", [1, 1_750_086_400, 1_750_259_200], "book(uint256,uint64,uint64)"),
        ("verifyStay", [1, guest], "verifyStay(uint256,address)"),
        ("cancel", [1], "cancel(uint256)"),
    ]
    for fn, args, sig in checks:
        data = encode(fn, args)
        assert data.startswith(selector(sig)), f"{fn}: selector mismatch for {sig}"

    # 3. FastAPI routes exist.
    paths = {r.path for r in app.routes}
    for path in ("/rooms/{room_id}", "/bookings/{booking_id}", "/quote"):
        assert path in paths, f"route {path} missing"

    print(f"OK: ABI ({len(abi_names)} fns), calldata selectors, and API routes all consistent")


if __name__ == "__main__":
    main()
