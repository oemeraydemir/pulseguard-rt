# IMPLEMENTATION_HANDOFF — PulseGuard RT handoff to the separate coding agent

Status: actionable handoff package (2026-11-21). This prepares the separate coding agent to begin with clear, non-ambiguous engineering tasks. It is documentation only; no source changes are made here. Each task is small, independent, and carries focused acceptance criteria.

Prioritization (dependency order) and owner-approval gates are explicit. All runtime acceptance requires owner decision D1 (authorized target) to be satisfied; hardware tasks require D6.

---

## 0. Ground rules for the coding agent

- Read `docs/EVIDENCE_LABELS.md`, `ARCHITECTURE.md`, `INTERFACE_CONTRACTS.md`, `SAFETY_STATE_OWNERSHIP.md`, `DECISION13_COMPATIBILITY_REVIEW.md` before editing.
- Do not alter `authorized_isolated` or PACKAGE_SHA256.txt.
- Do not run builds/tests/VM/SSH unless explicitly authorized in the task.
- Every claim carries an evidence label (see `IMPLEMENTATION_STATUS.md`).

## 1. P1 — Safety and protocol contracts (Decision 13)

**Scope:** implement the corrected pulse encodings exactly as specified in `INTERFACE_CONTRACTS.md` §9 and `DECISION13_COMPATIBILITY_REVIEW.md`.

| Item | Files | Required behavior |
|---|---|---|
| Heartbeat pack/unpack | `src/prt_proto.h`, `src/sensor_sim.c`, `src/rt_controller.c` | validation-before-pack, INT_MAX range-check, corrected layout |
| PROTECT/CLEAR pack/unpack | `src/prt_proto.h`, `src/rt_controller.c`, `src/safe_state_manager.c` | corrected layout; reject invalid reason |
| Command/ACK correlation | `src/safe_state_manager.c`, `src/virtual_cell.c` | unified 27-bit `cmd_seq` |
| Telemetry notification pulse | `src/telemetry_bridge.c` | src_id/seq layout |
| Test scripts | `tool/guest_test_state_machine.sh`, heartbeat-ordering tests | update to new wire format |

**Acceptance:** host unit tests per encoding (min/max, invalid-field rejection, reserved bits, INT_MAX, zero-payload validity); state-machine ordering cases 1–9 pass on updated wire. **Owner gate:** the D13 compatibility review has been prepared (`DECISION13_COMPATIBILITY_REVIEW.md`); the wire-format change is **NOT implemented** and **D4 implementation approval is still required**. The existence of the review document does not authorize source changes; only explicit D4 approval does.

## 2. P2 — Five-process source-level gaps

| Task | Files | Required |
|---|---|---|
| Separate `prt_ack` receiver in `safe_state_manager` | `src/safe_state_manager.c` | receive ACKs on `prt_ack` (not the query loop); do not change protective authority |
| Sequence-exhaustion policy | `src/prt_proto.h` + processes | stop issuing new sequences at max; no silent wrap; log error |

**Acceptance:** source compiles clean; host unit tests confirm no silent wrap; ACK path functional in host-mock tests.

## 3. P3 — Lifecycle and deployment tooling

| Task | Files | Required |
|---|---|---|
| Verify guest harness liveness semantics | `tool/guest_qnx_run_5proc.sh` | "LAUNCHED — READINESS NOT CONFIRMED" preserved; no overclaim |
| Collection completeness reporting | `tool/qnx_deploy_run.sh` | complete/partial/missing; non-zero exit ⇒ incomplete |
| Reproducibility note | preserve `tool/run_test_state_machine.sh` etc. | no `.git`; keep files on disk |

## 4. P4 — Guest JSONL → pgrt integration

| Task | Files | Required |
|---|---|---|
| Map guest `lifecycle.observations.jsonl` to pgrt schema events or document as NOT IMPLEMENTED | `tool/pgrt/*` | do not convert lifecycle observations into inferred safety events |
| Schema validation | `tool/pgrt/schema.py` | `t_mono_ns` required; event types valid |

**Acceptance:** no safety-event inference; schema validates all produced events.

## 5. P5 — Bundle verification and probe binding

| Task | Files | Required |
|---|---|---|
| Clarify probe-to-run binding | `tool/pgrt/evidence.py` | verifier checks existence/tier/uname only; association UNVERIFIED |
| Hash validation semantics | lifecycle_bundle.py | MATCH accepted; MISMATCH/incomplete ⇒ FAIL (not success) |

## 6. P6 — Cockpit integration

| Task | Files | Required |
|---|---|---|
| v2 bundle reading (already partially present) | `godot/evidence/evidence_reader.gd`, `evidence_index.gd` | continue; keep FIXTURE/REPLAY labels |
| Read-only enforcement | `godot/cockpit/**` | no command authority; recovery = operator request |

## 7. P7 — Telemetry integration

| Task | Files | Required |
|---|---|---|
| Live bridge connect (only on approved target) | `src/telemetry_bridge.c` | bind host-only; `INADDR_ANY` only with `-a 0.0.0.0` |

## 8. P8 — PLC abstraction

| Task | Files | Required |
|---|---|---|
| Keep simulated PLC boundary; do not build physical adapter | `src/plc_model.h`, `src/cell_plc.h` | protective arbitration preserved |

## 9. P9 — Digital-twin consistency

| Task | Files | Required |
|---|---|---|
| Keep simulation vs physical provenance explicit | Godot pages, docs | no physical fidelity claim |

## 10. P10 — Offline advisor completion

| Task | Files | Required |
|---|---|---|
| Confirm advisory-only; provider NOT_CONFIGURED | `godot/ai/ops_advisor.gd`, `provider_adapter.gd` | no provider/model added without D2 approval |

---

## 11. Implementation order

1. P1 (protocol/contracts) — only after D4 implementation approval (review prepared; change not implemented).
2. P2 (source gaps).
3. P3 (lifecycle/deploy tooling).
4. P4 (guest JSONL→pgrt).
5. P5 (bundle verification/probe binding).
6. P6 (cockpit integration).
7. P7 (telemetry integration, target-gated).
8. P8 (PLC abstraction).
9. P9 (digital-twin consistency).
10. P10 (offline advisor).

## 12. Verification required (global)

- Host unit/headless suites as listed in `BUILD_AND_TEST.md` §11.
- No runtime claim without an authorized target (D1).
- All acceptance gates documented; unresolved items reported, not assumed.
