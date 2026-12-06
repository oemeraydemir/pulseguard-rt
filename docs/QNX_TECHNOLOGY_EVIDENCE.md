# QNX-specific technologies in PulseGuard RT — what is used, where, and how to verify

This page lists the QNX 8.0 mechanisms the code really calls, with file and line references taken from
the sources (comments excluded), so a reviewer can open each one. It also lists what is **not** used.

Evidence labels follow `docs/EVIDENCE_LABELS.md`. Everything runs on a **QNX 8.0 guest VM** with a
**simulated** plant; nothing here is a hard-real-time guarantee.

## 1. Mechanisms in the source

| Purpose | QNX API | Where (file:first lines) |
|---|---|---|
| Process discovery without a broker | `name_attach / name_open` | `rt_controller.c:210,248`; `safe_state_manager.c:290,679`; `sensor_sim.c:293,296`; `telemetry_bridge.c:738,802`; `virtual_cell.c:523,985` |
| Synchronous message passing | `MsgSend / MsgReceive / MsgReply` | `rt_controller.c:145,148`; `safe_state_manager.c:609,1078`; `telemetry_bridge.c:575,605`; `virtual_cell.c:391,392` |
| Non-blocking pulses (heartbeat, ACK, PROTECT) | `MsgSendPulse` | `rt_controller.c:224`; `safe_state_manager.c:319`; `sensor_sim.c:307`; `virtual_cell.c:569` |
| Kernel-enforced send/receive timeout | `TimerTimeout + SIGEV_UNBLOCK_INIT` | `rt_controller.c:133,141`; `safe_state_manager.c:598,601`; `telemetry_bridge.c:565,567`; `virtual_cell.c:1001,1006` |
| Peer-death detection | `_PULSE_CODE_COIDDEATH` | `rt_controller.c:154`; `safe_state_manager.c:625,1093`; `virtual_cell.c:1034` |
| Drift-free cycle timing | `clock_nanosleep + TIMER_ABSTIME` | `rt_controller.c:655,841`; `safe_state_manager.c:998,1276`; `sensor_sim.c:374`; `telemetry_bridge.c:889`; `virtual_cell.c:755` |
| Real-time scheduling (opt-in PRT_RT=1) | `SCHED_FIFO + mlockall` | `prt_rt.h:57,80` |
| Priority inheritance | `PTHREAD_PRIO_INHERIT` | `prt_rt.h:130,132` |

Line numbers are generated from the tree (see section 5), not typed by hand.

## 2. Why these mechanisms matter for a protective path

- **Kernel-enforced timeouts on blocking IPC.** `TimerTimeout` with `SIGEV_UNBLOCK_INIT` is armed
  immediately before each blocking `MsgSend` (`safe_state_manager.c`, `rt_controller.c`,
  `telemetry_bridge.c`). A manager that waits for an actuator ACK is therefore bounded by the kernel,
  not by an application timer that could itself be starved. On timeout the manager fails closed to
  `UNKNOWN` instead of assuming the stop happened.
- **Pulses for the heartbeat.** `sensor_sim` sends the heartbeat with `MsgSendPulse`, which never
  blocks the sender. A stalled receiver cannot stall the producer, and the controller's watchdog sees
  the silence.
- **Peer death is observed, not assumed.** `_PULSE_CODE_COIDDEATH` is handled in `rt_controller.c`,
  `safe_state_manager.c` and `virtual_cell.c`. A restarted peer must re-establish its session; it
  cannot silently clear a latch.
- **Priority layering.** With `PRT_RT=1`, `src/prt_rt.h` applies `SCHED_FIFO` and `mlockall` with a
  priority order that keeps the observer path (telemetry bridge) below the protective path.
  `PTHREAD_PRIO_INHERIT` mutexes are used for shared state (`prt_rt.h`). The setting is opt-in and
  read back; a refused request is reported, never assumed.
- **Absolute-time cycles.** `clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, ...)` is used for the
  sensor, controller, manager, bridge and cell loops so jitter does not accumulate as drift.
- **Cross-build identity.** `tool/build_qnx_all.sh` builds with `qcc -Vgcc_ntox86_64` and
  `-Vgcc_ntoaarch64le`, links `-lsocket` where QNX needs it, and records `BUILD_IDENTITY.json`;
  `tool/deploy_artifacts.py` refuses a binary that does not match the current sources. The guest
  confirms `e_machine = 62` for the deployed binaries (S09).

## 3. Observed on a QNX 8.0 guest

| Observation | Where it is recorded |
|---|---|
| Five processes start, exchange IPC, shut down cleanly | master stages S08, S10, S11, S15 |
| SAFE_STOP -> ACK -> recovery battery, heartbeat loss, process restart | master stages S13, S14; guest battery |
| Receipt-drop case: SAFE_STOP reasserted exactly once, no fabricated reset | master stage S14b |
| Native C virtual PLC over Modbus TCP, 12/12 | `evidence/vplc_guest/20261205T1740/` |
| `virtual_cell -P vplc` + PLC confirmation of the stop, 13/13, hash-bound | `evidence/vplc_cell_guest/20261205T2342/` |
| Wake-up latency and `MsgSend` round trip, unloaded, guest clock | `docs/RT_EVIDENCE.md` |

## 4. Not used, and not claimed

Resource managers, startup/boot customisation, adaptive partitioning, QNX security policies, and
the QNX Hypervisor at runtime. The Hypervisor product is installed and two guest images are built
and hash-bound, but **nothing was booted or isolated** (Component 14 stays BLOCKED). Running a QNX
guest in VirtualBox is not the QNX Hypervisor.

## 5. Reproduce

```sh
python tool/qnx_technology_refs.py          # regenerates the table in section 1 from src/
bash tool/build_qnx_all.sh                  # qcc cross-build, identity recorded
python tool/deploy_artifacts.py select --stage build/deploy/staged
```
