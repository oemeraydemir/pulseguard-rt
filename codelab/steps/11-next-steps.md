# Step 11 — Next steps, limitations, and safety boundaries

---

## 11.1 What you built

Three separate QNX processes that form an independent protective path:

- `sensor_sim` — heartbeat producer with deterministic fault injection.
- `rt_controller` — watchdog / fault detector (two threads, monotonic
  sequence validation, receiver-liveness monitoring).
- `safe_state_manager` — latched protective authority with CLEAR-as-observation
  and RESET-as-explicit-action, guarded by a monotonic high-water mark.

---

## 11.2 Limitations of this Codelab

1. **No actuator handshake.** The educational manager omits the production
   `SAFE_STOP` / `RESUME` + ACK exchange. Therefore:
   - RESET returns to `NORMAL` directly once the condition is clear.
   - The demo never proves a physical stop and never models actuator
     acknowledgement.
2. **No telemetry / query interface.**
3. **No virtual cell / PLC simulation.**
4. **No fault-sequence wrap recovery** (exhausted sequences are refused until
   restart).
5. **Timing is simulation/VM-relative**, not hard real-time.

---

## 11.3 QNX-specific gotchas

These are the pitfalls that tripped us up while building this Codelab. They are
documented in full where they first appear; this section is a quick index.

- **Kernel pulses.** `MsgReceive` can deliver `_PULSE_CODE_DISCONNECT`
  (remote end closed) and `_PULSE_CODE_UNBLOCK` (a blocked client timed out)
  into the same buffer. Every receiver must handle `_PULSE_CODE_DISCONNECT`
  — see [Step 2, §2.3](02-qnx-ipc-primer.md#23-kernel-pulses-you-must-handle).
- **Unbounded receive.** Plain `MsgReceive` can block forever. Use
  `TimerTimeout` with `SIGEV_UNBLOCK_INIT` for a bounded receive — see
  [Step 2, §2.4](02-qnx-ipc-primer.md#24-bounded-receive-via-timertimeout).
- **Whole-second sleeps.** The QNX shell sleeps in whole seconds only, so the
  demo driver uses integer-second delays — see [Step 8](08-run-demo.md).
- **`Resource busy` on overwrite.** Overwriting an in-use executable with
  `scp` can fail with `dest open ... Failure` / `Resource busy`. Use the
  `ssh` + `cat` transfer (as `run_demo.sh` does) — see
  [Step 7, §7.2](07-build-and-deploy.md#72-deploying-to-the-guest).
- **Fresh output directory invisibility.** On some restricted filesystems a
  brand-new directory is not immediately visible to the native QNX linker, so
  the first build into it can fail. The default `codelab/bin` is shipped
  pre-created; `build.sh` also verifies the directory, retries once, and
  checks each binary is non-empty — see [Step 7, §7.1](07-build-and-deploy.md#71-the-build-script).

---

## 11.4 Safety boundaries (what this is NOT)

- **Not SIL-certified**, **not IEC 61508 / ISO 13849 compliant**, and no
  other functional-safety claim.
- **Not production safety hardware/software.**
- **Not physical robot safety.** The "safe state" is a software state in a
  simulation.
- **Fault detection ≠ proof of physical stop.** Activation of the protective
  state is a software decision; it does not assert that an actuator stopped.
- **No hard real-time guarantee.**

---

## 11.5 Ideas to explore

- Make the manager **command a simulated actuator and await an ACK** (the
  production pattern) before finalizing RESET — this is the main gap you can
  close to move toward the production architecture.
- Add a content telemetry bridge to observe manager state across processes.
- Stress the watchdog with different periods and miss thresholds.
- Add fault-sequence wrap handling for very long runs.

---

## 11.6 Where production code lives

The production PulseGuard RT sources live under `src/` in the repository root
(e.g. `src/sensor_sim.c`, `src/rt_controller.c`, `src/safe_state_manager.c`,
`src/prt_proto.h`). This Codelab's code is a standalone educational copy; it
does not modify or depend on those files.

---

## 11.7 The one-page summary

| Question | Answer |
|----------|--------|
| How does a fault get detected? | Controller watchdog counts consecutive missed beats, or flags an out-of-bounds sample |
| What happens on fault? | Controller latches and sends `PROTECT`; manager enters `SAFE_STATE_ACTIVE` |
| Does the safe state auto-clear? | No — it stays latched |
| What does `CLEAR` do? | Records that the condition is gone (observation only) |
| What does `RESET` do? | Explicit action; accepted only after the condition is confirmed clear |
| Why a high-water mark? | Rejects stale/duplicate fault records, even across a RESET |

You have completed the PulseGuard RT Codelab. Thank you for following along.
