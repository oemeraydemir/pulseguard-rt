# Evidence labels — how every claim in this repository is qualified

Every status statement in this project carries one of these labels. They are **not** interchangeable
and must never be collapsed into a single ambiguous `VERIFIED`. If a document says "works", it says
which of these it means.

| Label | Means | Example in this repository |
|---|---|---|
| `IMPLEMENTED` | the code exists in the repository | `src/safe_state_manager.c` exists and compiles |
| `EXECUTION-TESTED` | executed on a live system (QNX version, scenario/command and evidence source stated) | the five-process chain started on a QNX 8.0 guest and the fault→SAFE_STOP path was observed |
| `VERIFIED-BY-DOCUMENTATION` | supported by QNX/API documentation, not executed here | a documented `TimerTimeout` semantic that we rely on but did not measure |
| `PROPOSED` | designed, not implemented | an idea recorded in `docs/DECISIONS.md` |
| `UNVERIFIED` | not yet confirmed | a behaviour nobody has exercised |
| `BLOCKED` | cannot proceed pending a prerequisite | physical HIL (no hardware), authenticated PGRT (no production key) |

## Two boundaries this repository keeps

1. **Code completion is not system completion.** `IMPLEMENTED` says a file exists, nothing more.
2. **Virtual commissioning is not HIL.** Everything here ran on a QNX 8.0 **guest VM** with a
   **simulated** plant. No physical PLC, robot, or real-time target was used. Timing measured in a VM
   is not a hard-real-time proof.

## Status of the 15 components

`docs/IMPLEMENTATION_STATUS.md` is the ledger. In short, and deliberately without rounding up:

- **Software-complete and integration-tested on QNX:** the five-process protective path, the wire
  protocol, the build/ABI path, deployment/lifecycle, the cockpit and Evidence Explorer.
- **Open because hardware does not exist:** the physical plant, the real PLC adapter, robot/HIL
  integration, and any real-time latency measurement against a real target.
- **Blocked on external prerequisites:** the QNX Hypervisor (needs a `qvm` configuration) and
  authenticated PGRT evidence (needs a production key).

No SIL certification, IEC 61508 mapping or functional-safety claim is made anywhere in this
repository.
