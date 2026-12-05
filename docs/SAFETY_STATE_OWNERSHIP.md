# SAFETY_STATE_OWNERSHIP — PulseGuard RT safety boundaries and state ownership

Status: authoritative safety-ownership contract (2026-11-21). This document consolidates the safety/authority facts scattered across `ARCHITECTURE.md`, `INTERFACE_CONTRACTS.md`, `DECISIONS.md`, and `docs/EVIDENCE_LABELS.md` into one unambiguous statement. It is read-only; it does not change behavior.

---

## 1. Core principle

The **protective decision and the protective latch** are owned by `safe_state_manager` (sole authority). `rt_controller` retains an **independent local fault-latch** (detection/latching) that does not depend on the manager or on the host. No observer (telemetry/cockpit/AI), the PLC (`virtual_cell`), or the operator may influence a protective decision or clear a latch. Operator action applies only to **recovery after the fault clears**.

## 2. Authority map

| Decision / state | Owner | Notes |
|---|---|---|
| Sensor fault detection | `rt_controller` | watchdog + out-of-bounds checks; local latch |
| PROTECT / CLEAR notification | `rt_controller` → `safe_state_manager` | observation/command per contract §2 |
| Latched safe state (`SAFE_STATE_ACTIVE`) | `safe_state_manager` | only when valid PROTECT accepted |
| RESET acceptance / rejection | `safe_state_manager` | only when `condition_cleared` + authorized request |
| SAFE_STOP / RESUME command | `safe_state_manager` → `virtual_cell` | §3 |
| Actuator ACK evaluation (zero-motion) | `safe_state_manager` | §4; `SAFE_STOPPED` only from correlated ACK |
| Normal production authority | virtual PLC (inside `virtual_cell`) | never a safety authority |
| Recovery request (intent) | operator | never overrides active fault; never clears latch |
| Telemetry / cockpit / AI | observers | read-only; no control authority |

### 2.1 Distinction of safety claims (must not be conflated)

| Claim | Owner | What it establishes | What it does NOT establish |
|---|---|---|---|
| Authoritative safety decision/latch | `safe_state_manager` | the latched safe state (`SAFE_STATE_ACTIVE`) exists and gates RESET/RESUME | physical robot motion; physical zero motion |
| Independent local fault latch | `rt_controller` | local detection/latching persists independent of the manager/host | the manager's safety state; actuator state |
| Simulated actuator ACK (`zero_motion_flag`) | `safe_state_manager` evaluates; `virtual_cell` produces | the **simulated** actuator is STOPPED with simulated zero motion | physical zero motion; physical safety |
| Physical zero-motion verification | hardware workstream (D6) — NOT present | nothing (no physical measurement exists) | — |

**Explicit statement:** a `SAFE_STOPPED` ACK with `zero_motion_flag=1` substantiates **simulated** zero motion only. It does **not** prove physical zero motion and is not an independent physical safety measurement. No physical zero-motion verification exists in this project. The ACK path itself is governed by `INTERFACE_CONTRACTS.md` §4 and `DECISIONS.md` D8–D9.

## 3. Trust boundaries (from `ARCHITECTURE.md` §5)

- **Safety boundary:** `sensor_sim` → `rt_controller` → `safe_state_manager`. Nothing outside this chain influences the protective decision or latch.
- **Observer boundary:** `telemetry_bridge` + Godot are read-only observers w.r.t. safety; they may *request* recovery (operator intent), never decide it.
- **Simulation boundary:** `virtual_cell` executes commands from the safety boundary; it is not a safety authority. `SAFE_STOPPED` evidence comes from the simulated actuator's ACK (`zero_motion_flag`), evaluated by `safe_state_manager` directly and independently of telemetry. Telemetry is display-only. This is **simulated actuator evidence, not an independent physical measurement**; it does not prove physical zero motion.
- **UNVERIFIED note:** `safe_state_manager` currently has a single receive loop on `prt_safe` that also answers queries; a **separate `prt_ack` receiver thread is not present** (`IMPLEMENTATION_STATUS.md` §3). The manager↔`prt_ack` ACK-receipt interaction behavior is therefore **UNVERIFIED** in the current source, even though the encoding and evaluation semantics are specified in the contract.
- **Policy/diagnostic boundary:** any AI/diagnostic component is isolated; failure must not compromise the protective path.

## 4. State machine (the `safe_state_manager` hazardous transition matrix)

States (latch authority): `NORMAL` → `SAFE_STATE_ACTIVE` → (`RESET_REJECTED`/`NORMAL`).

| From | Event | Guard | To |
|---|---|---|---|
| NORMAL | valid PROTECT (monotonic fault_seq) | — | SAFE_STATE_ACTIVE |
| SAFE_STATE_ACTIVE | stale/duplicate PROTECT | fault_seq ≤ high-water | ignore (unchanged) |
| SAFE_STATE_ACTIVE | CLEAR (observation) | matches active fault_seq | records `condition_cleared`; latch stays |
| SAFE_STATE_ACTIVE | RESET request | NOT cleared | RESET_REJECTED |
| RESET_REJECTED | RESET request | cleared | ACCEPTED → RESUME command |
| SAFE_STATE_ACTIVE | operator request | never overrides active fault | rejected |

Key invariants (see `DECISIONS.md` D8–D10):
- CLEAR is an **observation**, not a reset.
- RESET must not bypass an active fault.
- A missing telemetry bridge / disconnected cockpit must not compromise the protective path.
- ACK missing/stale/malformed/mismatched ⇒ `ACTUATOR_STATE_UNKNOWN` (never "stopped").

## 5. Channel ownership (receivers)

| Channel | Owned/created by (receiver) | Sender |
|---|---|---|
| `prt_ctl` | `rt_controller` | `sensor_sim` |
| `prt_safe` | `safe_state_manager` | `rt_controller` |
| `prt_ack` | `safe_state_manager` | `virtual_cell` |
| `prt_cell` | `virtual_cell` | `safe_state_manager` |
| `prt_telemetry` | `telemetry_bridge` | producers (notification pulses) |

`name_open()` grants a **connection** (send-side), never receive permission on another process's channel.

## 6. Authority vs. capability distinction

- **Authority** = who decides (above table).
- **Capability** = what code can already do. Source may contain more than is currently authorized; this document records the *authorized/decided* ownership. Nothing here grants or denies code paths; it records the intended architecture.

## 7. Acceptance (safety)

- Protective core independent of Godot/AI/telemetry/host (verified by architecture + runtime evidence once target run).
- No telemetry operation blocks a protective loop.
- Missing bridge/controller crash does not compromise the protective path.
- No SIL / IEC 61508 / production safety certification claims.
