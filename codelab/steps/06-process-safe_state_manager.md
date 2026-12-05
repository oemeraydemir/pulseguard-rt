# Step 6 — Process: `safe_state_manager` (latched protective authority)

`safe_state_manager` is the third process and the **independent protective
authority**: it receives `PROTECT` / `CLEAR` pulses from the controller and
maintains a latched safe state. It is the process where the distinction
between **observation** (CLEAR) and **action** (RESET) is made explicit.

Source: [`code/safe_state_manager.c`](../code/safe_state_manager.c)

---

## 6.1 State machine

```
   NORMAL  --first valid PROTECT-->  SAFE_STATE_ACTIVE
      ^                                  |
      |  RESET accepted (condition       |  RESET attempted while
      |  confirmed clear)                |  fault still active
      +----------------------------------+  -> REJECTED, stays latched
```

The states are `ST_NORMAL` and `ST_SAFE_ACTIVE`. `ST_RESET_REJECTED` is an
event/response label; the machine never persists in it.

---

## 6.2 CLEAR is an observation, not a reset

A `CLEAR` pulse only records that the controller saw the *condition* go away.
It sets the internal `condition_cleared` flag. It never changes the state.
Recovery of normal operation requires an explicit RESET. From the live demo
transcript:

```
[safe] CLEAR observed at 6105 ms - fault seq 1 matches active fault;
       condition_cleared=true; state UNCHANGED (SAFE_STATE_ACTIVE)
```

---

## 6.3 Freshness and monotonic high-water mark

- Every fault event carries a **fault sequence number**.
- A `CLEAR` is accepted only when its fault sequence **matches the currently
  active fault** (stale/duplicate/mismatched CLEARs are ignored).
- A `PROTECT` is accepted as a new fault only when its sequence is **strictly
  greater** than the persistent high-water mark `highest_fault_seq`.
  Equal => duplicate (ignored); lower => stale (rejected).
- The high-water mark **survives RESET**, so a stale/duplicate PROTECT from a
  previous fault episode is still rejected after a RESET, while a genuinely
  newer fault is accepted.

---

## 6.4 RESET is a separate, explicit action

RESET is delivered as the `SIGUSR1` signal:

```bash
kill -USR1 <pid>
```

The transition out of the latched safe state happens **only** when:

```
state == SAFE_STATE_ACTIVE && condition_cleared
```

From the live demo transcript:

```
[safe] RESET requested at 5039 ms (state=SAFE_STATE_ACTIVE; last_CLEAR_obs=0 ms)
[safe] RESET REJECTED: condition still active (MISSED_HEARTBEAT) - staying
       latched in SAFE_STATE_ACTIVE (fault seq 1)

[safe] RESET requested at 7052 ms (last_CLEAR_obs=6105 ms)
[safe] RESET ACCEPTED -> NORMAL (condition cleared; high-water 1 unchanged)
```

---

## 6.5 Educational simplification (important)

The production manager also commands a virtual actuator (`SAFE_STOP` /
`RESUME`) and waits for the actuator's ACK before releasing the latch. **This
educational version omits that actuator handshake**: an accepted RESET returns
to `NORMAL` directly once the clear is observed.

This means the demo proves the protective *decision* logic, but it does
**not** model actuator acknowledgement and must never be read as proof of a
physical stop.

---

## 6.6 Build

```bash
qcc -O2 -Wall -o safe_state_manager safe_state_manager.c
```

---

## 6.7 What to observe

On the first valid PROTECT:

```
[safe] *** SAFE STATE ACTIVATED: MISSED_HEARTBEAT (fault seq 1; high-water 1)
       at 3652 ms (tick 74)
```

Next: [Step 7 — build and deploy](07-build-and-deploy.md).
