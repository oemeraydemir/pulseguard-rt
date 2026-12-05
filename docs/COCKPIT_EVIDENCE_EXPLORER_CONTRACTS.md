# COCKPIT_EVIDENCE_EXPLORER_CONTRACTS — PulseGuard RT Cockpit & Evidence Explorer contracts

Status: authoritative cockpit/evidence-contract document (2026-11-21). It records read-only boundaries, page responsibilities, data contracts, evidence classification, and empty/error states. The Cockpit is an observer/operator interface — not a control authority.

---

## 1. Read-only boundary

- `godot/cockpit/cockpit_shell.gd` + pages are **observer/operator** only. No PLC/robot/AMR command authority; no safety state changes.
- Recovery is an operator *request* (intent) relayed via the bridge; the manager is the sole decision authority.

## 2. Page responsibilities

| Page / module | Responsibility |
|---|---|
| `cockpit_shell.gd` | overall shell, navigation (12 pages) |
| `overview_four_arm.gd` | 4-zone sort-cell display (display-only) |
| Evidence Explorer (`godot/evidence/**`) | list/read/inspect evidence bundles (v1 + v2) |
| Scenarios (`scenario_catalog.gd`, `scenarios_page.gd`) | scenario catalog/context presentation |

## 3. Data contracts (bridge snapshot)

- One JSON object per line from `telemetry_bridge` (TCP 7777); parsed by `BridgeSnapshot.parse_line`.
- Fields: `timestamp`, `stale`, `protective_state`, `fault_active`, `active_fault_seq`, `highest_fault_seq`, `condition_cleared`, `actuator_result`, `pending_cmd`, `pending_cmd_seq`, `plc_data_available`, `plc_state`, `completed_cycles`, `current_cycle`, `plc_snapshot_timestamp`.

## 4. Evidence classifications

- Evidence labels (strict, per `IMPLEMENTATION_STATUS.md`): IMPLEMENTED / EXECUTION-TESTED / VERIFIED-BY-DOCUMENTATION / PROPOSED / UNVERIFIED / BLOCKED.
- `VERIFIED` = bundle integrity only (manifest/hash), not scenario outcome or safety.
- Host/synthetic vs real runtime are never conflated.

## 5. Empty and error states

- Missing source field ⇒ NOT EXPOSED / NOT AVAILABLE / UNKNOWN (never 0).
- Evidence not found / invalid format ⇒ listed as INVALID (not silently dropped).
- No data ⇒ UNKNOWN state; no health inferred.

## 6. Bundle inspection behavior

- `evidence_reader.gd` maps v2 bundles to pg-evidence-1 display shape (`normalize_v2`).
- `evidence_index.gd` lists runs, loads summaries, loads events, renders measurements, routes verify (`pulseguard.py verify <run> --json`).
- Raw pgrt bundles are never rewritten/duplicated; cockpit only reads them.

## 7. Timeline semantics

- Events mapped to timeline rows from `events/events.jsonl` (v2) or root `events.jsonl` (v1): `event_type`, `source.component`, `t_mono_ns`, `payload`.
- Measurements rendered from v2 `measurements` array.

## 8. Fixture and replay behavior

- FIXTURE / REPLAY sources are labeled and never presented as live.
- Offline C-model fixture preserves package ownership, sensor source/status/sequence/freshness, decision reason.

## 9. Historical and synthetic evidence presentation

- Historical (Stage A 2026-11-15) vs synthetic (run_20261121T183042Z_nogit_qnx-qemu, tier BLOCKED) distinguished; never presented as current/live.

## 10. Headless host tests (recorded)

- `headless_evidence_view_test` 12, `headless_evidence_explorer_test` 42, `headless_evidence_bridge_v2_test` 23, `headless_shell_test` 26, `headless_overview_four_arm_test` 29, component library 190, dispatch contract 57 — PASS (host only; not QNX runtime).

## 11. Acceptance

- Cockpit/Explorer read-only contract maintained; evidence axes preserved; no control authority implied.
