# ARCHITECTURE — PulseGuard RT Integrated Architecture

Status: integrated architecture of PULSEGUARD RT. Components are labeled `EXISTING`/`IMPLEMENTED` (source present in the repository) or `PROPOSED`/`NOT_CONFIGURED` (designed or not implemented). Where a component exists in source but was not executed in a given environment, the label is qualified with "runtime NOT VERIFIED IN THIS SESSION". Nothing here implies a capability that lacks source or platform evidence.

Reference for interface details: `docs/INTERFACE_CONTRACTS.md` (the authoritative wire-level contract). Decisions rationale: `docs/DECISIONS.md`. Current implementation reality: `docs/IMPLEMENTATION_STATUS.md`.

---

## 1. Component responsibilities

### 1.1 `sensor_sim` — `EXISTING`
- Emits sensor heartbeat pulses with a sequence number, status, and value.
- Provides deterministic fault injection: sensor dropout (`-f`), out-of-bounds value (`-o`), recovery (`-r`), duration (`-d`).
- Simulates sensor communication loss by stopping heartbeat emission.
- Never clears a QNX fault latch by itself.

### 1.2 `rt_controller` — `EXISTING`
- Independent fault detection (watchdog for missed heartbeats; out-of-bounds value check).
- Two-threaded: a bounded receiver thread refreshes `last_live_ms`; the main absolute-periodic loop takes a locked snapshot and runs the watchdog.
- Sends PROTECT/CLEAR notifications to `safe_state_manager`.
- Maintains its own local fault latch (does not depend on the manager or on the host).

### 1.3 `safe_state_manager` — `EXISTING` (extended in Sprint 2)
- Protective state authority: owns the latched safe-state machine (`NORMAL` / `SAFE_STATE_ACTIVE` / `RESET_REJECTED`).
- Validates fault sequences (monotonic high-water mark; rejects stale/duplicate PROTECTs; persists across RESET within a manager lifetime).
- Issues `SAFE_STOP` / `RESUME` commands to the actuator layer (Sprint 2 command output).
- Records the actuator acknowledgement as an **observation**.
- Performs controlled recovery only when the condition is cleared and an authorized request is accepted.
- **No dependency on Godot, AI, or telemetry availability.** Safe-state activation never depends on them.

### 1.4 `virtual_cell` — `IMPLEMENTED` (simulated; runtime NOT VERIFIED IN THIS SESSION)
- Virtual PLC production sequence (normal pick-and-place cycle).
- Virtual robot/conveyor state model.
- Actuator command receiver (accepts `SAFE_STOP`/`RESUME` from `safe_state_manager`).
- Simulated actuator state machine (evaluation of simulated zero motion; see `INTERFACE_CONTRACTS.md` §4).
- Optional telemetry publisher thread (Sprint 2): may write **only** to the `virtual_cell` producer's own ring slot (never another producer's ring), must never block the actuator command receiver, and follows §5/§5.1 ring initialization and unavailable-bridge behavior. If these constraints cannot be guaranteed, this thread is marked **deferred** rather than ready.

**Important isolation caveat:** combining PLC and actuator simulation in **one process** provides **thread-level separation only — it does not provide process-level isolation**. A crash or deadlock in `virtual_cell` may prevent both production sequencing and actuator command handling. In that situation, the actuator state must be reported as `ACTUATOR_STATE_UNKNOWN`; the manager's protective latch remains independent.

### 1.5 `telemetry_bridge` — `IMPLEMENTED` (observer-only; runtime NOT VERIFIED IN THIS SESSION)
- Read-only event distribution: collects events from producers and forwards them to the cockpit.
- Telemetry collection (shared-memory event rings + notification pulses; see `INTERFACE_CONTRACTS.md` §5).
- TCP/JSON communication with the cockpit.
- Failure isolation: bridge failure must not affect protective decisions or actuator commands.
- **No authority over protective decisions.**

**Channel ownership fact:** `name_open()` returns a **connection** (send-side) used to send to a channel; it does **not** grant permission to *receive* pulses from another process's channel. Only the process that creates/owns a channel can receive on it. The event-forwarding design (producer rings + bridge-owned `prt_telemetry` channel) respects this (see `INTERFACE_CONTRACTS.md`).

### 1.6 Godot Virtual Cockpit — `IMPLEMENTED` (observer/operator interface; runtime NOT VERIFIED IN THIS SESSION)
- 3D robotic cell visualization.
- PLC production status.
- Sensor and fault status.
- QNX protective state.
- Actuator command/acknowledgement status.
- Event timeline.
- Operator recovery request interface.

Godot is an **observer/operator interface, not a safety controller**.

### 1.7 Optional AI assistant — `IMPLEMENTED` (offline advisory; provider NOT_CONFIGURED)
- Explains events, summarizes fault timelines, suggests diagnostic checks.
- No protective decisions, no automatic latch clearing, no direct actuator control.

---

## 2. Process topology

```
                    HOST (observer / operator — NOT safety)
   ┌───────────────────────────────────────────────────────┐
   │  Godot Virtual Cockpit (IMPLEMENTED)                    │
   │  3D cell · status · timeline · connection · recovery  │
   └──────────────▲──────────────────────────┬─────────────┘
                  │ TCP/JSON (telemetry)      │ TCP control (op recovery request)
   QNX guest      │                          │
   ┌──────────────┴─────────────┐   ┌─────────┴───────────────┐
   │  telemetry_bridge (IMPLEMENTED)   │◄──┤ producer rings + notif. │
   │  owns prt_telemetry        │   │ pulses (PROPOSED)       │
   └──────┬─────────────────────┘   └─────────┬───────────────┘
          │ (reads rings)                    │
          ▼                                   ▼
   ┌───────────────────────────────┐   ┌───────────────────────────────┐
   │  virtual_cell (IMPLEMENTED)       │   │  safe_state_manager (EXIST)   │
   │  Virtual PLC + actuator exec  │◄──┤  PROTECT/CLEAR in (from ctl)  │
   │  threads: PLC loop, actuator  │   │  SAFE_STOP/RESUME -> cell     │
   │  cmd receiver, ack sender     │──►│  ACK channel prt_ack (owner)  │
   └──────────────┬────────────────┘   └──────────────▲────────────────┘
                  │                                  │
                  ▼                                  │
   ┌───────────────────────────────┐                 │
   │  rt_controller (EXIST)        │◄─ heartbeat p.  │
   │  watchdog / fault detection    │──── PROTECT────┘
   │  owns prt_ctl                  │──── CLEAR──────┘
   └──────────────┬────────────────┘
                  │ heartbeat pulses
                  ▼
   ┌───────────────────────────────┐
   │  sensor_sim (EXIST)           │  sensor samples + deterministic fault injection
   └───────────────────────────────┘
```

Arrow direction = data/event flow. `safe_state_manager` owns `prt_safe` (receives PROTECT/CLEAR) and `prt_ack` (receives actuator ACKs). `virtual_cell` owns `prt_cell` (receives SAFE_STOP/RESUME). `telemetry_bridge` owns `prt_telemetry` (receives notification pulses).

## 3. Thread topology

| Component | Threads (proposed where noted) | Notes |
|---|---|---|
| `sensor_sim` | 1 main periodic loop | absolute clock, `TIMER_ABSTIME` |
| `rt_controller` | 2: receiver + watchdog main | bounded `MsgReceive`; locked snapshot |
| `safe_state_manager` | 1 receiver thread (handles commands and queries) + control/signal context | current source has a single receive loop on `prt_safe` that also answers read-only state queries |
| `virtual_cell` (IMPLEMENTED) | ≥2: **PLC production loop** + **actuator/query receiver** | separate periods/priorities; shared world state copied under lock. Thread-level separation only — not process isolation |
| `telemetry_bridge` (IMPLEMENTED) | poll loop + TCP/JSON server | owns client connection handling; must never block producers |
| Godot (IMPLEMENTED) | host app (not QNX) | renders rings; TCP client |

## 4. Component ownership

| Item | Owner |
|---|---|
| Heartbeat channel `prt_ctl` | `rt_controller` (receives) |
| Protective channel `prt_safe` | `safe_state_manager` (receives PROTECT/CLEAR) |
| ACK channel `prt_ack` | `safe_state_manager` (receives ACKs; `virtual_cell` connects as sender) |
| Cell command channel `prt_cell` | `virtual_cell` (receives SAFE_STOP/RESUME) |
| Telemetry channel `prt_telemetry` | `telemetry_bridge` (receives notification pulses) |
| Shared-memory event rings | per-producer slots/regions (producer-owned write side; bridge reads). `virtual_cell`'s publisher writes only its own ring |
| Normal production authority | Virtual PLC (inside `virtual_cell`) |
| Safe-state authority | `safe_state_manager` only |
| Recovery authorization | `safe_state_manager` (sole decision) + operator request (intent) |

## 5. Trust boundaries

- **Safety boundary:** `sensor_sim` → `rt_controller` → `safe_state_manager`. Nothing outside this chain influences the protective decision or the protective latch.
- **Observer boundary:** `telemetry_bridge` + Godot are always read-only observers w.r.t. safety. They may *request* recovery (operator intent) but never decide it.
- **Simulation boundary:** `virtual_cell` executes commands from the safety boundary; it is not a safety authority. `SAFE_STOPPED` evidence comes from the simulated actuator's ACK (`zero_motion_flag`), evaluated by `safe_state_manager` directly and independently of telemetry; telemetry is display-only.
- **Policy/diagnostic boundary:** any future `policy_gate`/AI/diagnostic component is isolated; failure must not compromise the protective path.

## 6. Data-flow overview

1. `sensor_sim` → heartbeat pulses → `rt_controller`.
2. `rt_controller` → PROTECT/CLEAR pulses → `safe_state_manager`.
3. `safe_state_manager` → `SAFE_STOP`/`RESUME` pulses → `virtual_cell` (command channel `prt_cell`).
4. `virtual_cell` → ACK pulses → `safe_state_manager` (ACK channel `prt_ack`).
5. Producers (`sensor_sim`(? optional), `rt_controller`, `safe_state_manager`, `virtual_cell`) → event rings + notification pulses → `telemetry_bridge` → TCP/JSON → Godot. `safe_state_manager` publishes its state and actuator-ACK observations into its own ring; the bridge never receives on `prt_ack` (manager-owned alone).
6. Operator → recovery request → Godot → `telemetry_bridge` control socket → `safe_state_manager` (typed recovery request; manager returns verdict).

## 7. Required non-functional properties

- Protective core independent of Godot/AI/telemetry/host.
- No telemetry operation blocks a protective loop.
- Missing bridge/controller crash does not compromise the protective path.
- Sensor/IPC loss and cockpit/host-UI loss are distinct failure categories.
- A safe-state command and proof that the simulated actuator is stopped are distinct; `SAFE_STOPPED` evidence comes from the ACK (`zero_motion_flag`), not from telemetry (see `INTERFACE_CONTRACTS.md` §4).

## 8. Existing vs proposed (quick map)

| Component | Label |
|---|---|
| `sensor_sim`, `rt_controller`, `safe_state_manager` | EXISTING |
| `safe_state_manager` cell-command/ACK interface | IMPLEMENTED (see §1.3; ACK acknowledgment path exists) |
| `virtual_cell` | IMPLEMENTED (simulated) |
| `telemetry_bridge` | IMPLEMENTED (observer-only) |
| Godot Virtual Cockpit | IMPLEMENTED (observer/operator) |
| Optional AI assistant | IMPLEMENTED (offline advisory; provider NOT_CONFIGURED) |
| QNX Hypervisor | NOT_CONFIGURED (architecture preview) |
| Industrial integrations (OPC UA/MQTT/MES/WMS/ERP/SCADA/Historian/Modbus) | NOT_IMPLEMENTED |
