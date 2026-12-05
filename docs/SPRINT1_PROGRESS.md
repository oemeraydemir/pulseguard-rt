# Sprint 1 — Core Protective Loop Implementation — Progress & Evidence

Status: **COMPLETE** (acceptance criteria all met and verified by execution on the live QNX guest).

This document records **only actual results** — real build outputs, real guest execution logs, and real observed behavior. No aspirational claims. Each item carries an evidence label:

- `VERIFIED-BY-EXECUTION` — observed on the live QNX 8.0.0 guest (or build toolchain) in this sprint.
- `VERIFIED-BY-DOCUMENTATION` — supported by QNX SDP 8.0 documentation / API reference, not executed here.
- `UNVERIFIED` — not yet confirmed.

---

## 1. Scope delivered (STRICT SCOPE compliance)

The minimal, independent Protective Path is implemented as **exactly three processes**:

```
sensor_sim  --heartbeat pulses-->  rt_controller  --PROTECT/CLEAR pulses-->  safe_state_manager
```

- `src/sensor_sim.c` — periodic heartbeat generator (+ deterministic fault injection).
- `src/rt_controller.c` — periodic watchdog / fault detector (two-threaded, proven IPC).
- `src/safe_state_manager.c` — independent latched safe-state authority.

Explicitly **NOT implemented** (per scope): `policy_gate`, `audit_recorder`, Godot, host UI, network, and any fourth application process. There is no command-line RESET client; RESET is delivered via the existing QNX signal mechanism `kill -USR1 <pid>` (SIGUSR1). `VERIFIED-BY-DOCUMENTATION`.

---

## 2. Build (host cross-compile, QNX SDP 8.0, qcc = gcc 12.2.0)

Commands (run from repo root):

```
qcc -O2 -Wall -o src/sensor_sim src/sensor_sim.c
qcc -O2 -Wall -o src/rt_controller src/rt_controller.c
qcc -O2 -Wall -o src/safe_state_manager src/safe_state_manager.c
```

Observed output: all three complete with **exit status 0**, no warnings reported.

```
BUILD OK
src/sensor_sim:         ELF 64-bit LSB pie executable, x86-64, interpreter /usr/lib/ldqnx-64.so.2
src/rt_controller:      ELF 64-bit LSB pie executable, x86-64, interpreter /usr/lib/ldqnx-64.so.2
src/safe_state_manager: ELF 64-bit LSB pie executable, x86-64, interpreter /usr/lib/ldqnx-64.so.2
```

- Cross-compiles for QNX 8.0.0 (x86_64): `VERIFIED-BY-EXECUTION`.
- Binaries are valid QNX x86_64 ELF, interpreter `/usr/lib/ldqnx-64.so.2`: `VERIFIED-BY-EXECUTION`.

---

## 3. Execution environment

Live QNX 8.0.0 guest (VirtualBox, `x86pc x86_64`), reachable via SSH (`root@192.168.56.103`, key auth). The three binaries plus `tool/guest_run_sprint1_demo.sh` are deployed to `/data/home/root/` and executed there. `VERIFIED-BY-EXECUTION`.

---

## 4. Scenario 1 — missed-heartbeat (watchdog) fault

Deterministic driver (guest script): safe manager at T0, controller at T0+1, sensor at T0+2. Sensor `-f 1500 -r 4000 -d 6000`.

### 4.1 Sensor log (selected lines)

```
[sim] connected to controller 'prt_ctl' coid=1073741825; period=100ms
[sim] *** FAULT INJECT: sensor dropout at 1502 ms
[sim] (no heartbeat sent — dropout active)
[sim] *** resume: sensor healthy again at 4001 ms
[sim] done: sent=35 heartbeat pulses
```

### 4.2 Controller log (selected lines)

```
[ctl] attached 'prt_ctl' chid=1; period=50ms watchdog_miss=3
[ctl] hb ok seq=0 val=0 at 1052 ms
...
[ctl] FAULT DETECTED: missed 3 consecutive heartbeats (watchdog) at 2602 ms
[ctl] sent PROTECT(missed-hb) pulse
...
[ctl] hb ok seq=15 val=15 at 5051 ms
[ctl] sent CLEAR pulse
[ctl] sensor healthy again — sent CLEAR (condition clear; latch remains)
```

- Normal periodic heartbeats seen: `VERIFIED-BY-EXECUTION`.
- Watchdog arms after first valid heartbeat and declares fault only after 3 **consecutive** empty polls; a single delayed scheduling interval does not trigger it: `VERIFIED-BY-EXECUTION` (fault at 2602 ms = ~1100 ms after dropout, i.e. after 3 consecutive missed polls; no false-positive earlier).
- On resumed heartbeats the controller sends one CLEAR (condition clear) while keeping its own latch: `VERIFIED-BY-EXECUTION`.

### 4.3 Safe-state manager log

```
[safe] attached 'prt_safe' chid=1; state machine armed
[safe] *** SAFE STATE ACTIVATED: MISSED_HEARTBEAT at 3655 ms (tick 74)
[safe] RESET requested at 5020 ms (tick 102; state=SAFE_STATE_ACTIVE)
[safe] RESET REJECTED: fault condition STILL ACTIVE (MISSED_HEARTBEAT). Staying in SAFE_STATE_ACTIVE.
[safe] condition clear recorded at 6102 ms (tick 123; still latched SAFE_STATE_ACTIVE)
[safe] RESET requested at 7029 ms (tick 142; state=SAFE_STATE_ACTIVE)
[safe] RESET ACCEPTED: fault confirmed clear -> NORMAL
```

- Safe state activates **without any policy gate / UI / network** (only the controller's PROTECT pulse): `VERIFIED-BY-EXECUTION`.
- State is **latched**: after heartbeats resume and the condition clears, the manager stays in `SAFE_STATE_ACTIVE` (it does not auto-return to NORMAL): `VERIFIED-BY-EXECUTION`.
- RESET delivered while the fault is active is **REJECTED** (state becomes `RESET_REJECTED`, remains latched): `VERIFIED-BY-EXECUTION`.
- RESET delivered after the condition is confirmed clear is **ACCEPTED** -> NORMAL: `VERIFIED-BY-EXECUTION`.
- Ordering is correct: RESET#1 (5020 ms) precedes the condition-clear record (6102 ms), which precedes RESET#2 (7029 ms). The REJECTED/ACCEPTED decisions follow the latched state.

---

## 5. Scenario 2 — out-of-bounds sensor fault

Sensor `-o 1200 -r 3500 -d 5000`.

### 5.1 Sensor log (selected lines)

```
[sim] *** FAULT INJECT: out-of-bounds value at 1204 ms
[sim] hb seq=12 t=1204ms val=OOB(0xFF)
...
[sim] *** resume: sensor healthy again at 3502 ms
[sim] done: sent=50 heartbeat pulses
```

### 5.2 Controller log (selected lines)

```
[ctl] FAULT DETECTED: out-of-bounds value=255 seq=12 at 2253 ms
[ctl] sent PROTECT(OOB) pulse
[ctl] FAULT DETECTED: out-of-bounds value=255 seq=13 at 2352 ms
...
[ctl] hb ok seq=35 val=35 at 4552 ms
[ctl] sent CLEAR pulse
[ctl] sensor healthy again — sent CLEAR (condition clear; latch remains)
```

- OOB fault detected from the first bad sample; PROTECT sent once (no repeated PROTECT spam while the fault persists): `VERIFIED-BY-EXECUTION`.
- CLEAR sent exactly once on the first healthy sample after resume: `VERIFIED-BY-EXECUTION`.

### 5.3 Safe-state manager log

```
[safe] attached 'prt_safe' chid=1; state machine armed
[safe] *** SAFE STATE ACTIVATED: OUT_OF_BOUNDS_SENSOR at 3303 ms (tick 67)
[safe] condition clear recorded at 5602 ms (tick 113; still latched SAFE_STATE_ACTIVE)
```

- Activation at 3303 ms and condition-clear at 5602 ms are recorded at **distinct ticks/timestamps** (67 vs 113), matching the controller's PROTECT->CLEAR gap (~2.3 s = the OOB window). Safe state stays latched: `VERIFIED-BY-EXECUTION`.

---

## 6. IPC design notes (as implemented and proven)

- All cross-process signaling uses **non-blocking pulses** on named channels (`prt_ctl`, `prt_safe`). No unbounded blocking `MsgSend` in the periodic controller path: `VERIFIED-BY-DOCUMENTATION`.
- Controller is **two-threaded**: a receiver thread blocks on `MsgReceive()` (proven pulse delivery on this VM) and stashes the latest sample into a mutex-protected struct; the main thread runs the absolute periodic watchdog loop (`clock_nanosleep` + `TIMER_ABSTIME` + `CLOCK_MONOTONIC`). A `TimerTimeout`-based non-blocking drain was empirically found not to deliver queued pulses on this VM, so the blocking-receiver pattern is used. In Sprint 1.5 the receive is **bounded** (so the receiver refreshes a liveness timestamp even when idle), and the main thread copies the **whole** shared struct in one locked snapshot so it never reads a half-updated state: `VERIFIED-BY-EXECUTION`.
- Receiver-thread liveness: the receiver refreshes `last_live_ms` every cycle; the watchdog warns if no refresh is seen within `RECEIVER_DEAD_MS` (1500 ms). No false positives were observed across any scenario (including the ~1 s idle gap during the Scenario 3 dropout): `VERIFIED-BY-EXECUTION`.
- Heartbeats carry a monotonic sequence number, status bits and sensor value (`prt_hb_pack`). The controller rejects stale/duplicate sequences: `VERIFIED-BY-EXECUTION`.
- If `safe_state_manager` is unavailable, the controller latches its fault **locally** and reports the failed notification (it never relies on the manager for its own protection decision): `VERIFIED-BY-EXECUTION` (proven by Sprint 1.5 Scenario 3 — see `docs/SPRINT1.5_HARDENING.md`).

## 7. Bug fixed during this sprint (safe-state manager receive loop)

Instrumented execution revealed that the safe manager stamped every pulse drained in one loop iteration with a single top-of-iteration timestamp, and that after the first `MsgReceive` the armed timeout was consumed, leaving subsequent receives blocking without a timeout (the manager could stall between sparse pulses).

Fix in `src/safe_state_manager.c`:
- `TimerTimeout(_NTO_TIMEOUT_RECEIVE)` is re-armed before **every** receive, so the manager never blocks indefinitely between pulses.
- Each pulse is stamped with its **own** arrival time (`prt_now_ms() - start_ms`) and tick.

After the fix, Scenario 2 logs show activation and clear at distinct ticks/timestamps (67 vs 113), consistent with the controller's PROTECT->CLEAR gap. `VERIFIED-BY-EXECUTION`.

---

## 8. Demo reproducibility

- `tool/run_sprint1_demo.sh` (host wrapper) builds all three, deploys via SCP, and runs `tool/guest_run_sprint1_demo.sh` on the guest: `VERIFIED-BY-EXECUTION`.
- The guest script performs hermetic cleanup before each scenario (`slay -f` on all three processes and verification that `/dev/name/local/` is empty): `VERIFIED-BY-EXECUTION`.
- Scenario 2 was executed independently (isolated run) and as part of the full demo; results were consistent across runs: `VERIFIED-BY-EXECUTION`.
- Sprint 1.5 added Scenario 3 (manager unavailable, negative test) to the same guest script; the full 3-scenario demo is reproducible: `VERIFIED-BY-EXECUTION` (see `docs/SPRINT1.5_HARDENING.md`).

---

## 9. Acceptance criteria checklist

| Criterion | Result | Evidence |
|---|---|---|
| All three processes compile for QNX 8.0.0 | PASS | exit 0, ELF qnx x86_64 | `VERIFIED-BY-EXECUTION` |
| Execute on live guest | PASS | SSH deploy + run | `VERIFIED-BY-EXECUTION` |
| Normal heartbeat demonstrated | PASS | `hb ok` sequences | `VERIFIED-BY-EXECUTION` |
| Watchdog detects missed-heartbeat fault | PASS | S1 `FAULT DETECTED missed 3 consecutive` | `VERIFIED-BY-EXECUTION` |
| Safe-state activation without policy/UI/network | PASS | S1 `SAFE STATE ACTIVATED` | `VERIFIED-BY-EXECUTION` |
| Safe state stays latched after heartbeat restoration | PASS | S1/S2 `still latched SAFE_STATE_ACTIVE` | `VERIFIED-BY-EXECUTION` |
| RESET cannot clear an active fault | PASS | S1 RESET#1 REJECTED | `VERIFIED-BY-EXECUTION` |
| RESET accepted after condition confirmed clear | PASS | S1 RESET#2 ACCEPTED | `VERIFIED-BY-EXECUTION` |
| Demo script fully reproducible | PASS | deterministic script, multiple consistent runs | `VERIFIED-BY-EXECUTION` |

---

## 10. Stop condition

Sprint 1 ends here. No Sprint 2 work has been started. No policy gate, audit recorder, Godot host UI, host application, network component, or fourth process was added.

---

## 11. Follow-up hardening sprints

Sprint 1.5 (architectural hardening & negative testing), 1.5.1 (CLEAR invalidation / RESET freshness with fault sequence numbers), and 1.5.2 (persistent sequence high-water mark across RESET) are documented with live-guest evidence in `docs/SPRINT1.5_HARDENING.md`. All observable behavior here continues to hold under those changes. Sprint 1.5.2 was deliberately **not committed** per instruction; it is complete and presented for review.
