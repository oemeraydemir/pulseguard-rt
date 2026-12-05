# PulseGuard RT Codelab — README

This directory contains a **standalone, educational** implementation of an
independent protective path for QNX 8.0, consisting of three separate
processes:

```
  sensor_sim  --heartbeat pulses-->  rt_controller  --PROTECT/CLEAR pulses-->  safe_state_manager
```

Start at the top-level [`../CODELAB.md`](../CODELAB.md) for the full tutorial.

---

## What is in this directory

| Path | Contents |
|------|----------|
| `code/prt_proto.h` | Shared wire-format header (channels, pulse codes, heartbeat + fault encoding, helpers) |
| `code/sensor_sim.c` | Periodic heartbeat producer with deterministic fault injection |
| `code/rt_controller.c` | Two-thread watchdog / fault detector (receiver + main) |
| `code/safe_state_manager.c` | Latched protective state machine (CLEAR observation / RESET action) |
| `scripts/build.sh` | Cross-compiles the three processes with the QNX `qcc` toolchain |
| `scripts/run_demo.sh` | Builds, deploys to the guest, and runs the deterministic demo |
| `steps/01…11` | Step-by-step tutorial |

---

## Relationship to the production code

This Codelab is an **educational adaptation** of the production PulseGuard RT
sources (which live under `src/`). It was written to be **self-contained** and
**independently compilable**: it does not `#include` or depend on any
production file, and it does not modify production code.

### Documented simplifications

The educational implementation intentionally omits or simplifies the following
(so the tutorial stays focused on the protective-path core):

1. **No actuator command/ACK handshake.** The production `safe_state_manager`
   commands a virtual actuator (`SAFE_STOP` / `RESUME`) and waits for the
   actuator's ACK before releasing the latch. The educational manager omits
   this entirely: an accepted RESET returns to `NORMAL` directly once the
   condition is observed clear. **This means the educational demo never proves
   a physical stop and never models actuator acknowledgement** — a derived
   simulation of the protective *decision* path only.
2. **No telemetry bridge / query interface.** The `prt_state_query_t`
   observability query and the telemetry transport are not included.
3. **No virtual cell / PLC simulation.** `prt_cell` channel and the cell
   actuator are not part of this Codelab.
4. **Fixed timing defaults.** Watchdog miss count, periods, and the absolute
   periodic loop are simplified to fixed defaults (overridable by flags).
5. **No fault-sequence wrap recovery.** Like the production code, sequences
   that exhaust their field width are simply refused until restart; there is
   no wrap-around recovery.

Nothing here should be treated as identical to the production system. The
Codelab demonstrates the *educational* protective-path concept; production
semantics may differ in the omitted areas above.

---

## Safety boundary

This is a teaching example, not a certified system. It is not SIL-certified,
not IEC 61508 / ISO 13849 compliant, not a physical robot safety device, and
it provides no hard real-time guarantee. A fault detection / protective-state
activation / condition clearance / explicit reset in this demo does **not**
prove that any physical actuator stopped.

---

## Build and run

```bash
# Build the three processes (needs QNX SDP 8.0; qcc must be on PATH or QNX_BASE set)
./scripts/build.sh

# Build + deploy + run the deterministic demo on the guest
GUEST=root@192.168.56.103 ./scripts/run_demo.sh
```

See `steps/07-build-and-deploy.md` and `steps/08-run-demo.md`.

---

## Evidence

The build and demo in this Codelab were executed on a **QNX 8.0.0** guest
(`192.168.56.103`, x86_64) using `qcc` (GCC 12.2.0) from the QNX SDP 8.0.0.
The captured transcript is shown in `steps/08-run-demo.md` and is labeled
`EXECUTION-TESTED`. See `steps/10-validation-and-evidence.md` for the evidence
conventions.
