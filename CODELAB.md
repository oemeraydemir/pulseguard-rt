# PulseGuard RT — Codelab: Build an Independent Protective Path on QNX 8.0

This Codelab is a **standalone, educational** guide to building and running
three separate QNX processes that together form an **independent protective
path** for a robotic-cell application:

```
  sensor_sim  --heartbeat pulses-->  rt_controller  --PROTECT/CLEAR pulses-->  safe_state_manager
```

You will learn how to build, deploy, and observe these processes on a real
QNX 8.0.0 guest, and how a fault is detected, a protective state is latched,
the condition is cleared, and an explicit reset is handled.

---

## Table of contents

| Step | File | What you build / learn |
|------|------|------------------------|
| 1 | [`codelab/steps/01-environment-setup.md`](codelab/steps/01-environment-setup.md) | Prerequisites: QNX SDP 8.0, guest VM, toolchain, project layout |
| 2 | [`codelab/steps/02-qnx-ipc-primer.md`](codelab/steps/02-qnx-ipc-primer.md) | QNX IPC: named channels, non-blocking pulses |
| 3 | [`codelab/steps/03-heartbeat-encoding.md`](codelab/steps/03-heartbeat-encoding.md) | Wire format: packing seq / status / sensor value into a pulse |
| 4 | [`codelab/steps/04-process-sensor_sim.md`](codelab/steps/04-process-sensor_sim.md) | `sensor_sim`: the heartbeat producer |
| 5 | [`codelab/steps/05-process-rt_controller.md`](codelab/steps/05-process-rt_controller.md) | `rt_controller`: the watchdog and fault detector |
| 6 | [`codelab/steps/06-process-safe_state_manager.md`](codelab/steps/06-process-safe_state_manager.md) | `safe_state_manager`: the latched protective authority |
| 7 | [`codelab/steps/07-build-and-deploy.md`](codelab/steps/07-build-and-deploy.md) | Cross-compile with `qcc` and deploy to the guest |
| 8 | [`codelab/steps/08-run-demo.md`](codelab/steps/08-run-demo.md) | Run the reproducible end-to-end demo and interpret the output |
| 9 | [`codelab/steps/09-fault-injection-exercises.md`](codelab/steps/09-fault-injection-exercises.md) | Exercises: dropout, out-of-bounds, recovery, reset |
| 10 | [`codelab/steps/10-validation-and-evidence.md`](codelab/steps/10-validation-and-evidence.md) | How evidence is labeled and reproduced |
| 11 | [`codelab/steps/11-next-steps.md`](codelab/steps/11-next-steps.md) | Limitations, QNX-specific gotchas, safety boundaries, and next steps |

---

## Quickstart

```bash
# 1. Build the three processes (needs the QNX SDP toolchain on PATH or QNX_BASE set)
./codelab/scripts/build.sh

# 2. Build, deploy to the guest, and run the deterministic demo
GUEST=root@192.168.56.103 ./codelab/scripts/run_demo.sh
```

See [step 07](codelab/steps/07-build-and-deploy.md) and
[step 08](codelab/steps/08-run-demo.md) for details.

---

## What the demo proves

The reproducible demo runs the full path and demonstrates all of the
following, on a live QNX 8.0.0 guest:

1. **Heartbeat production** — `sensor_sim` emits periodic pulses.
2. **Monotonic sequence validation** — `rt_controller` rejects duplicate/stale
   sequences.
3. **Watchdog detection** — after `watchdog_miss` consecutive missed beats, the
   controller declares a fault.
4. **Independent protective manager** — `safe_state_manager` is a separate
   process that latches a protective state.
5. **Latched protective state** — once activated, the safe state does **not**
   clear by itself when the sensor recovers.
6. **CLEAR is an observation, not a reset** — the controller's CLEAR marks the
   author clear; it does not change the state machine.
7. **RESET is a separate, explicit action** — delivered via `SIGUSR1`.
8. **RESET is rejected while the fault is active.**
9. **RESET is accepted only after the condition has been confirmed clear.**
10. **A reproducible end-to-end demo** with a captured transcript.

---

## Evidence labels used in this Codelab

| Label | Meaning |
|-------|---------|
| `EXECUTION-TESTED` | Verified by executing the real binaries on the live QNX guest |
| `SOURCE-VERIFIED` | Verified by inspecting the source files |
| `PROPOSED` | Suggested but not executed here |
| `UNVERIFIED` | Not yet verified |
| `NOT RUN` | Explicitly not performed in this environment |

The build and demo in this Codelab are **`EXECUTION-TESTED`** on a QNX
8.0.0 guest (see [step 08](codelab/steps/08-run-demo.md) for the transcript).

---

## Safety and scope boundaries (please read)

This Codelab is an **educational** exercise. It is **not** a safety-certified
system. Specifically:

- **No certification claims.** This material does not claim SIL certification,
  IEC 61508 / ISO 13849 compliance, or any other functional-safety standard.
- **Not production safety hardware/software.** This is a teaching example, not
  a deployable robot safety system.
- **No physical robot safety.** It does not stop a physical robot. The
  "safe state" is a software state in a simulation.
- **No hard real-time guarantee.** Timing observations on a VirtualBox guest
  are relative to that VM and are not evidence of hard real-time behavior on
  production hardware.
- **Fault detection ≠ proof of physical stop.** This example detects a fault
  and activates a protective state. It does not prove a physical actuator
  stopped. The educational `safe_state_manager` omits the actuator
  command/ACK handshake entirely (see
  [codelab/README.md](codelab/README.md)).
- **CLEAR ≠ RESET.** A CLEAR is only an observation that the *condition* is
  gone. Recovery of normal operation requires an explicit RESET.

---

## Project layout

```
pulseguard-rt/
├── CODELAB.md                  <-- this index
├── codelab/
│   ├── README.md               README for the Codelab (structure + simplifications)
│   ├── code/
│   │   ├── prt_proto.h         shared wire-format header
│   │   ├── sensor_sim.c        heartbeat producer
│   │   ├── rt_controller.c     watchdog / fault detector
│   │   └── safe_state_manager.c  latched protective authority
│   ├── scripts/
│   │   ├── build.sh            cross-compile the three processes
│   │   └── run_demo.sh         build + deploy + run the demo
│   └── steps/
│       ├── 01-environment-setup.md
│       ├── ... (through 11-next-steps.md)
└── ... (production sources live under src/ etc. — untouched)
```

The Codelab code is **standalone**: it compiles independently and does not
depend on the production `src/` sources. Production files were not modified.
