# booking-web3-demo

Hotel bookings as on-chain assets: rooms are paid for in an ERC-20 token, every
booking is minted as a transferable **StayPass** ERC-721, and a FastAPI backend
reads booking state straight from the chain. Built as a focused demo of the
patterns behind a Web3-enabled booking platform — 13 Foundry tests, green.

## JD requirement → implementation

| Requirement | Where | How |
|---|---|---|
| Token-based payments | `src/BookingRegistry.sol` — `book()`, `cancel()`, `settle()` | Room price pulled via ERC-20 `transferFrom` into escrow on booking; refunded to the pass holder on cancel; released to the provider after checkout (OZ `SafeERC20`) |
| On-chain verification | `src/BookingRegistry.sol` — `verifyStay(bookingId, who)` | Returns true iff `who` currently holds the StayPass for an active booking; emits an auditable `StayVerified` event (read free via `eth_call`) |
| Decentralized identity / ownership | ERC-721 StayPass (`tokenId == bookingId`) | The pass **is** the booking: transfer it and the new holder verifies as the guest and receives any refund — ownership lives in the wallet, not a database row |
| Backend integration | `backend/app.py` | web3.py reads over the contract ABI: `GET /rooms/{id}`, `GET /bookings/{id}` (includes live `verifyStay`), `POST /quote` |

## Run

```bash
forge test                      # contracts: 13 tests

forge build                     # backend needs the ABI in out/
cd backend
pip install -r requirements.txt
python3 demo.py                 # offline self-check: ABI ↔ backend wiring
RPC_URL=http://127.0.0.1:8545 CONTRACT_ADDRESS=0x... uvicorn app:app
```

## Architecture

One contract owns the whole booking lifecycle. `BookingRegistry` is itself the
ERC-721 collection, so minting, burning and ownership checks need no external
calls; the ERC-20 payment token is injected at construction. Payments sit in
contract escrow between booking and checkout, which makes cancel-refund and
provider-settlement pure state transitions with no off-chain reconciliation.
Double-booking is prevented by an on-chain interval-overlap check per room, and
all authorization derives from current NFT ownership rather than stored guest
addresses — which is what makes the passes safely transferable. The backend is
deliberately stateless: the chain is the single source of truth and FastAPI is
just a typed HTTP view over it.

### Scope notes (demo simplifications)

- **Cancellation is a full refund** before check-in. That makes the escrow math
  provably value-conserving, but leaves an inventory-lock griefing vector (book
  a rival's slots, cancel just before check-in, pay only gas). Production adds a
  cancellation-fee schedule; out of scope here on purpose.
- **Escrow assumes a standard ERC-20.** Fee-on-transfer and rebasing tokens
  would break the `amount == received` assumption and are not supported.
- **`verifyStay` attests pass ownership, not live occupancy** — it is true
  whenever the holder owns an active pass, including before check-in and after
  check-out (until `settle`). Add a `block.timestamp` window check if you need
  "is this guest here *right now*".
