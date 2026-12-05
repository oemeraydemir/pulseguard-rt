# REQUIREMENTS_TRACEABILITY — PulseGuard RT

Status: authoritative requirements traceability matrix for the PulseGuard RT project (2026-11-21).
Scope: maps product intent → requirement → responsible component → source evidence → verification → acceptance → blocker.
All status labels follow the evidence axes in `IMPLEMENTATION_STATUS.md` and the owner decisions D1–D6 (see `BLOCKER_AND_DECISION_REGISTER.md`). No requirement herein is invented; each traces to a listed source.

---

## 1. Requirement ID scheme

- Prefix `REQ-<n>` = product/architecture requirement.
- Suffix `.S` = source completeness; `.D` = documentation completeness; `.B` = build evidence; `.H` = host verification; `.T` = target/runtime verification; `.Hw` = physical hardware verification.
- Acceptance is only "met" when the applicable axes are satisfied. A component may be complete within its approved software scope while target execution or physical hardware remains blocked.

---

## 2. Traceability matrix

Legend for **Status** column (implementation state): `S`=SOURCE-PRESENT/IMPLEMENTED, `B`=BUILD-VERIFIED, `SY`=SYNTHETIC-VERIFIED, `R`=RUNTIME-VERIFIED (historical), `BLK`=BLOCKED/NOT RUN, `NM`=NOT MEASURED, `UV`=UNVERIFIED, `NI`=NOT IMPLEMENTED, `NA`=NOT_APPLICABLE.

### 2.1 Component 1 — Product requirements and system architecture

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|---|
| REQ-1.S | Product is one integrated virtual-commissioning + independent protective-control product | `PRODUCT_VISION.md` | All | n/a | S | Doc review | All components trace to a shared contract | — |
| REQ-1.D | Main delivery must not depend on Hypervisor or AI | `PRODUCT_VISION.md` §"Explicit non-goals"; `DECISIONS.md` D4/D5/D6 | Core processes | n/a | S | Doc review | No core dependency on Hypervisor/AI | — |
| REQ-1.T | Protective path independent of PLC/Godot/AI/telemetry/operator | `DECISIONS.md` D3; `ARCHITECTURE.md` §5 | `safe_state_manager`, `rt_controller` | `src/safe_state_manager.c`, `src/rt_controller.c` | S | Architectural review + runtime evidence | Latch & SAFE_STOP occur without observer availability | Target runtime BLOCKED |

### 2.2 Component 2 — Sorting application and host model

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|---|
| REQ-2.S | Four-zone sorting model with correlated package fields | `PHASE2_TASK1_2_SORTING_MODEL.md`; `IMPLEMENTATION_STATUS.md` §3 | Sorting pipeline (host C) | `src/sorting_pipeline.h`, `src/sorting_sensor_adapter.h` | S + B (host) | Host unit tests (`t_sorting_pipeline.c` 25/0; `t_sorting_pipeline_detail.c` 76/0) | Model produces correlated id/weight/deformation | — |
| REQ-2.H | Host model regressions reproducible | `BUILD_AND_TEST.md` §5.6 | Host toolchain | `tool/t_sorting_pipeline.c` etc. | SY | Recorded MSVC runs | Reproducible PASS | — |

### 2.3 Component 3 — Five QNX embedded processes

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-3.S | Five processes exist in source | `ARCHITECTURE.md`; `IMPLEMENTATION_STATUS.md` | sensor_sim, rt_controller, safe_state_manager, virtual_cell, telemetry_bridge | `src/*.c` | S | Source inspection | Five `.c` present and compiled | — |
| REQ-3.B | Five processes cross-build for x86_64/aarch64le | `BUILD_AND_TEST.md` §5.1 | Build script | `tool/build_qnx_all.sh` | B (dated 2026-11-21T18:46) | `BUILD_LOG.txt`; ELF64 check | Binaries produced for both arch | — |
| REQ-3.T | Five processes execute on authorized QNX target | `BUILD_AND_TEST.md` §2 | — | — | BLK | Requires `authorized_isolated=true` | Runtime PASS on QNX 8.0.0 | D1: no target authorization |

### 2.4 Component 4 — Real-time behavior and clock

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-4.S | RT hardening opt-in and per-process priority setup | `prt_rt.h`; `IMPLEMENTATION_STATUS.md` | All five processes | `src/prt_rt.h`, each `.c` | S | Source inspection | `prt_rt_setup(who,prio)` present | — |
| REQ-4.UV | Thread scheduling / `pidin` inheritance on real QNX | `PLC_INTEGRATION.md` §3 | `virtual_cell` etc. | — | UV | Needs `pidin` on target | Confirmed priority per thread | Target runtime BLOCKED |
| REQ-4.NM | Latency/jitter measurements | `INTERFACE_CONTRACTS.md` §5; `EVIDENCE_BRIDGE_PGRT_V2_20261121.md` | telemetry_bridge/evidence | — | NM | Requires live target run | Measure `qnx_latency_jitter`, `safe_stop_to_ack` | Target runtime BLOCKED |

### 2.5 Component 5 — IPC, protocol and safety state machine

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-5.S | Pulse/interface contracts defined with signed-int range proofs | `INTERFACE_CONTRACTS.md` | All | `src/prt_proto.h` | S | Doc review | §9 proofs present and consistent | — |
| REQ-5.BLK | Decision 13 source encoding change | `DECISIONS.md` D13; `INTERFACE_CONTRACTS.md` §9 | `prt_proto.h`, rt_controller, safe_state_manager, test scripts | `src/prt_proto.h` etc. | NOT IMPLEMENTED (PROPOSED) | Requires separate design/compat review | Approved + implemented + execution-tested | D4: separate review required |
| REQ-5.S | Safety-state transition semantics (PROTECT/CLEAR/RESET/RESUME) | `INTERFACE_CONTRACTS.md` §2/§6; `ARCHITECTURE.md` §7 | safe_state_manager | `src/safe_state_manager.c` | S | Host ordering tests (cases 1–9) | RESET only on cleared; CLEAR observation | — |
| REQ-5.R | ACK semantics & zero-motion flag | `INTERFACE_CONTRACTS.md` §4; `DECISIONS.md` D8/D9 | safe_state_manager + virtual_cell | `src/safe_state_manager.c`, `src/virtual_cell.c` | S | Host mock-cell tests | SAFE_STOPPED only from correlated ACK; else UNKNOWN | — |

### 2.6 Component 6 — Cross-build and reproducible build

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-6.S | Canonical 5-process build script | `BUILD_AND_TEST.md` §5.1 | Build | `tool/build_qnx_all.sh` | S + B | `BUILD_LOG.txt` | Builds 5 processes incl. `-lsocket` | — |
| REQ-6.B | Clock-helper separate focused build | `BUILD_AND_TEST.md` §5.1 | Build | `src/prt_rt_clock.c` | B (dated) | `BUILD_LOG.txt` | Separate cross-build for clock helper | — |
| REQ-6.S | Reproducibility (SHA-256 tracked, no `.git`) | `BUILD_AND_TEST.md` §4 | — | `PACKAGE_SHA256.txt` | S | Baseline recording | Hashes recorded | — |

### 2.7 Component 7 — Deployment and five-process lifecycle

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-7.S | Deploy gate (refuse unless authorized) | `BUILD_AND_TEST.md` §5.7 | `qnx_deploy_run.sh` | `tool/qnx_deploy_run.sh` | S | Source inspection | Exit 42 unless `authorized_isolated` | D1 |
| REQ-7.S | Guest 5-process lifecycle harness | `BUILD_AND_TEST.md` §5.7 | `guest_qnx_run_5proc.sh` | `tool/guest_qnx_run_5proc.sh` | S | Source inspection | Starts/stops 5 proc; PID-scoped cleanup | — |
| REQ-7.BLK | Runtime lifecycle observation | `BUILD_AND_TEST.md` §2 | — | — | BLK | Requires authorized target | `lifecycle.observations.jsonl` from real QNX | D1 |

### 2.8 Component 8 — pgrt evidence: guest lifecycle → schema → bundle

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-8.S | Schema v2 event types incl. LOG_COLLECTION/COLLECTION_INCOMPLETE | `schema.py`; `EVIDENCE_BRIDGE_PGRT_V2_20261121.md` | pgrt | `tool/pgrt/schema.py` | S | Source inspection | Valid event list | — |
| REQ-8.SY | Host-side bundle fixture validated | `summary.json` (synthetic) | pgrt lifecycle_bundle | `tool/pgrt/lifecycle_bundle.py` | SY | Synthetic run `run_20261121T183042Z_nogit_qnx-qemu` | Bundle schema v2, tier BLOCKED, lifecycle_5proc BLOCKED | — |
| REQ-8.BLK | Real QNX tier bundle | — | pgrt | — | BLK | Requires authorized target | Tier QNX_TARGET, host_guest_hash_match MATCH | D1 |
| REQ-8.S | Probe-to-run binding not asserted | `evidence.py` | pgrt | `tool/pgrt/evidence.py` | S | Source inspection | Verifier checks existence/tier/uname only | — |

### 2.9 Component 9 — IoT and telemetry bridge

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-9.S | Telemetry bridge observer-only, TCP/JSON | `ARCHITECTURE.md` §1.5; `EDGE_IOT_AI_PROPOSAL.md` | telemetry_bridge | `src/telemetry_bridge.c` | S | Source inspection | No control authority | — |
| REQ-9.NM | Live connected bridge evidence | `EDGE_IOT_AI_PROPOSAL.md`; `device_health.gd` | telemetry_bridge + cockpit | — | NM | Requires bridge listener/connection | Live telemetry link observed | Target runtime BLOCKED |
| REQ-9.S | Config-not-live distinction | `EDGE_IOT_AI_PROPOSAL.md` | — | — | S | Doc review | Configured ≠ connected | — |

### 2.10 Component 10 — Real PLC adapter and state ownership

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-10.S | Simulated PLC in `virtual_cell` with protective arbitration | `PLC_INTEGRATION.md` | virtual_cell | `src/plc_model.h`, `src/cell_plc.h` | S | Source inspection; host shim tests (11/0) | Scanning; protective path wins | — |
| REQ-10.NI | Physical PLC adapter | `PLC_INTEGRATION.md`; `EDGE_IOT_AI_PROPOSAL.md` | — | — | NI | N/A | No physical device present | D6: separate hardware workstream |
| REQ-10.S | State ownership | `ARCHITECTURE.md` §4 | safe_state_manager | — | S | Doc review | Manager sole safety authority | — |

### 2.11 Component 11 — Four-arm robot cell, physical control and HIL

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-11.S | Godot four-arm visualization display-only | `overview_four_arm.gd`; `COCKPIT_EVIDENCE_EXPLORER_CONTRACTS.md` | Cockpit | `godot/cockpit/overview_four_arm.gd` | S | Source inspection | No control path | — |
| REQ-11.NI | Physical robot/HIL | `PRODUCT_VISION.md`; `HIL_ROBOT_CONDITIONAL_WORKSTREAM.md` | — | — | NI | N/A | No hardware QA | D6: conditional hardware workstream |

### 2.12 Component 12 — Digital twin and Godot simulation

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-12.S | Digital-twin/simulation boundary; no physical fidelity claim | `PHASE2_TASK3_SORTING_DIGITAL_TWIN.md`; `SIMULATION_AND_DIGITAL_TWIN_BOUNDARY.md` | Cockpit/model | `godot/**` | S | Doc review | Display/simulation labeled, not physical | — |

### 2.13 Component 13 — Godot Cockpit and Evidence Explorer

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-13.S | Cockpit observer/operator, no safety authority | `ARCHITECTURE.md` §1.6; `COCKPIT_EVIDENCE_EXPLORER_CONTRACTS.md` | Cockpit | `godot/cockpit/cockpit_shell.gd` | S | Source inspection | No command authority | — |
| REQ-13.S | Evidence Explorer reads v1+v2 bundles | `EVIDENCE_BRIDGE_PGRT_V2_20261121.md` | Evidence Explorer | `godot/evidence/evidence_reader.gd`, `evidence_index.gd` | S + B (host) | Headless tests (`evidence_reader`, `evidence_index`) | v2 normalize + display | — |

### 2.14 Component 14 — VM, virtualization and QNX Hypervisor

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-14.S | Historical VirtualBox QNX guest runtime (Stage A) | `EVIDENCE_G3_G4.md`; `SPRINT0_QNX_FEASIBILITY.md` | QNX guest | — | R (historical 2026-11-15) | Recorded G1–G4 | Runtime evidence on live QNX 8.0.0 guest | — |
| REQ-14.C | QNX Hypervisor conditional/future | `PRODUCT_VISION.md`; `DECISIONS.md` D5; `hv_status.gd` | — | `godot/hypervisor/hv_status.gd` | NI (NOT_CONFIGURED) | Doc review | Not implemented; no observer interface | D3: future/research |
| REQ-14.S | VirtualBox ≠ Hypervisor evidence | `docs/EVIDENCE_LABELS.md`; `IMPLEMENTATION_STATUS.md` | — | — | S | Doc review | No conflation | — |

### 2.15 Component 15 — Offline/rule-based AI advisor

| Req ID | Description | Source | Component | Source files | Status | Verification | Acceptance | Blocker |
|---|---|---|---|---|---|---|---|
| REQ-15.S | Offline/rule-based advisory only | `ops_advisor.gd`; `provider_adapter.gd` | AI | `godot/ai/ops_advisor.gd`, `godot/ai/provider_adapter.gd` | S | Source inspection | Advisory only; no safety authority | — |
| REQ-15.S | Provider NOT_CONFIGURED | `provider_adapter.gd` | AI | `godot/ai/provider_adapter.gd` | S | Source inspection | `NOT_CONFIGURED` | — |
| REQ-15.S | No model inference | `provider_adapter.gd` | AI | — | NI (NOT_AVAILABLE) | Source inspection | model_id/inference NOT_AVAILABLE | D2: no provider/model added |

---

## 3. Requirement coverage summary

- **Documented & traceable:** components 1–9, 13 have one or more authoritative source docs.
- **Software-scope complete (source + host):** 2, 3(B), 5(S), 8(SY), 13(host).
- **Blocked on target authorization (D1):** runtime for 3,4,7,8,9 (QNX tier).
- **Not implemented / conditional:** 10 (physical PLC), 11 (HIL), 14C (Hypervisor), 15 (model inference).
- **Owner decisions pending:** D4 (D13 review), D5 (constitution freeze), D6 (hardware scope) — see decision register.

---

## 4. Verification & acceptance method notes

- **Source completeness** = file present + inspected.
- **Build evidence** = dated cross-build recorded (2026-11-21T18:46), not a claim that the current tree was freshly built.
- **Host verification** = recorded Godot headless / host C / Python checks; not QNX runtime.
- **Target/runtime verification** = requires authorized isolated QNX 8.0.0 target (D1). Currently BLOCKED.
- **Physical hardware verification** = requires separate conditional hardware workstream (D6). Currently not applicable.
