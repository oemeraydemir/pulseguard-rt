# COMPONENT_ACCEPTANCE_CRITERIA — PulseGuard RT acceptance model

Status: objective acceptance criteria for all 15 components (2026-11-21). Acceptance dimensions are separated (source, documentation, build, host, target/runtime, physical hardware). No 100% is assigned without satisfying all applicable criteria.

> **LATEST ADDENDUM — OWNER DECISION (2026-12-02 01:26 CET).** Expanded Scope is now the delivery decision: all 15
> components are in scope, including Hypervisor, physical PLC/robot/HIL and production-class evidence infrastructure.
> This supersedes the Core Scope assumption in the reconciliation addendum below; that addendum is preserved as the
> record of the earlier proposal. The per-axis model in this document is more important than ever: code/design
> completion, real-system acceptance and production evidence are three independent outcomes. A1 opens the runtime
> integration gate but does not prove the 10-step chain; A4 closes verification skips but does not replace QNX
> acceptance; B2/B5/B6 and the Component 1 decision are governance items independent of A1. Formal entry:
> `docs/DECISIONS.md` Decision 15. Full plan: the project status record.

> **SUPERSESSION NOTE (2026-12-02) — this matrix is historical from 2026-11-21 and is NOT the current status.**
> Two cells below are known to be wrong against the current tree and are superseded; the table itself is
> preserved unedited as the record of what was believed on 2026-11-21:
>
> | Row | Cell in this document | Current (2026-12-02) | Why |
> |---|---|---|---|
> | 14 — VM/Hypervisor | Target **COMPLETE (historical Stage A)** | **BLOCKED** | no `qvm` executable in the SDP, no allocated partitions, no licensed product; `S17_hypervisor` is BLOCKED with 15 named missing prerequisites (the project status record). The "historical Stage A" run is a past observation of a different environment, not acceptance evidence for this tree. |
> | 2 — Sorting model | Overall **COMPLETE (software scope)** | **INCOMPLETE** | the component is `hw: true` in the orchestrator (no plant exists) and the acceptance model's own rule says a hardware-required component is never COMPLETE from host runs. |
>
> Authoritative current status: the dated run records and the per-component reports held with the
> project. Where this document and those disagree, the dated run evidence wins.

> **RECONCILIATION ADDENDUM (2026-12-02 — the matrix below is preserved unedited).**
> This document's per-axis model (source / docs / build / host / target / hardware) remains valid, including its rule
> that software-scope completion is not end-to-end completion. The separate single-label roll-up produced by
> `tool/pg_master.py` answers a different question: it is an *orchestration* verdict, not product acceptance. Reading
> that roll-up as "15/15 done" is the error that has kept the project chasing code fixes for environment gaps.
> The authoritative product-level Definition of Done is the integrated 10-step chain in `PRODUCT_VISION.md`
> §"Virtual commissioning scenario"; it has never run on QNX (0 of 1 chains), and components 14 and 15 are explicitly
> conditional/deferred by Decisions 4, 5 and 6. Full analysis, the 15-component gate map, the stop rule and the owner
> scope decision: the project status record.
> In reports, a roll-up label must be named `code_scope_verdict` and accompanied by its `acceptance_gate`; this
> addendum does **not** change any label or orchestrator behaviour.

---

## 1. Acceptance model

Per component, acceptance is evaluated along independent axes:

| Dimension | Meaning |
|---|---|
| Source completeness | file present + inspected |
| Documentation completeness | contract/status documented |
| Build evidence | dated cross-build recorded |
| Host verification | recorded host test (Godot/C/MSVC/Python) |
| Target/runtime verification | live authorized QNX run (D1) |
| Physical hardware verification | real device/HIL run (D6) |

Explicit statuses: `COMPLETE`, `PARTIAL`, `BLOCKED`, `NOT_APPLICABLE`, `NOT_IMPLEMENTED`, `NOT_VERIFIED`. A component may be complete within its approved software scope while target/hardware execution remains blocked. Software-scope completion never equals end-to-end physical completion.

## 2. Per-component acceptance criteria

| # | Component | Source | Docs | Build | Host | Target | HW | Overall |
|---|---|---|---|---|---|---|---|---|
| 1 | Product/architecture | COMPLETE | COMPLETE | NA | NA | BLOCKED | NA | PARTIAL |
| 2 | Sorting model | COMPLETE | COMPLETE | NA | COMPLETE (`t_sorting_pipeline` 25/0; `t_sorting_pipeline_detail` 76/0) | NA | NA | COMPLETE (software scope) |
| 3 | Five processes | COMPLETE | COMPLETE | COMPLETE (dated) | NA | BLOCKED | NA | PARTIAL |
| 4 | RT/clock | COMPLETE | COMPLETE | COMPLETE (dated) | NA | BLOCKED/NOT MEASURED | NA | PARTIAL |
| 5 | IPC/protocol/safety | COMPLETE | COMPLETE | NA | COMPLETE (host ordering) | BLOCKED | NA | PARTIAL |
| 6 | Cross-build | COMPLETE | COMPLETE | COMPLETE (dated) | NA | BLOCKED | NA | PARTIAL |
| 7 | Deploy/lifecycle | COMPLETE | COMPLETE | NA | NA | BLOCKED | NA | PARTIAL |
| 8 | pgrt evidence | COMPLETE | COMPLETE | NA | COMPLETE (synthetic) | BLOCKED (QNX tier) | NA | PARTIAL |
| 9 | IoT/telemetry | COMPLETE | COMPLETE | COMPLETE (dated) | NA | BLOCKED/NOT LIVE | NA | PARTIAL |
| 10 | PLC adapter | COMPLETE (sim) | COMPLETE | NA | COMPLETE (`t_cell_pipeline_plc` 11/0) | BLOCKED | NOT_IMPLEMENTED | PARTIAL |
| 11 | Four-arm/HIL | COMPLETE (vis) | COMPLETE | NA | COMPLETE (`headless_overview_four_arm_test` 29) | BLOCKED | NOT_IMPLEMENTED | PARTIAL |
| 12 | Digital twin | COMPLETE | COMPLETE | NA | PARTIAL | NA | NOT_IMPLEMENTED | PARTIAL |
| 13 | Cockpit/Explorer | COMPLETE | COMPLETE | NA | COMPLETE (host) | BLOCKED | NA | PARTIAL |
| 14 | VM/Hypervisor | COMPLETE (guest) | COMPLETE | COMPLETE (guest build) | NA | COMPLETE (historical Stage A) | NOT_IMPLEMENTED (Hyp) | PARTIAL |
| 15 | AI advisor | COMPLETE | COMPLETE | NA | NOT_VERIFIED | NA | NA | PARTIAL (advisory only) |

## 3. Acceptance rules

- No `100%` claim appears anywhere: all runtime/hardware-dependent items are BLOCKED or NOT_IMPLEMENTED under D1/D6.
- "COMPLETE" rows mean complete within approved software scope, not end-to-end physical completion.
- The target/runtime axis remains `BLOCKED` until an authorized, isolated QNX 8.0.0 target is made available (D1) and `host_guest_hash_match=MATCH` is established.
- Physical hardware axis remains `NOT_IMPLEMENTED` until a separate conditional hardware workstream (D6) is approved.

## 4. Evidence mapping

Recorded host test references used in the matrix (all are **recorded** results from project documentation, not rerun during this documentation pass):

| Short reference | Evidence file / test | Recorded result | Source & date |
|---|---|---|---|
| `t_sorting_pipeline` 25/0 | `tool/t_sorting_pipeline.c` (host MSVC) | `checks=25 fails=0` | `IMPLEMENTATION_STATUS.md` §3 "Host validation"; recorded 2026-11-17 audit |
| `t_sorting_pipeline_detail` 76/0 | `tool/t_sorting_pipeline_detail.c` (host MSVC) | `checks=76 fails=0` | `IMPLEMENTATION_STATUS.md` §3; recorded 2026-11-17 audit |
| `t_cell_pipeline_plc` 11/0 | `tool/t_cell_pipeline_plc.c` with `tool/host_shim` | `checks=11 fails=0` | `IMPLEMENTATION_STATUS.md` §3; recorded 2026-11-17 audit |
| `headless_overview_four_arm_test` 29 | `godot/tests/headless_overview_four_arm_test.gd` | 29 checks PASS | `EVIDENCE_BRIDGE_PGRT_V2_20261121.md` §Tests; recorded 2026-11-21 |

For traceability to underlying source/evidence per component, see `REQUIREMENTS_TRACEABILITY.md` §2 and `IMPLEMENTATION_STATUS.md`. If a referenced number cannot be matched to a recorded evidence file, it is treated as `NOT_VERIFIED` rather than an assertion.
