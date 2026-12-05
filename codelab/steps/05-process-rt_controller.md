# Step 5 — Process: `rt_controller` (watchdog and fault detector)

`rt_controller` is the middle of the protective path. It receives heartbeats,
validates them, runs a watchdog, and — when it detects a fault — sends a
`PROTECT` pulse to `safe_state_manager`. It also sends a `CLEAR` pulse once
the healthy condition returns.

Source: [`code/rt_controller.c`](../code/rt_controller.c)

---

## 5.1 Two-thread design

- **Receiver thread**: does a bounded `MsgReceive` (refreshed every
  `RECEIVER_LIVE_PERIOD_MS` = 500 ms), validates the pulse, and stores the
  latest raw sample in a mutex-protected struct. It also refreshes a liveness
  timestamp every cycle.
- **Main (watchdog) thread**: runs the absolute periodic loop, takes one
  consistent snapshot of the shared struct, and applies the validation/watchdog
  logic.

The snapshot-in-one-lock pattern means the watchdog can never see a
half-updated sample.

---

## 5.2 Watchdog logic (no false positives)

- **Arms only after the first valid heartbeat** — avoids a startup race.
- Counts **consecutive** ticks with no new valid heartbeat; a fault is
  declared only when this reaches `watchdog_miss` (default 3). A single
  delayed scheduling interval never triggers it.
- **Duplicate/stale sequences are rejected** (not counted as valid).

---

## 5.3 Fault detection

Two fault reasons are modeled:

| Reason | Code | Trigger |
|--------|------|---------|
| Missed heartbeat | `PRT_REASON_MISSED_HB` (1) | `watchdog_miss` consecutive empty polls |
| Out-of-bounds | `PRT_REASON_OOB` (2) | a sample is `> PRT_SENSOR_VALUE_MAX` or lacks the valid bit |

On fault, the controller:

1. **Latches its own fault state** (stays latched even after the sensor
   recovers).
2. Sends a `PROTECT` pulse carrying a packed fault record
   `(fault_seq, reason)` to `safe_state_manager`.

---

## 5.4 Latching and CLEAR

When healthy heartbeats resume, the controller does **not** return to normal by
itself. It sends a `CLEAR` pulse so the manager knows the *condition* is clear
— but the manager still requires an explicit RESET:

```
[ctl] Local fault remains latched despite sensor recovery - sending CLEAR
      (independence; not returning to normal)
[ctl] sent CLEAR pulse
```

---

## 5.5 Receiver-liveness monitoring

The watchdog also checks that the receiver thread is alive. The receiver
refreshes `last_live_ms` at least every 500 ms; if no refresh is seen for more
than `RECEIVER_DEAD_MS` (1500 ms), the watchdog warns that the receiver thread
appears dead.

---

## 5.6 Command-line options

```
-n NAME   our named channel (default prt_ctl)
-s NAME   safe_state_manager named channel (default prt_safe)
-p MS     loop period in ms (default 50)
-m N      watchdog: consecutive empty polls to fault (default 3)
-h        help
```

---

## 5.7 Build

```bash
qcc -O2 -Wall -o rt_controller rt_controller.c
```

---

## 5.8 What to observe

A normal run shows the controller accepting each heartbeat:

```
[ctl] attached 'prt_ctl' chid=1; period=50ms watchdog_miss=3
[ctl] hb ok seq=0 val=0 at 1052 ms
```

When the sensor drops out, the watchdog faults:

```
[ctl] FAULT DETECTED: missed 3 consecutive heartbeats (watchdog) at 2602 ms
[ctl] sent PROTECT(missed-hb) pulse
```

Next: [Step 6 — safe_state_manager](06-process-safe_state_manager.md).
