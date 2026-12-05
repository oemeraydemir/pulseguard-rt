# Virtual factory scope — proposal for an owner decision (Decision 16)

Status: **PROPOSED**. Nothing in `tool/pg_master.py` or the component verdicts has been changed by this document.
It becomes effective only when the owner records a named, dated decision (see "Decision record" below).

## Why
Components 2, 4, 9, 10 and 11 are held open only because no plant, PLC or robot hardware exists. The owner has stated
(2026-12-04) that physical hardware is not available and that the project should be defined as a virtual factory
that is its own system. That is a legitimate scope, provided two acceptance levels stay separate and every artefact says
which one it belongs to.

## Two levels
| Level | Meaning | Where it is measured |
|---|---|---|
| `SIMULATION_ACCEPTANCE` | the requirement is met and measured inside the virtual factory | host, QNX guest VM, virtual PLC |
| `PHYSICAL_ACCEPTANCE`   | the requirement is met on real hardware | not available: stays PENDING |

A component may be `SIMULATION_COMPLETE` with `PHYSICAL_ACCEPTANCE_PENDING`. It is never reported as physically accepted.

## What now exists (executed, labelled SIMULATION / SYNTHETIC / DEMO)
| Artefact | What it is | Tests |
|---|---|---|
| `tool/virtual_plc.py` | Modbus TCP software PLC: 10 ms scan, heartbeat + comms watchdogs, SAFE_STOP latch, gated RESET, seq/ACK judgement, outputs de-energised outside RUN | `test_virtual_plc.py` (16, mutation-checked) |
| `tool/virtual_factory.py` | deterministic plant (12 m belt, 4 sorting arms, ident sensors, jam/sensor faults), cell controller (policies `defer`/`strict`), independent jam supervisor; controller<->PLC traffic uses the real Modbus PDU codec | `test_virtual_factory.py` (11) |
| `tool/factory_replay_export.py`, `godot/factory/*`, cockpit page 17 | deterministic scenario traces (schema `pulseguard.factory_trace/1`) replayed in the cockpit: hash re-verified in Godot, held-not-interpolated, read-only | `test_factory_replay_export.py` (11), `headless_factory_replay_test` (46), `headless_factory_replay_view_test` (28), `headless_factory_scene3d_test` (43) |
| 8 scenarios | normal production, heartbeat timeout, PLC link loss, sensor fault, conveyor jam with gated recovery, close product pair (defer vs strict), replayed/duplicate command injection | every scenario run twice: identical trace hash |
| `tool/sim_acceptance.py` + `config/pulseguard/sim_acceptance.json` | SIMULATION_ACCEPTANCE: every figure tagged SIMULATION_CLOCK or HOST_LOOPBACK | 10 criteria |
| `tool/demo_pki.py` | DEMO root CA + certificates for `PGRT-VM-SAFETY-001`, `-VM-OBSERVER-001`, `PGRT-PLC-VIRTUAL-001`, `PGRT-ROBOT-SIM-001`; signed envelopes with fresh nonce + session id; replay ledger; evidence-bundle binding | `test_demo_pki.py` (14, mutation-checked) |
| `tool/pg_master.py` stages `S18_virtual_factory`, `S19_demo_pki` | report a separate "Simulation scope" section; **counts above it are unchanged** | master run |

Run: `python tool/virtual_factory.py` (scenarios), `python tool/sim_acceptance.py`, `python tool/pg_master.py --out CIKAN`.
Demo PKI needs `pip install cryptography`; without it S19 is BLOCKED, not PASS.

## Design points worth stating to a reviewer
* **Defer vs strict.** Two products 0.3 s apart for the same arm: `strict` sends at once and the PLC refuses (arm busy) so the second
  product leaves on the reject end; `defer` waits for the arm if the product can still be served in time and sorts both.
* **Recovery is explicit.** Heartbeat or link returning, or a SAFE_STOP demand being released, never restarts motion by itself; an
  accepted RESET is required and is refused while the cause persists.
* **The supervisor is a role model.** `Supervisor` mimics the protective-authority role on the host. The real authority is
  `src/safe_state_manager.c` on QNX and is not replaced by it.

## What it does not show
* It is not a certified PLC or vendor runtime; no compatibility with any physical controller is shown.
* Simulation-clock latencies are exact by construction; the Modbus round trip is a wall-clock loopback sample on a general-purpose host.
  Neither is a hard-real-time or target result, and neither replaces `config/pulseguard/rt_acceptance.json` (SCHED_FIFO on a real target).
* A key or certificate issued by the project's own root is DEMO class and never PRODUCTION (`docs/PGRT_KEY_PROVISIONING.md`).

## Still open
1. `virtual_cell` (C, QNX) still uses its in-process PLC model. A native C port of the Virtual PLC (Modbus TCP server) now exists and is host-verified against the Python reference: see `docs/VIRTUAL_PLC_QNX.md`. Not yet done: a qcc build and a QNX guest run, and wiring `virtual_cell` to it.
   build and a run on the guest to be evidence, so it is not claimed.
2. Component 14 boot/isolation needs a real Hypervisor host (unchanged).
3. (done) Godot cockpit replay of scenario traces: see `docs/FACTORY_REPLAY.md`. 3D view of the same traces: `godot/factory/factory_scene3d.gd`. Not done, on purpose: feeding page 12 (the d13 cell with DWS/lanes/AMRs), whose plant differs.

## Decision record (to be filled by the owner)
Decision 16 — scope: virtual factory demonstrator.  Copy `config/pulseguard/scope_decision.TEMPLATE.json` to `scope_decision.json` and fill approved_by, date, document_sha256.
Until this line is filled, component verdicts follow `docs/COMPONENT_ACCEPTANCE_CRITERIA.md` unchanged.
