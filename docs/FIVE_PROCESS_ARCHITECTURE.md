# FIVE_PROCESS_ARCHITECTURE — pulseGuard RT embedded process responsibilities

Status: authoritative per-process responsibility documentation for the five QNX processes (2026-11-21). Statements are verified against source where indicated; runtime status reflects owner decision D1 (target not authorized ⇒ runtime BLOCKED / NOT RUN).

---

## 1. Overview

The QNX guest runs five processes. Sequence (dependency order for lifecycle start): `safe_state_manager` → `virtual_cell` → `rt_controller` → `sensor_sim` → `telemetry_bridge` (see `BUILD_AND_TEST.md` §5.7).

| Process | Role | Authority | Source |
|---|---|---|---|
| `sensor_sim` | heartbeat generation + deterministic fault injection | none (simulated sensor) | `src/sensor_sim.c` |
| `rt_controller` | independent fault detection; local latch | detection/latching | `src/rt_controller.c` |
| `safe_state_manager` | latched safe-state authority; recovery | **sole safety authority** | `src/safe_state_manager.c` |
| `virtual_cell` | Virtual PLC production + actuator command/ACK | production only; not safety | `src/virtual_cell.c` |
| `telemetry_bridge` | observer-only event distribution; TCP/JSON | none | `src/telemetry_bridge.c` |

## 2. Per-process detail

### 2.1 `sensor_sim`
- **Initialization:** emits heartbeat pulses with monotonic `seq`, `status`, `value`; deterministic fault injection flags `-f/-o/-r/-d`.
- **Shutdown:** stops heartbeat emission (simulated communication loss).
- **Communication partners:** sender → `rt_controller` (`prt_ctl`).
- **Data ownership:** produces sensor samples; does not read/write other channels.
- **Failure handling:** on simulated loss it stops emitting; it never clears a QNX fault latch.
- **Lifecycle observations:** launch liveness reported by host harness; not a readiness/safety claim.
- **Safety responsibilities:** none (a sensor model, not an authority).
- **Dependencies:** `prt_proto.h` pack.

### 2.2 `rt_controller`
- **Initialization:** creates/attaches `prt_ctl`; two threads (bounded receiver + absolute-periodic watchdog).
- **Shutdown:** clears/terminates receive loop; PID-scoped cleanup by host harness.
- **Communication partners:** receives from `sensor_sim`; sends PROTECT/CLEAR → `safe_state_manager` (`prt_safe`).
- **Data ownership:** its local fault latch `highest_fault_seq`-agnostic (controller-local state).
- **Failure handling:** if manager absent, still latches locally; never suppresses detection.
- **Lifecycle observations:** controller-local latch (S3 scenario) recorded; not physical actuator stopping.
- **Safety responsibilities:** independent fault detection + local latch.
- **Dependencies:** `prt_proto.h`, `prt_rt.h` (RT setup).

### 2.3 `safe_state_manager`
- **Initialization:** owns `prt_safe` (+ intended `prt_ack`; separate receiver not present); single receive loop that also answers queries.
- **Shutdown:** latch state in-memory; lost on manager restart (documented limitation).
- **Communication partners:** receives PROTECT/CLEAR; sends SAFE_STOP/RESUME → `virtual_cell`; receives ACK (intended `prt_ack`).
- **Data ownership:** the latched safe state; high-water mark; `condition_cleared`.
- **Failure handling:** missing ACK, stale/malformed ACK ⇒ `ACTUATOR_STATE_UNKNOWN`; latch unaffected.
- **Lifecycle observations:** `manager_uptime_ms` progression; restart observed via uptime regression (device_health).
- **Safety responsibilities:** sole safety authority; recovery only when cleared.
- **Dependencies:** `prt_proto.h`, `prt_rt.h`.

### 2.4 `virtual_cell`
- **Initialization:** owns `prt_cell`; PLC thread + actuator/query receiver; world mutex (PI).
- **Shutdown:** stops production; actuator state reported UNKNOWN on crash/deadlock (thread-level separation only, not process isolation).
- **Communication partners:** receives SAFE_STOP/RESUME; sends ACK → `safe_state_manager`; optional telemetry publisher (own ring only).
- **Data ownership:** PLC model + actuator state; `plc.faults` not cleared by the cell (fail-closed).
- **Failure handling:** missing ACK → manager UNKNOWN; PLC fault keeps model STOPPED.
- **Lifecycle observations:** `plc_snapshot_timestamp` progression; `plc_data_available`.
- **Safety responsibilities:** none; executes manager commands; never a safety authority.
- **Dependencies:** `plc_model.h`, `cell_plc.h`, `prt_proto.h`, `prt_rt.h`.

### 2.5 `telemetry_bridge`
- **Initialization:** owns `prt_telemetry`; poll loop + TCP/JSON server (port 7777).
- **Shutdown:** closes listener; producers' notification pulses fail (log once); rings drop oldest.
- **Communication partners:** receives notification pulses from producers; serves cockpit over TCP/JSON.
- **Data ownership:** read-only distribution; never writes to producer rings.
- **Failure handling:** bridge failure must not affect protective decisions/actuator commands.
- **Lifecycle observations:** sends `LOG_COLLECTION`/`COLLECTION_INCOMPLETE` (host-side); not live unless target connected.
- **Safety responsibilities:** none (observer-only).
- **Dependencies:** `prt_proto.h`, `getifaddrs`/`-lsocket`.

## 3. Cross-process data-flow

```
sensor_sim ──heartbeat──► rt_controller ──PROTECT/CLEAR──► safe_state_manager ──SAFE_STOP/RESUME──► virtual_cell
                                                                 │ ◄──────────────ACK──────────────┘
                                                                 └──► telemetry_bridge ──TCP/JSON──► Godot
```

## 4. Ownership summary (see `SAFETY_STATE_OWNERSHIP.md`)

| Item | Owner |
|---|---|
| Heartbeat channel `prt_ctl` | `rt_controller` |
| Protective channel `prt_safe` | `safe_state_manager` |
| ACK channel `prt_ack` | `safe_state_manager` |
| Cell command channel `prt_cell` | `virtual_cell` |
| Telemetry channel `prt_telemetry` | `telemetry_bridge` |
| Safe-state authority | `safe_state_manager` |
| Recovery authorization | `safe_state_manager` (sole decision) + operator request (intent) |
