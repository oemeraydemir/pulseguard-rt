# BLOCKER_AND_DECISION_REGISTER — PulseGuard RT blockers and owner decisions

Status: live register of remaining blockers and the owner decisions D1–D6 (2026-11-21). A blocker is anything that prevents completion of an acceptance axis.

---

## 1. Owner decisions

| ID | Decision | Status (2026-11-21) | Affect |
|---|---|---|---|
| D1 | No QNX target authorization; `authorized_isolated=false`; runtime stays BLOCKED/NOT RUN | **ACCEPTED** | runtime axis for comps 3,4,7,8,9,14(2026-11-21) |
| D2 | AI offline/rule-based advisory only; no provider/model/external sharing/safety authority | **ACCEPTED** | comp 15 |
| D3 | QNX Hypervisor = FUTURE / RESEARCH / CONDITIONAL SCOPE; no implementation | **ACCEPTED** | comp 14C |
| D4 | Decision 13 requires separate design/compatibility review | **REVIEW PREPARED — change NOT implemented; D4 implementation approval still required** | P1 handoff gate |
| D5 | Constitution freeze postponed until reviews complete | **PENDING** | `DECISIONS.md` D14 |
| D6 | Physical PLC/robot/HIL = separate conditional hardware workstreams | **ACCEPTED** | comps 10,11,12 HW |

## 2. Blocker categories

### 2.1 Software blockers (can be worked by coding agent)
- Decision 13 wire-encoding source change (P1) — review prepared; change NOT implemented; gated on D4 implementation approval.
- `prt_ack` separate receiver thread missing (`IMPLEMENTATION_STATUS.md` §3).
- Sequence-exhaustion policy not implemented.
- Guest JSONL→pgrt event mapping not implemented (kept non-inferred).
- Probe-to-run binding remains UNVERIFIED (by design; code present).
- `core_alive` liveness inactive (hard-wired 1) — needs architecture decision.
- Telemetry additive schema keys (`last_reason`, `manager_uptime_ms`, `plc_fault_mask`, `source_seq`) not implemented.

### 2.2 Target/runtime blockers (require D1)
- QNX 8.0.0 authorized isolated target not available → QNX tier BLOCKED.
- `qnx_latency_jitter`, `safe_stop_to_ack` NOT MEASURED.
- Five-process lifecycle runtime observation not collected.
- Live telemetry link not demonstrated.

### 2.3 Hardware blockers (require D6)
- Physical PLC/robot/HIL absent → NOT_IMPLEMENTED.
- Digital-twin physical synchronization/fidelity not applicable (no hardware).

### 2.4 Owner-decision blockers
- D4 (D13 review) — review prepared (`DECISION13_COMPATIBILITY_REVIEW.md`); the proposed wire-format change is NOT implemented and D4 implementation approval is still required; the review's existence does not authorize source changes.
- D5 (constitution freeze) — postponed.
- D2/D3/D6 — accepted; no action needed except respect.

## 3. Register usage

- Re-evaluate after each implementation package (P1–P10) in `IMPLEMENTATION_HANDOFF.md`.
- Never remove a blocker without evidence; move to a resolved note with date + evidence label.
- This register is the authoritative place to track D1–D6 and ongoing blockers.
