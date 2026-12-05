# SIMULATION_AND_DIGITAL_TWIN_BOUNDARY — PulseGuard RT simulation & digital-twin boundary

Status: authoritative simulation/digital-twin boundary (2026-11-21). It separates simulated entities, state transitions, simulation time, replay, telemetry inputs, and physical synchronization requirements. It does not claim validated physical digital-twin fidelity.

---

## 1. Simulated entities

- **Virtual robotic cell** (`virtual_cell`): pick-and-place sequence; virtual robot/conveyor state model; simulated actuator.
- **Virtual PLC** (`src/plc_model.h` + `cell_plc.h`): normal production sequence.
- **Sensors** (`sensor_sim`): heartbeat + deterministic fault injection (dropout/out-of-bounds/recovery).
- **Fault/e-stop/gripper/part/gate/cycle** model-internal faults (covered by host tests; not reachable at runtime without fault injection enabled).

## 2. State transitions

- PLC cycle: IDLE→APPROACH→…→RETURN→APPROACH; `cycle` increments; `loop_skips_idle`/`idle_dwell_ms` knobs preserve prior observable behavior.
- Protective: NORMAL → SAFE_STATE_ACTIVE → RESET_REJECTED/SAFE_STOPPED → RESUME (see `SAFETY_STATE_OWNERSHIP.md`).

## 3. Simulation time

- `virtual_cell` scan uses nominal period as `dt` (not measured); after scheduling stall runs "slower than wall-clock" (no spurious interlock timeouts).
- Guest monotonic clock for lifecycle observations (`prt_rt_clock`); host adapter/import time separate.

## 4. Replay behavior

- FIXTURE / REPLAY source labels reuse offline traces; no live claim.
- Evidence bundle replay (`replay-last` target) reads an earlier bundle and executes nothing (BLOCKED until `source_bundle` set).

## 5. Telemetry inputs

- Cockpit uses bridge JSON; FIXTURE vs LIVE distinguishing; absent channels NOT_AVAILABLE.
- `plc_fault_mask` proposed (not implemented) would expose model fault latch on the wire.

## 6. Missing and stale observations

- STALE/DISCONNECTED/UNKNOWN handled per `device_health.gd`; no health inferred from absence.

## 7. Physical synchronization requirements

- A physical digital twin would require real I/O mapping, synchronized clocks, and outcome evidence — none present. `HW`-dependent (D6).

## 8. Simulation vs real-world provenance

- Everything in this product is **simulated/virtual**. Zero-motion evidence is software-simulated via ACK `zero_motion_flag` — **not an independent physical measurement**.
- QNX host processes are real processes, but the plant/actuator is simulated.
- The digital-twin/simulation model is not a validated physical twin; no fidelity claim.

## 9. Acceptance

- Simulation/digital-twin documentation labels all simulated entities and does not imply physical fidelity.
- Display-only visual vs physical robot/HIL separation maintained (`HIL_ROBOT_CONDITIONAL_WORKSTREAM.md`).
