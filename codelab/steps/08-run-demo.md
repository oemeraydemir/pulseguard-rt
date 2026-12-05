# Step 8 — Run the reproducible demo

This step runs the full protective path on the live QNX guest and explains the
captured output.

---

## 8.1 The demo script

[`scripts/run_demo.sh`](../scripts/run_demo.sh) builds, deploys, and runs a
deterministic guest-side driver:

```bash
GUEST=root@192.168.56.103 ./codelab/scripts/run_demo.sh
```

The guest driver:

- Cleans up any stale processes.
- Starts `safe_state_manager` (T0), `rt_controller` (T0+1), and
  `sensor_sim` (T0+2).
- Sensor schedule: dropout at `t=1500 ms`, resume at `t=4000 ms`, stop at
  `t=6000 ms`.
- Sends **RESET #1** at wall T0+5 (fault still active) → expected REJECTED.
- Sends **RESET #2** at wall T0+7 (condition cleared) → expected ACCEPTED.
- Captures and prints the three process logs.

---

## 8.2 The live transcript (EXECUTION-TESTED)

The following is a real, captured run on **QNX 8.0.0** (`192.168.56.103`,
x86_64). It was produced by running the binaries built from the code in this
Codelab. (Log lines have been trimmed to the salient ones for readability; the
full stream follows the same pattern.)

### sensor_sim

```
[sim] connected to controller 'prt_ctl' coid=1073741825; period=100ms
[sim] fault_after=1500ms oob_after=-1ms resume_after=4000ms duration=6000ms
[sim] hb seq=0 t=0ms val=0
[sim] hb seq=1 t=102ms val=1
...
[sim] *** FAULT INJECT: sensor dropout at 1502 ms
[sim] (no heartbeat sent — dropout active)
...
[sim] *** resume: sensor healthy again at 4002 ms
[sim] hb seq=15 t=4002ms val=15
...
[sim] duration reached, stopping cleanly
[sim] done: sent=35 heartbeat pulses
```

### rt_controller

```
[ctl] attached 'prt_ctl' chid=1; period=50ms watchdog_miss=3
[ctl] hb ok seq=0 val=0 at 1052 ms
...
[ctl] FAULT DETECTED: missed 3 consecutive heartbeats (watchdog) at 2602 ms
[ctl] sent PROTECT(missed-hb) pulse
[ctl] hb ok seq=15 val=15 at 5053 ms
[ctl] Local fault remains latched despite sensor recovery - sending CLEAR
      (independence; not returning to normal)
[ctl] sent CLEAR pulse
```

### safe_state_manager

```
[safe] attached 'prt_safe' chid=1; state machine armed
[safe] *** SAFE STATE ACTIVATED: MISSED_HEARTBEAT (fault seq 1; high-water 1)
       at 3652 ms (tick 74)
[safe] RESET requested at 5039 ms (tick 102; state=SAFE_STATE_ACTIVE;
       last_CLEAR_obs=0 ms)
[safe] RESET REJECTED: condition still active (MISSED_HEARTBEAT) - staying
       latched in SAFE_STATE_ACTIVE (fault seq 1)
[safe] CLEAR observed at 6105 ms (tick 123) - fault seq 1 matches active fault;
       condition_cleared=true; state UNCHANGED (SAFE_STATE_ACTIVE)
[safe] RESET requested at 7052 ms (tick 142; state=SAFE_STATE_ACTIVE;
       last_CLEAR_obs=6105 ms)
[safe] RESET ACCEPTED -> NORMAL (condition cleared; high-water 1 unchanged)
```

---

## 8.3 Reading the transcript

1. **Normal operation**: the controller checks each heartbeat
   (`hb ok seq=...`).
2. **Fault**: at `2602 ms` the watchdog declares `FAULT DETECTED: missed 3
   consecutive heartbeats`.
3. **Safe state activation**: the manager logs
   `SAFE STATE ACTIVATED: MISSED_HEARTBEAT`.
4. **First RESET (while fault active)** at `5039 ms` → `RESET REJECTED:
   condition still active`.
5. **CLEAR (observation only)** at `6105 ms` → `condition_cleared=true; state
   UNCHANGED`.
6. **Second RESET (after clear)** at `7052 ms` → `RESET ACCEPTED -> NORMAL`.

This demonstrates the complete normal → fault → safe-state → clear → reset
cycle.

---

## 8.4 Exit / shutdown

The demo driver exits with status 0. All three processes are cleaned up with
`slay`. Afterward the named channels `prt_ctl` and `prt_safe` are absent from
`/dev/name/local/`, confirming a clean shutdown.

Next: [Step 9 — fault-injection exercises](09-fault-injection-exercises.md).
