# Evidence bridge: Godot cockpit reads pgrt schema v2 bundles (2026-11-21)

## Problem
Two independent evidence systems existed:
- **pgrt** (`tool/pulseguard.py`, `tool/pgrt/*`) writes **schema v2** bundles
  (`summary.json` with `schema_version:2`, `tier`, `events/events.jsonl`, `SHA256SUMS.txt`).
- **Godot cockpit** (`godot/evidence/*`) read only **pg-evidence-1** summaries
  (from `tool/pg_evidence_run.py`, folders `PGEV_*`).

The cockpit therefore could not list or read pgrt v2 bundles. Goal: one common evidence
ecosystem, with the cockpit able to read both — preserving pg-evidence-1 behaviour.

## Bridge design (adapter in the cockpit, raw evidence untouched)
A **normalisation layer** inside the Godot reader maps schema-v2 summaries into the same display
shape pg-evidence-1 uses, so the existing UI works unchanged. The raw pgrt bundles are never
rewritten or duplicated; the cockpit only reads them.

`godot/evidence/evidence_reader.gd`
- `KNOWN_KINDS` adds the v2 tier tokens (`HOST_MODEL`, `QNX_TARGET`, `REPLAY`, `BLOCKED`).
- `normalize_v2(s)` maps a v2 summary to the pg-evidence-1 display dict:
  tier → source/know label; `totals.scenarios` → counts; scenarios (classification/variant) →
  overall/host/qnx status; `git` → commit/dirty; `binary_hashes` → short hash list;
  `latency.qnx_latency_jitter` / `safe_stop_to_ack` → jitter / command→ACK;
  `host_guest_hash_match` → MATCH/MISMATCH/NOT VERIFIED.
- `parse_summary()` routes `schema_version:2` to `normalize_v2`; pg-evidence-1 unchanged.

`godot/evidence/evidence_index.gd`
- `RUN_RE` now also accepts `run_*` folders (incl. `host-model` / `qnx-qemu` suffixes).
- `list_runs()` recognises v2 bundles and fills the row (tier, counts, result, scenario count,
  hash, date) — verified v2 bundles list as OK, unknown/legacy formats still list as INVALID.
- `load_summary()` returns the normalised v2 shape.
- `load_events()` reads `events/events.jsonl` (v2) or root `events.jsonl` (v1) and maps
  `event_type`/`source.component`/`t_mono_ns`/`payload` into the timeline rows.
- `measurement_lines()` renders the v2 `measurements` array (wake-up latency / stats / caveat).
- `verify()` routes v2 bundles to `tool/pulseguard.py verify <run> --json` and maps
  VERIFIED / PARTIAL·NO_MANIFEST → VERIFIED_PARTIAL / HASH_MISMATCH·INVALID → FAILED.
- `_file_kind()` classifies `logs/` and `events/`.

Honesty preserved: no data is invented; anything a v2 bundle lacks stays
NOT AVAILABLE / NOT MEASURED / NOT OBSERVED / BLOCKED.

## Tests
- `godot/tests/headless_evidence_bridge_v2_test.gd` (new, 23 checks): synthetic v2 bundle +
  real pgrt host-model bundle — lists, loads, scenarios, timeline, measurements, verify routing.
- Regression: `headless_evidence_view_test` (12), `headless_evidence_explorer_test` (42),
  `headless_shell_test` (26), `headless_overview_four_arm_test` (29),
  `headless_component_library_test` (190), `headless_pipeline3_schema_test` (26),
  `headless_sorting_model_test`, `headless_ai_test` (22), `headless_dispatch_contract_test`
  (57) — all PASS.
