# Sprint 1.5 — Architectural Hardening & Negative Testing

Status: **COMPLETE** — all three hardening tasks implemented and verified by execution on the live QNX 8.0.0 guest.

Scope preserved: still exactly three processes (`sensor_sim`, `rt_controller`, `safe_state_manager`). No new processes (no `policy_gate`, `audit_recorder`, host UI). No Sprint 2 work.

Evidence labels: `VERIFIED-BY-EXECUTION` (observed on live guest) / `VERIFIED-BY-DOCUMENTATION` (supported by API/code review, not executed).

---

## 1. TASK 1 — CLEAR vs. RESET state-machine hardening (`src/safe_state_manager.c`)

Observation is strictly separated from action:

- **CLEAR pulse (observation):** only sets the internal flag `condition_cleared = true` and refreshes `last_clear_ms`. It **never** changes the state machine. Stale/duplicate CLEAR pulses are harmless — they only refresh the observation timestamp.
- **RESET (action):** the **only** trigger permitted to attempt a transition out of the latched safe state. It succeeds only when `state == SAFE_STATE_ACTIVE && condition_cleared == true`.
- If RESET arrives while `condition_cleared == false`, it is logged as `RESET REJECTED: condition still active` and the machine **remains latched**.

### Verified behavior (Scenario 1, live guest)

```
[safe] *** SAFE STATE ACTIVATED: MISSED_HEARTBEAT at 3652 ms (tick 74)
[safe] RESET requested at 5021 ms (tick 102; state=SAFE_STATE_ACTIVE; last_CLEAR_obs=0 ms)
[safe] RESET REJECTED: condition still active (MISSED_HEARTBEAT) - staying latched in SAFE_STATE_ACTIVE
[safe] CLEAR observed at 6102 ms (tick 123) - condition_cleared=true; state UNCHANGED (SAFE_STATE_ACTIVE)
[safe] RESET requested at 7030 ms (tick 142; state=SAFE_STATE_ACTIVE; last_CLEAR_obs=6102 ms)
[safe] RESET ACCEPTED: condition cleared -> NORMAL
```

- RESET#1 rejected: `last_CLEAR_obs=0` (observation not yet received). `VERIFIED-BY-EXECUTION`.
- CLEAR updated only the observation flag; state printed as `UNCHANGED (SAFE_STATE_ACTIVE)`. `VERIFIED-BY-EXECUTION`.
- RESET#2 accepted only after `last_CLEAR_obs=6102 ms` (observation present). `VERIFIED-BY-EXECUTION`.

### Verified behavior (Scenario 2, OOB)

```
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR at 3303 ms (tick 67)
[safe] CLEAR observed at 5602 ms (tick 113) - condition_cleared=true; state UNCHANGED (SAFE_STATE_ACTIVE)
```

CLEAR does not return to NORMAL; the machine stays latched. `VERIFIED-BY-EXECUTION`.

---

## 2. TASK 2 — Controller thread-safety & independent latching (`src/rt_controller.c`)

- **Atomic shared state:** the watchdog (main) thread copies the **whole** `hb_state_t` struct in one locked snapshot each tick, so it can never read a half-updated `seq/status/val/arrival`. `VERIFIED-BY-DOCUMENTATION` (code design) — and exercised in every run with no anomalies.
- **Receiver-thread liveness:** the receiver performs a bounded `MsgReceive` (`TimerTimeout`, `RECEIVER_LIVE_PERIOD_MS = 500`). It refreshes `last_live_ms` every cycle, so the watchdog can tell a live-but-idle receiver from a dead one. The watchdog warns if no refresh is seen within `RECEIVER_DEAD_MS = 1500`.
  - No false `receiver DEAD` warnings appeared during any scenario, including Scenario 3 where the receiver was idle for ~1 s during the dropout (the bounded receive kept refreshing liveness). `VERIFIED-BY-EXECUTION`.
- **Independent latching:** the controller's own `fault_latched` never auto-clears when heartbeats resume. On recovery it logs the independence claim and sends a CLEAR observation:

```
[ctl] Local fault remains latched despite sensor recovery - sending CLEAR (independence; not returning to normal)
```

Observed in Scenarios 1, 2 and 3. `VERIFIED-BY-EXECUTION`.

---

## 3. TASK 3 — Negative execution test: manager unavailable (Scenario 3)

Scenario 3 starts `rt_controller` + `sensor_sim` and **deliberately does not start `safe_state_manager`**. Fault injection `-f 1000 -r 3000 -d 4000`. Full live output:

```
[driver] started ctl=10137625 sim=10149914 (safe_state_manager intentionally absent)

----- [ctl] log -----
[ctl] attached 'prt_ctl' chid=1; period=50ms watchdog_miss=3
[ctl] WARN: safe_state_manager 'prt_safe' not present yet (No such file or directory); will retry on each notify
[ctl] hb ok seq=0 val=0 at 1061 ms
...
[ctl] hb ok seq=9 val=9 at 1952 ms
[ctl] FAULT DETECTED: missed 3 consecutive heartbeats (watchdog) at 2110 ms
[ctl] PROTECT(missed-hb) FAILED: safe_state_manager unavailable (No such file or directory) — protection remains latched locally
[ctl] hb ok seq=10 val=10 at 4057 ms
[ctl] Local fault remains latched despite sensor recovery - sending CLEAR (independence; not returning to normal)
[ctl] CLEAR FAILED: safe_state_manager unavailable (No such file or directory) — protection remains latched locally
[ctl] hb ok seq=11 val=11 at 4152 ms
...
[ctl] hb ok seq=19 val=19 at 4952 ms
[ctl] sensor disconnected (DISCONNECT pulse)
```

Proof points:
- Fault is detected with the manager absent: `FAULT DETECTED ... at 2110 ms`. `VERIFIED-BY-EXECUTION`.
- The controller attempts to notify and logs the failure: `PROTECT(missed-hb) FAILED: safe_state_manager unavailable ... protection remains latched locally`. `VERIFIED-BY-EXECUTION`.
- The controller's own local fault latch activates and **stays activated**: after the sensor recovers it logs `Local fault remains latched despite sensor recovery` and **does not** return to normal (the log shows heartbeats continuing, no "normal" transition). `VERIFIED-BY-EXECUTION`.
- The CLEAR notification also fails cleanly (logout failure) while the latch remains. `VERIFIED-BY-EXECUTION`.

This upgrades the design claim "If `safe_state_manager` is unavailable, the controller latches its fault locally" from `VERIFIED-BY-DOCUMENTATION` to **`VERIFIED-BY-EXECUTION`**.

---

## 4. Build & acceptance

- All three processes compile clean under `qcc -O2 -Wall -Wextra` (no warnings): `VERIFIED-BY-EXECUTION`.
- Scenario 1 and Scenario 2 still pass with the new CLEAR/RESET logic (latching, reject-while-active, accept-after-clear): `VERIFIED-BY-EXECUTION`.
- Scenario 3 demonstrates independent latching when the manager is dead: `VERIFIED-BY-EXECUTION`.
- Shared-state access is a single atomic mutex-protected snapshot; no half-reads possible: `VERIFIED-BY-DOCUMENTATION`.
- Demo fully reproducible via `tool/run_sprint1_demo.sh` (host) + `tool/guest_run_sprint1_demo.sh` (guest, hermetic cleanup before each scenario): `VERIFIED-BY-EXECUTION`.

---

## 5. Stop condition

Hardening is complete and presented for review. No Sprint 2 work has been started.

---

# Sprint 1.5.1 — CLEAR invalidation & RESET freshness

## What changed

A fault **sequence number** now ties each CLEAR observation to the specific PROTECT fault it belongs to.

- `src/prt_proto.h`: added `prt_fault_pack/unpack` — PROTECT/CLEAR pulse values now encode `(fault_seq << 8) | reason`.
- `src/rt_controller.c`: maintains a per-instance `fault_seq` (+ `latched_reason`); the same `fault_seq` is carried in the PROTECT and in the CLEAR for that fault.
- `src/safe_state_manager.c`:
  - Every **newly accepted PROTECT** (first fault, or a fault whose seq is strictly greater than the active fault's seq — monotonic check) resets `condition_cleared = false` and `last_clear_ms = 0` — so a previous CLEAR observation can never authorize RESET for a newer fault — and records `active_fault_seq`. Duplicate (==) PROTECTs are ignored; stale (<) PROTECTs are rejected and logged without altering the active fault context.
  - A **CLEAR** is accepted as an observation only when `fault_seq == active_fault_seq`; otherwise it is ignored (`CLEAR ignored`). It never changes the state machine.
  - **RESET** is accepted only when `state == SAFE_STATE_ACTIVE && condition_cleared`, and does not itself clear the fault (it transitions to NORMAL on acceptance; the fault is already gone by then).

## Deterministic ordering tests (live QNX guest)

New `tool/t_state_machine.c` driver injects PROTECT/CLEAR pulses (with fault seq) and SIGUSR1 RESET directly into a live `safe_state_manager`. Each case runs against a fresh manager instance (`tool/guest_test_state_machine.sh` + host wrapper `tool/run_test_state_machine.sh`). **All four cases passed by actual execution:**

### Case 1 — PROTECT A → CLEAR A → PROTECT B → RESET ⇒ REJECTED (CLEAR A invalidated)

```
[t] PROTECT fault_seq=1 reason=1 -> rc=0
[t] CLEAR fault_seq=1 reason=1 -> rc=0
[t] PROTECT fault_seq=2 reason=2 -> rc=0
[t] RESET(SIGUSR1) -> rc=0
[safe] *** SAFE STATE ACTIVATED: MISSED_HEARTBEAT (fault seq 1) at 1052 ms (tick 22)
[safe] CLEAR observed at 1353 ms (tick 28) - fault seq 1 matches active fault; condition_cleared=true; state UNCHANGED
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 2) at 1653 ms (tick 34)
[safe] RESET requested at 1943 ms ... last_CLEAR_obs=0 ms
[safe] RESET REJECTED: condition still active (OUT_OF_BOUNDS_SENSOR) - staying latched ... (fault seq 2)
```

Note `last_CLEAR_obs=0` after PROTECT B: the older CLEAR A observation was invalidated, so RESET is rejected. `VERIFIED-BY-EXECUTION`.

### Case 2 — PROTECT B → CLEAR B → RESET ⇒ ACCEPTED

```
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 2) at 1052 ms (tick 22)
[safe] CLEAR observed at 1352 ms (tick 28) - fault seq 2 matches active fault; condition_cleared=true; state UNCHANGED
[safe] RESET requested at 1651 ms ... last_CLEAR_obs=1352 ms
[safe] RESET ACCEPTED: condition cleared -> NORMAL
```

`VERIFIED-BY-EXECUTION`.

### Case 3 — PROTECT B → stale CLEAR A → RESET ⇒ REJECTED

```
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 2) at 1051 ms (tick 22)
[safe] CLEAR ignored (tick 28): ... stale/mismatched fault seq 1 (active 2; state=SAFE_STATE_ACTIVE)
[safe] RESET requested at 1629 ms ... last_CLEAR_obs=0 ms
[safe] RESET REJECTED: condition still active ... (fault seq 2)
```

`VERIFIED-BY-EXECUTION`.

### Case 4 — CLEAR with no active fault must not authorize a later RESET

```
[safe] CLEAR ignored (tick 22): no active fault ... (active 0; state=NORMAL)
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 2) at 1352 ms (tick 28)
[safe] RESET requested at 1636 ms ... last_CLEAR_obs=0 ms
[safe] RESET REJECTED: condition still active ... (fault seq 2)
```

`VERIFIED-BY-EXECUTION`.

## Regression: Scenarios 1/2/3 still pass

Re-ran the full 3-scenario demo on the live guest with the new fault-seq logic: S1 (dropout → activation → RESET#1 rejected → CLEAR observed → RESET#2 accepted), S2 (OOB activation, CLEAR observed, stays latched), S3 (manager absent → fault detected, notify fails, local latch persists through recovery). All still pass. `VERIFIED-BY-EXECUTION`.

## Limitations

- The ordering tests validate the manager's **state-machine semantics** by injecting pulses directly (a dedicated test driver), not the end-to-end multi-fault path. The real `rt_controller` latches its own fault once per process lifetime and emits a single PROTECT, so it cannot produce the PROTECT A→CLEAR A→PROTECT B interleaving by itself; the direct-injection harness is the deterministic way to cover that ordering.
- Fault-sequence association relies on the controller sending the same `fault_seq` in PROTECT and its matching CLEAR (guaranteed by the controller implementation using one `fault_seq`/`latched_reason` pair per latched fault).
- The `t_state_machine` driver is a verification tool only (like the existing `probe_*`/`t_*` diagnostics); it is not part of the protective path and is not a fourth product process.
- RESET remains signal-based (`SIGUSR1`); the driver uses it to test the manager's RESET handling.

### Monotonic sequence validation (follow-up)

The manager now validates that a PROTECT is a **new** fault via a monotonic high-water mark, so an old/duplicate PROTECT can never replace the current fault context.

Design decisions (resolved from the existing code):
- **Sequence type:** `fault_seq` widened from `uint16_t` to `uint32_t` (protocol helper, controller, manager, test driver). It occupies bits 8..31 of the 32-bit pulse value → up to 2^24 fault instances per controller lifetime before wrap.
- **Start value:** controller starts at 0 and increments to 1 before its first PROTECT; manager `active_fault_seq = 0` is the "no active fault" sentinel.
- **First-PROTECT acceptance:** manager accepts any seq while `active_fault_seq == 0` (initial state, after a RESET, or after a manager restart). This cleanly handles manager restart without needing state persistence.
- **Monotonic rule:** `new_seq > active_seq` → new fault (reset CLEAR observation); `new_seq == active_seq` → duplicate (ignored); `new_seq < active_seq` → stale (rejected, logged, state unchanged).
- **Overflow:** with a 24-bit field and a per-controller-instance counter, wrap is not reachable in the intended use (a controller emits one PROTECT per latched fault, one per process lifetime). The strict `>` comparison would break across the wrap point; documented as a non-reachable limitation for this deployment.

Live evidence — new deterministic cases (same harness, guest execution):

Case 5 — PROTECT 12 → CLEAR 12 → PROTECT 13 → stale PROTECT 12 → RESET ⇒ REJECTED:
```
[safe] *** SAFE STATE ACTIVATED: MISSED_HEARTBEAT (fault seq 12) at 1052 ms (tick 22)
[safe] CLEAR observed at 1352 ms (tick 28) - fault seq 12 matches active fault; condition_cleared=true; state UNCHANGED
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 13) at 1651 ms (tick 34)
[safe] REJECTED: stale PROTECT seq 12 at 1956 ms (tick 40) - active fault seq 13; state unchanged (SAFE_STATE_ACTIVE)
[safe] RESET requested at 2241 ms ... last_CLEAR_obs=0 ms
[safe] RESET REJECTED: condition still active ... (fault seq 13)
```
The stale seq 12 is rejected, does not overwrite active fault 13, and does not restore the CLEAR 12 observation → RESET rejected. `VERIFIED-BY-EXECUTION`.

Case 6 — PROTECT 13 → duplicate PROTECT 13 → CLEAR 13 → RESET ⇒ ACCEPTED:
```
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 13) at 1051 ms (tick 22)
[safe] CLEAR observed at 1651 ms (tick 34) - fault seq 13 matches active fault; condition_cleared=true; state UNCHANGED
[safe] RESET requested at 1945 ms ... last_CLEAR_obs=1651 ms
[safe] RESET ACCEPTED: condition cleared -> NORMAL
```
The duplicate PROTECT is ignored (no state change) and does not disturb the valid CLEAR observation → RESET accepted. `VERIFIED-BY-EXECUTION`.

Regression: Scenarios 1/2/3 still pass (S1: seq1 → RESET#1 rejected → CLEAR seq1 → RESET#2 accepted; S2: seq1 activate, CLEAR seq1 observed, stays latched; S3: manager absent, local latch persists). `VERIFIED-BY-EXECUTION`.

Residual limitations (documented, not addressed — outside this task's minimal change):
- **Controller restart under a live manager:** if the controller restarts and its `fault_seq` re-starts at 1 while the manager's high-water mark is higher, the controller's first PROTECT(s) will be treated as stale/rejected until its seq exceeds the previous high-water mark. Fully solving this requires a per-controller instance identifier (out of scope here); in the normal demo lifecycle controller and manager restart together, so it does not occur.
- **uint32_t / 24-bit wrap:** as above, effectively unreachable for this single-instance design; a wrap-aware comparison would be needed for very long-lived controllers with billions of faults.

## Stop condition

Sprint 1.5.1 (incl. monotonic validation) is complete and presented for review. No Sprint 2 work started, no new product process, no policy engine/audit recorder/Godot/UI/network.

---

# Sprint 1.5.2 — Preserve Sequence High-Water Mark Across RESET

## What changed

The manager now keeps a **persistent high-water mark** `highest_fault_seq` that is deliberately **not** reset on RESET. This closes the residual gap from 1.5.1: previously the monotonic check compared against the *active* fault's seq, which is cleared on RESET — so a post-RESET stale/duplicate PROTECT from an earlier fault episode could have been re-accepted as if it were new.

- `src/safe_state_manager.c`:
  - New variable `uint32_t highest_fault_seq = 0;` (persistent for the manager's lifetime).
  - **PROTECT acceptance** now requires `fault_seq > highest_fault_seq` (strictly greater than the high-water mark), instead of the old `active_fault_seq == 0 || fault_seq > active_fault_seq`. On acceptance, both `active_fault_seq` and `highest_fault_seq` are set to the new seq.
  - Equal (`fault_seq == highest_fault_seq`) → duplicate, ignored (state unchanged). Lower → stale, rejected and logged, state unchanged.
  - **RESET** clears the active fault context (`active_fault_seq`, `condition_cleared`, `last_clear_ms`, `fault_active`) but leaves `highest_fault_seq` untouched.
  - Log lines now report the high-water mark (e.g. `high-water %u`), making the "state unchanged" evidence explicit.

## Deterministic ordering tests — post-RESET cases (live QNX guest)

New cases 7/8/9 in `tool/t_state_machine.c` extend the existing harness; each runs against a fresh manager instance. **All three passed by actual execution.**

### Case 7 — PROTECT 13 → CLEAR 13 → RESET(ACCEPTED) → stale PROTECT 12 → RESET ⇒ REJECTED

```
[t] PROTECT fault_seq=13 -> rc=0
[t] CLEAR fault_seq=13 -> rc=0
[t] RESET(SIGUSR1) -> rc=0
[t] PROTECT fault_seq=12 -> rc=0        (stale, pre-RESET seq)
[t] RESET(SIGUSR1) -> rc=0
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 13; high-water 13) at 1052 ms (tick 22)
[safe] CLEAR observed at 1351 ms (tick 28) - fault seq 13 matches active fault; condition_cleared=true; state UNCHANGED
[safe] RESET ACCEPTED: condition cleared -> NORMAL (high-water 13)
[safe] REJECTED: stale PROTECT seq 12 at 2006 ms (tick 41) - high-water mark 13; state unchanged (NORMAL)
[safe] RESET requested at 2263 ms ... state=NORMAL
```

The high-water mark (13) survives RESET, so the post-RESET stale seq 12 is rejected and the machine stays NORMAL (no re-activation). `VERIFIED-BY-EXECUTION`.

### Case 8 — PROTECT 13 → CLEAR 13 → RESET(ACCEPTED) → duplicate PROTECT 13 → RESET ⇒ REJECTED

```
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 13; high-water 13) at 1056 ms (tick 22)
[safe] CLEAR observed at 1351 ms (tick 28) - fault seq 13 matches active fault; condition_cleared=true; state UNCHANGED
[safe] RESET ACCEPTED: condition cleared -> NORMAL (high-water 13)
[safe] RESET requested at 2227 ms ... state=NORMAL
```

The duplicate seq 13 equals the surviving high-water mark, so it is ignored (no re-activation; the subsequent RESET finds the manager already NORMAL → nothing to clear). `VERIFIED-BY-EXECUTION`.

### Case 9 — PROTECT 13 → CLEAR 13 → RESET(ACCEPTED) → PROTECT 14 → CLEAR 14 → RESET ⇒ ACCEPTED

```
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 13; high-water 13) at 1052 ms (tick 22)
[safe] CLEAR observed at 1352 ms (tick 28) - fault seq 13 matches active fault; condition_cleared=true; state UNCHANGED
[safe] RESET ACCEPTED: condition cleared -> NORMAL (high-water 13)
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR (fault seq 14; high-water 14) at 1951 ms (tick 40)
[safe] CLEAR observed at 2261 ms (tick 46) - fault seq 14 matches active fault; condition_cleared=true; state UNCHANGED
[safe] RESET ACCEPTED: condition cleared -> NORMAL (high-water 14)
```

A genuinely newer post-RESET fault (14 > 13) is still accepted, and its matching CLEAR authorizes RESET. `VERIFIED-BY-EXECUTION`.

## Regression: all prior cases + Scenarios 1/2/3

- Cases 1–6 (1.5/1.5.1) all still pass on the live guest. `VERIFIED-BY-EXECUTION`.
- Full 3-scenario demo (`tool/run_sprint1_demo.sh`) re-run: S1 (dropout → activation, high-water 1 → RESET#1 rejected → CLEAR → RESET#2 accepted), S2 (OOB activation, high-water 1 → CLEAR observed, stays latched), S3 (manager cancelled → fault detected, notify fails, local latch persists through recovery). All pass. `VERIFIED-BY-EXECUTION`.

## Restart behavior (documented)

- **RESET** preserves the high-water mark within one manager process lifetime (the point of this sprint).
- **Manager restart** loses the in-memory high-water mark (`highest_fault_seq` restarts at 0), so the first PROTECT of a new manager lifetime is always accepted. This is unchanged from 1.5.1 and matches the demo lifecycle (controller and manager restart together).
- **Controller restart under a live manager** remains a separate, unresolved session/epoch issue: if the controller restarts and its `fault_seq` re-starts below the manager's surviving high-water mark, its first PROTECT(s) will be treated as stale/rejected until its seq exceeds the mark.
- **Persistent sequence state / explicit controller-instance identity** is future work, not part of this task.

## Residual limitations

- `uint32_t` / 24-bit fault-seq wrap is effectively unreachable for this single-instance, one-PROTECT-per-EP design; a wrap-aware comparison would be needed for very long-lived controllers with billions of faults.
- The state-machine ordering tests inject pulses directly (dedicated test driver); the real `rt_controller` emits one PROTECT per latched fault per process lifetime, so it cannot itself produce the multi-fault interleavings the harness covers.

## Stop condition

Sprint 1.5.2 is complete and presented for review. No commit/push/deploy performed. No Sprint 2 work started, no new product process, no policy engine/audit recorder/Godot/UI/network.
