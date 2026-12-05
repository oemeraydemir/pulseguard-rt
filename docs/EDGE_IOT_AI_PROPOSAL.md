# Edge/IoT mapping, AI diagnostics proposal, cockpit dependencies

Status of this document: **PROPOSED / analysis only.** Nothing here is implemented. No protocol, IPC, `prt_proto.h` or telemetry-JSON change was made. All devices in this repository are **simulated/virtual** (QNX processes in a VirtualBox guest); no real hardware or MQTT connectivity exists.

## 1. What the current telemetry can honestly express

Current bridge JSON (`src/telemetry_bridge.c`, TCP 7777, one object per line): `timestamp`, `stale`, `protective_state`, `fault_active`, `active_fault_seq`, `highest_fault_seq`, `condition_cleared`, `actuator_result`, `pending_cmd`, `pending_cmd_seq`, `plc_data_available`, `plc_state`, `completed_cycles`, `current_cycle`, `plc_snapshot_timestamp`.

| IoT/edge concept | Available today? | Source / limitation |
|---|---|---|
| Device identity | partly, **implicit** | Only two logical endpoints exist: manager (`prt_safe`) and cell (`prt_cell`). No identity field; cockpit would hard-code names |
| Process availability | yes (2 of 5 processes) | manager: `stale`; cell: `plc_data_available`. `sensor_sim`, `rt_controller` availability is **not** observable by the bridge |
| Heartbeat / last-seen | **no** (device level) | heartbeat seq/status/value flow `sensor_sim → rt_controller` only. Cockpit can record its own *receive time* per line (a link-freshness fact, not a device last-seen) |
| Measurement timestamp | partly | `timestamp` = manager uptime-based ms at poll; `plc_snapshot_timestamp` = cell CLOCK_MONOTONIC ms. Different clocks/origins — not comparable to each other |
| Sequence number | fault seq only | no per-sample sequence in telemetry |
| Data validity / stale | yes | `stale`, `plc_data_available` (nulls when unavailable) |
| Connection / reconnection | yes (client side) | cockpit TCP state; bridge stale→fresh transitions |
| Fault / recovery events | derivable | edges of `fault_active`, `active_fault_seq`, `protective_state`, `actuator_result` give an event timeline |
| Sensor reading | **no** | not forwarded by the bridge |
| Manager `last_reason` (MISSED_HB vs OOB), `uptime_ms` | exist in `prt_state_snapshot_t`, **not exported** | additive JSON fields would expose them |

### Adapter boundary (design, not implemented)
A cockpit-side `DeviceHealth` derivation takes `(parsed snapshot, local receive time)` and returns `[{id, kind:"virtual_process", availability, data_valid, last_update_local_ms, source_clock}]`. A future real device/MQTT source would implement the same *input* interface outside the protective core (a separate observer process like `telemetry_bridge`, read-only). I did **not** write this GDScript: Godot is not available in this environment, so it could not be run, and unrunnable UI code would be unverified. No panel was changed; no screenshots exist.

## 2. Smallest schema change proposed (STOP — needs approval)
Additive, optional keys (older clients ignore them; Godot `BridgeSnapshot.parse_line` already tolerates absent PLC keys, so keep them optional there too):

1. `last_reason` (`"MISSED_HEARTBEAT"|"OUT_OF_BOUNDS"|null`) and `manager_uptime_ms` — already in the manager snapshot, bridge just omits them. Needed for fault explanations and uptime/restart detection.
2. `plc_fault_mask` (uint, from the cell) — the model's fault latch uses 6 bits, so the existing `reserved` byte of `prt_cell_snapshot_t` could carry it without changing the struct size. That still redefines a wire field, so it is an architecture decision and is **not** done here.
3. `source_seq` (bridge poll counter) for gap/duplicate detection.
Backward compatibility: all additive; no change to pulse values or command/ACK. Sensor value/heartbeat export would need a new observer query on `rt_controller` — larger change, not proposed now.

## 3. AI/ML diagnostics: current state and proposal

**Inspection result:** no ML model, provider, inference code or training data exists in the repository (searched C/H/GD/SH/MD/YML). `docs/IMPLEMENTATION_STATUS.md` lists the AI assistant as PROPOSED/not started. I therefore implemented **nothing** and added no fake AI.

### Proposal (isolated, offline, read-only)
* Placement: separate host process/script consuming the bridge JSON stream (or a recorded `.jsonl`); **no** connection to `prt_safe`/`prt_cell`, no command channel, output only to a file / the cockpit as text. Failure of the analyzer cannot affect the protective path.
* Stage 0 (labelled **rule-based**, not ML): deterministic event narrator that turns edges (fault seq change, state transition, actuator result, stale flips) into a timeline with evidence (timestamp, sequence, field values) and *hypotheses* ("OOB reason — check sensor range"), always with "not a confirmed root cause".
* Stage 1 (genuine ML, only after approval): unsupervised anomaly detection on windowed features from telemetry (e.g. state-dwell durations, inter-snapshot gaps, stale-flip rate, fault inter-arrival). Candidate: isolation forest or one-class model trained on **normal** runs only; output = anomaly score + top contributing features, shown as uncertainty, never as a decision.
* Data required: recorded normal runs plus labelled fault runs produced with the *existing* fault injection (`sensor_sim` dropout/OOB, `virtual_cell -d`). No recorded normal-run dataset is shipped in this repository; the deterministic `godot/fixtures/pipeline_fixture.jsonl` is SIMULATION data, not a training set. Today's data is too small and its sensor value is not exported, so the sensor-value dimension is unavailable.
* Evaluation plan: hold out whole runs (not windows); report false-positive rate per hour of normal operation, detection rate and latency per injected fault type, and calibration of scores; compare against the Stage 0 rules as baseline; fixed random seeds and stored feature definitions. Success criteria must be agreed before training.
* Hard limits (unchanged from the brief): never sends SAFE_STOP/RESET/RESUME/actuator commands, never changes manager state, never authorises recovery, never states the cell is safe. No external API, cloud call or telemetry upload without explicit approval.

## 4. Cockpit dependencies (no panel built)
| Panel | Data available now | Blocked on |
|---|---|---|
| PLC I/O Monitor | `plc_state` only; model `out`/`in` images are **not exported** | schema change (new snapshot fields) |
| Device Health | manager/cell availability, link freshness | identity/heartbeat need §2 |
| Fault Timeline | derivable from existing fields (cockpit already has a timeline widget) | `last_reason` for explanations |
| Diagnostic Explanation | none (no analyzer) | §3 Stage 0/1 |
| Protective State & Recovery | existing | — |

Human visual acceptance of any future panel requires real screenshots; headless tests alone do not count.
