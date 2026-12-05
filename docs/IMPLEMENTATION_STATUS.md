# IMPLEMENTATION_STATUS — PulseGuard RT status matrix

This document is a **truthful status matrix**. It records what exists, what has been executed, and what is only designed. Strict labels are used consistently; there is no single ambiguous `VERIFIED` label.

## Labels

| Label | Meaning |
|---|---|
| `IMPLEMENTED` | The code exists in the repository. |
| `EXECUTION-TESTED` | Executed on the live system, with evidence source recorded below. |
| `VERIFIED-BY-DOCUMENTATION` | Supported by QNX/API documentation, not executed. |
| `PROPOSED` | Designed, not implemented. |
| `UNVERIFIED` | Not yet confirmed. |
| `BLOCKED` | Cannot proceed pending a prerequisite/dependency. |

> **Important framing:** Sprint 1 / 1.5 / 1.5.1 / 1.5.2 results below are **reported implementation and test results** from the project's existing documentation and supplied development history (`docs/SPRINT1_PROGRESS.md`, `docs/SPRINT1.5_HARDENING.md`, `docs/EVIDENCE_G3_G4.md`). They were **not independently re-tested during this constitution task** (which is documentation-only). Test dates are the dates recorded in that development history.

---

## 1. Sprint 1 components

| Item | Label | QNX version | Date (reported) | Scenario/command | Evidence source | Limitations |
|---|---|---|---|---|---|---|
| `sensor_sim` (sensor/heartbeat generator + deterministic fault injection) | IMPLEMENTED + EXECUTION-TESTED | 8.0.0 | 2026-11-14 | Sprint 1 demo S1/S2 (`tool/run_sprint1_demo.sh`) | `SPRINT1_PROGRESS.md` §2–5 | simulated only; not a physical sensor |
| `rt_controller` (watchdog, fault detection, PROTECT/CLEAR, local latch) | IMPLEMENTED + EXECUTION-TESTED | 8.0.0 | 2026-11-14 | S1/S2/S3 | `SPRINT1_PROGRESS.md`; `SPRINT1.5_HARDENING.md` §2 | two-threaded; VM timing is not hard real-time |
| `safe_state_manager` (latched safe-state authority) | IMPLEMENTED + EXECUTION-TESTED | 8.0.0 | 2026-11-14 | S1/S2 + state-machine ordering tests | `SPRINT1_PROGRESS.md`; `SPRINT1.5_HARDENING.md` | existing core (latch / PROTECT / CLEAR / RESET) implemented; Sprint 2 cell command/ACK interface is PROPOSED (see §3) |
| `prt_proto.h` shared protocol (heartbeat + fault packing) | IMPLEMENTED + EXECUTION-TESTED | 8.0.0 | 2026-11-14 | used by all S1 processes | `SPRINT1_PROGRESS.md` §2 | packed 32-bit pulse values |

## 2. Sprint 1.5 / 1.5.1 / 1.5.2 behavior

| Item | Label | QNX version | Date (reported) | Scenario/command | Evidence source | Limitations |
|---|---|---|---|---|---|---|
| CLEAR is an observation, does not clear the latch | EXECUTION-TESTED | 8.0.0 | 2026-11-14 | S1/S2; ordering cases 1–4 | `SPRINT1.5_HARDENING.md` §1, §1.5.1 | — |
| RESET requires a cleared condition; rejects while active | EXECUTION-TESTED | 8.0.0 | 2026-11-14 | S1 RESET#1 rejected / #2 accepted | `SPRINT1.5_HARDENING.md` §1 | — |
| CLEAR associated with active fault only (fault sequence) | EXECUTION-TESTED | 8.0.0 | 2026-11-14 | ordering cases 1–4 | `SPRINT1.5_HARDENING.md` §1.5.1 | — |
| Monotonic fault-sequence validation (stale/duplicate rejection) | EXECUTION-TESTED | 8.0.0 | 2026-11-14 | ordering cases 5–6 | `SPRINT1.5_HARDENING.md` §1.5.1 | — |
| High-water mark retained across RESET during manager process lifetime | EXECUTION-TESTED | 8.0.0 | 2026-11-14 | ordering cases 7–9 | `SPRINT1.5_HARDENING.md` §1.5.2 | in-memory only; lost on manager restart |
| Controller local latch when `safe_state_manager` absent (Scenario 3) | EXECUTION-TESTED | 8.0.0 | 2026-11-14 | S3 (manager absent) | `SPRINT1.5_HARDENING.md` §3 | proves controller-local latch persistence, **not** physical actuator stopping |

### Reported limitations (must remain explicit)
- **Manager process restart loses its in-memory high-water mark** (`highest_fault_seq` restarts at 0).
- **Controller restart may produce sequence values rejected by a still-running manager** (its `fault_seq` restarts below the manager's high-water mark).
- **Pulse sequence packing has a finite range and wrap is not currently supported.**
- **Existing source heartbeat and PROTECT/CLEAR encodings can exceed `INT_MAX`** (the signed-`int` pulse parameter); corrected layouts are proposed in the contract (§9) and tracked in `DECISIONS.md` Decision 13 — the source is not yet changed.
- **Manager-absence testing demonstrates controller-local latch persistence, not physical actuator stopping** (no actuator path existed during Sprint 1–1.5.2).
- **Existing SIGUSR1 RESET is a prototype/test interface, not a final operator authentication mechanism.**

## 3. Status by current source (updated 2026-11-17)

> The items below were listed as PROPOSED/UNVERIFIED in earlier versions of this document. As of the 2026-11-17 audit and remediation, the corresponding **source files exist** in the repository and are labeled `IMPLEMENTED` (or `SIMULATED`). The label `NOT VERIFIED IN THIS SESSION` means the component was reviewed statically but its **runtime behavior was not executed** in the audit environment (no gcc/qcc/godot toolchain available; live QNX guest not accessed). This preserves the distinction between *source implementation* and *runtime verification*.

| Item | Label | Notes |
|---|---|---|
| Virtual PLC production sequence (inside `virtual_cell`) | IMPLEMENTED (runtime NOT VERIFIED IN THIS SESSION) | `src/virtual_cell.c` drives the canonical C model via `cell_pipeline_plc.h` |
| Four-zone inspection sample API and simulated sensor adapter | IMPLEMENTED | `src/sorting_sensor_adapter.h` supplies separate correlated ID/weight/deformation samples to `src/sorting_pipeline.h`; SIMULATED only. Host MSVC tests: `t_sorting_pipeline.c` 25 checks/0 failures; `t_sorting_pipeline_detail.c` 76/0. These are not QNX runtime evidence. |
| Weight/deformation/ID device adapter | BLOCKED | No device model, protocol, driver, or I/O map is present in the repository; no DEVICE source is emitted |
| Pipeline-3 fixture to Dispatch/Cockpit inspection detail | IMPLEMENTED | Offline C-model fixture preserves package ownership, sensor source/status/sequence/freshness, and decision reason; Godot is read-only. Independent Python trace/structure checks PASS; Godot 4.7.2 headless contract test: 42 checks PASS. |
| Pipeline-3 live bridge telemetry | NOT_CONFIGURED | Existing bridge still declares `pipeline3: NOT_CONFIGURED`; this work does not change the query/wire contract or claim live QNX sensor telemetry |
| Cell pipeline PLC host-shim regression | IMPLEMENTED | `t_cell_pipeline_plc.c`: 11 checks/0 failures using the repository host QNX shim; this does not verify a QNX target runtime or physical PLC. |
| Virtual robot/conveyor actuator state | SIMULATED | deterministic simulated motion; zero-motion verification is software-simulated |
| Virtual actuator interface (`SAFE_STOP`/`RESUME` command channel) | IMPLEMENTED | `virtual_cell.c` receiver thread handles `prt_cell` commands |
| ACK path (`prt_ack`, actuator acknowledgement) | IMPLEMENTED | `SAFE_STOPPED` ACK only when model STOPPED and motion zero |
| `telemetry_bridge` (rings + notification pulses + TCP/JSON) | IMPLEMENTED (runtime NOT VERIFIED IN THIS SESSION) | `src/telemetry_bridge.c`, observer-only, TCP 7777 |
| Godot Virtual Cockpit | IMPLEMENTED (runtime NOT VERIFIED IN THIS SESSION) | `godot/cockpit/cockpit_shell.gd` (881 lines, 12 pages); observer-only |
| Optional AI diagnostic assistant | IMPLEMENTED (offline advisory) | `godot/ai/ops_advisor.gd`; provider NOT_CONFIGURED; advisory only |
| QNX Hypervisor feasibility | NOT_CONFIGURED / NOT_AVAILABLE | no hypervisor observer interface; architecture preview only; BSP ≠ hypervisor support |
| Host–guest communication (hypervisor) | NOT_IMPLEMENTED | requires feasibility approval + platform evidence |
| Corrected pulse encodings (heartbeat, PROTECT/CLEAR, SAFE_STOP/RESUME, ACK, telemetry notification) with signed-int range proofs | PROPOSED | contract §9; source not yet updated — tracked in `DECISIONS.md` Decision 13 |
| `safe_state_manager` second receiver thread (`prt_ack`) | PARTIALLY_IMPLEMENTED | source has a single receive loop on `prt_safe` that also answers queries; a separate `prt_ack` receiver is not present |
| Telemetry ring bootstrap / restart lifecycle (shared-memory object creation, naming/discovery, readiness handshake) | NOT_CONFIGURED | requires QNX 8.0.0 verification; `/dev/shm` not assumed |
| Zero-motion flag in actuator ACK | IMPLEMENTED | `SAFE_STOPPED` derived from ACK `zero_motion_flag=1`, not from telemetry |
| `core_alive` manager-to-cell liveness | NOT_CONFIGURED | design spec produced (Option B); not implemented; requires owner approval + QNX testing (implementation not in this repository) |

### Host validation for the four-zone sensor/Dispatch integration

The following checks were run on the Windows host. They validate the C model, generated offline fixture, and read-only Dispatch contract only; they are **not** QNX target execution or physical sensor/PLC tests.

| Command/test | Result |
|---|---|
| MSVC `/std:c11 /O2 /TC` build/run of `tool/t_sorting_pipeline.c` | `RESULT checks=25 fails=0` |
| MSVC `/std:c11 /O2 /TC` build/run of `tool/t_sorting_pipeline_detail.c` | `RESULT checks=76 fails=0` |
| MSVC `/std:c11 /O2 /TC` build/run of `tool/t_cell_pipeline_plc.c` with `tool/host_shim` | `RESULT checks=11 fails=0` |
| MSVC `/std:c11 /O2 /TC` build/run of `tool/trace_gen_pipeline.c` | Exit 0; `t=148020 done=40 inflight=0 check=0`; generated fixture SHA-256 matches the active fixture |
| `python tool/check_pipeline_trace.py godot/fixtures/pipeline_fixture.jsonl` | `TRACE_CHECK PASS` (2,077 rows) |
| `python tool/check_pipeline_fixture_struct.py godot/fixtures/pipeline_fixture.jsonl` | `STRUCT_CHECK PASS` (2,077 rows) |
| Godot 4.7.2 headless `godot/tests/headless_dispatch_contract_test.gd` | `DISPATCH_CONTRACT PASS checks=42` |

## 4. Verified-by-documentation facts

| Item | Label | Notes |
|---|---|---|
| `MsgSendPulse` 32-bit payload limit; channel/connection ownership (client cannot receive on another process's channel) | VERIFIED-BY-DOCUMENTATION | QNX IPC model |
| Bounded send (`TimerTimeout` + `_NTO_TIMEOUT_SEND/_REPLY`) | VERIFIED-BY-DOCUMENTATION (+ EXECUTION-TESTED for D4) | D4 probe evidence in `EVIDENCE_G3_G4.md` |
| QNX 8.0 API signatures (channels, pulses, timers) | VERIFIED-BY-DOCUMENTATION | `SPRINT0_QNX_FEASIBILITY.md` §3 |

## 5. What is being reported vs. what is being asserted

- This document reports the **existing** implementation and its execution evidence as recorded in the project history.
- It does **not** assert that any proposed component (`virtual_cell`, `telemetry_bridge`, Godot, AI, hypervisor) exists or has been tested.
- No test output or dates have been invented beyond the recorded project history.
