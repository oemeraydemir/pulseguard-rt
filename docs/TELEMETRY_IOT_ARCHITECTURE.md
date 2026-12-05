# TELEMETRY_IOT_ARCHITECTURE — PulseGuard RT telemetry and IoT/edge architecture

Status: authoritative telemetry/IoT contract (2026-11-21). It distinguishes **configured channels** from **live connected devices**. Detailed source-level facts are in `EDGE_IOT_AI_PROPOSAL.md`, `device_health.gd`, and `device_adapter.gd`; this document consolidates the architecture view.

---

## 1. Telemetry bridge (observer-only)

- `telemetry_bridge` owns `prt_telemetry`, reads producer event rings, forwards over TCP/JSON (port 7777) to the cockpit. It has **no authority over protective decisions**.
- Failure isolation: bridge failure must not affect protective decisions or actuator commands.
- Bind: `discover_hostonly_ip`/getifaddrs; `INADDR_ANY` only with `-a 0.0.0.0`. **No active listener/connection evidence** exists ⇒ configured-not-live.

## 2. Telemetry channels

| Channel / field | Meaning |
|---|---|
| `stale` | manager unreachable flag |
| `protective_state` | manager safety state |
| `fault_active` / `active_fault_seq` / `highest_fault_seq` | fault sequence state |
| `condition_cleared` | guard observation |
| `actuator_result` / `pending_cmd` / `pending_cmd_seq` | ACK/command display |
| `plc_data_available` / `plc_state` / `completed_cycles` / `current_cycle` / `plc_snapshot_timestamp` | cell/PLC status |

Proposed additive schema (STOP — needs approval, not implemented): `last_reason`, `manager_uptime_ms`, `plc_fault_mask`, `source_seq`.

## 3. Device identity

- Only two logical endpoints exist: manager (`prt_safe`) and cell (`prt_cell`). No identity field; cockpit hard-codes names.
- `sensor_sim` and `rt_controller` are **not** observable by the bridge (`device_health.gd` marks them UNKNOWN).
- IoT/edge `<CHANNELS` in `device_adapter.gd` (photoeye, dimension sensor, load cell, temperature, vibration, humidity, light curtain, air quality, energy meter) are declared with `NOT_CONFIGURED` backend — no synthetic readings.

## 4. Message framing

- One JSON object per line (TCP 7777); parsed by `BridgeSnapshot.parse_line` (tolerates absent PLC keys).

## 5. Data validation

- `device_health.gd` derives health only from delivered telemetry + local receive time; ONLINE/STALE/DISCONNECTED/UNKNOWN never conflated.
- Provenance from cockpit active source label + observer path (LIVE/FIXTURE/UNKNOWN), never inferred from a value.

## 6. Connection states

| State | Meaning |
|---|---|
| ONLINE | recent data + progression observed |
| STALE | data exists but old / not progressing / flagged stale (link_stale 1500 ms) |
| DISCONNECTED | producing endpoint known unreachable (link_disconnect 2000 ms) |
| UNKNOWN | cannot be determined (no data or observing path down) |

## 7. Stale-data behavior

- `link_stale_ms=1000` ms (contract) / 1500 ms (device_health) → STALE; `link_disconnect_ms=2000` ms → DISCONNECTED.
- `manager_uptime_ms` not advancing ⇒ STALE; regression ⇒ restart observed.
- PLC snapshot timestamp frozen ⇒ STALE.

## 8. Reconnection behavior

- On reconnect, progress baselines reset (`_mgr_uptime`/`_plc_ts` = -1); link state re-derived.
- Bridge re-syncs from per-producer high-water mark (contract §5).

## 9. Device health

- Only `telemetry_link`, `safe_state_manager`, `virtual_cell` are observable; `rt_controller`/`sensor_sim` are always UNKNOWN (no observer path).
- Health is a LABEL for display, not authentication.

## 10. Network binding restrictions

- Host-only network; `-a 0.0.0.0` required for `INADDR_ANY`; no external network ops in this workstream.

## 11. Cockpit integration

- Cockpit is read-only observer/operator interface; no PLC/robot/AMR commands.
- `EVIDENCE_BRIDGE_PGRT_V2_20261121.md` documents v2 bundle reading; headless tests validate host-side integration.
