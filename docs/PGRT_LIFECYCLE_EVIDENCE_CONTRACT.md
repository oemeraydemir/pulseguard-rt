# PGRT_LIFECYCLE_EVIDENCE_CONTRACT — PulseGuard RT pgrt data-flow specification

Status: authoritative pgrt evidence data-flow contract (2026-11-21). It specifies the full pipeline from guest lifecycle observations to Cockpit presentation. This is a specification; it does not claim runtime completion beyond what evidence supports.

---

## 1. Data-flow chain

```
Guest lifecycle observations
   → Host collection (qnx_deploy_run.sh → collection.json)
   → JSONL parsing (lifecycle_bundle.py)
   → Event mapping (schema v2)
   → pgrt schema (schema.py)
   → Bundle (manifest, events/events.jsonl, raw/, SHA256SUMS)
   → Verification (pulseguard.py verify)
   → Evidence Explorer (godot/evidence)
   → Cockpit (godot)
```

## 2. Event contracts

- **Event types include:** `LOG_COLLECTION`, `COLLECTION_INCOMPLETE` (plus OBSERVED_TYPES per `schema.py`).
- **Host-clock events:** captured at adapter import time (`now_ns()`); host wall-clock UTC carried as `host_import_wall_utc`. These are host-side observations only and never imply readiness or safety.
- **Guest lifecycle observations:** appended to `lifecycle.observations.jsonl` by the guest harness; timestamped by guest clock helper. They are lifecycle facts only.

## 3. Required fields (event)

- `t_mono_ns` integer (validated by `validate_event`).
- `event_type`, `source.component`, `payload`.
- `timestamp` (manager-uptime-based ms at poll), `plc_snapshot_timestamp` (cell monotonic ms) — different origins; not directly comparable.

## 4. Session identity

- `run_id` identifies the collection run (e.g. `run_20261121T183042Z_nogit_qnx-qemu`).
- `epoch_id` is producer/system execution epoch; defined at process startup; reset on re-attach; not carried in pulse payloads.

## 5. Process identity

- Per-process logs are copied byte-for-byte into `raw/`; `collection.json` records per-process collected/lines/sha256.
- `rt_controller`/`sensor_sim` are **not** observable by the bridge (no observer path); `device_health.gd` marks them UNKNOWN.

## 6. Clock domains

- **Guest:** monotonic clock helper timestamps.
- **Host adapter/import:** `now_ns()` at import time; separate host wall-clock UTC.
- Cross-domain latency is not computed (never compare host and target clocks).

## 7. Observation provenance

- Adapter/import timestamp = import time, not collection time.
- `VERIFIED` = bundle integrity only (manifest/hash), not scenario outcome or safety.
- Lifecycle observations are **never** converted into inferred safety events.

## 8. Collection completeness

- Complete/partial/missing reported by the deploy wrapper; incomplete ⇒ `COLLECTION_INCOMPLETE`.
- A non-zero guest exit or incomplete collection is reported incomplete, never a successful run.

## 9. Hash validation

- Adapter recomputes SHA-256 / byte size / line count from actual files and compares with `collection.json`.
- Missing/unreadable/malformed/mismatch kept distinguishable.
- `host_guest_hash_match` semantics: **MATCH** = accepted; **MISMATCH or incomplete hash ⇒ evidence FAIL/INCOMPLETE** (not an acceptance success).
- `binary_hashes` empty in synthetic bundle; `host_guest_hash_match` empty.

## 10. Probe-to-run binding

- QNX_TARGET tier requires a `probe` dict with tier + `uname` containing "QNX" (`evidence.py`).
- Verifier checks existence/tier/uname only; it does **not** independently bind probe to run/session ⇒ association is **UNVERIFIED**.
- Synthetic fixture QNX_TARGET ≠ real QNX identity.

## 11. Synthetic vs real evidence

- **Synthetic:** host-side fixture run (`run_20261121T183042Z_nogit_qnx-qemu` summary: tier BLOCKED, synthetic true, lifecycle_5proc BLOCKED, latency NOT MEASURED, totals PASS 0).
- **Real:** historical Stage A (2026-11-15) live QNX guest run (G1–G4); distinct from 2026-11-21 deliverables (which are BLOCKED/NOT RUN).

## 12. Failure classification

- `BLOCKED`: no authorized/verified QNX target; host-side collection only (e.g. limits `sensor_sim`, `telemetry_bridge`).
- `FAIL`/`INCOMPLETE`: hash mismatch or partial collection.
- `NOT MEASURED`: latency/measurement data absent.
- `UNVERIFIED`: probe-to-run binding not established.
