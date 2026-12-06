# PulseGuard RT

**Independent protective control for a robotic cell on QNX 8.0** — QNX Global Hackathon,
category *Robotics & Medical*.

A robot cell must stop safely even when the PLC, the network or the HMI misbehave.
PulseGuard RT puts the *protective decision* on QNX, in its own processes, on its own
channel, with bounded message passing and a fail-closed latch. The PLC and the 3D cockpit
are only *observers / consumers* of that decision.

```
sensor_sim ──heartbeat──▶ rt_controller ──PROTECT──▶ safe_state_manager ──SAFE_STOP──▶ virtual_cell (PLC + actuator)
 (QNX proc)   pulses       watchdog, seq     MsgSend      latch, reset gate    ACK            ▲
                           checks, latch     + timeout    authority                           │
                                                                    telemetry_bridge (read-only TCP JSON :7777)
                                                                                 │
                                                                    Godot 3D Virtual Cockpit (observer, never writes)
```

## What runs on QNX 8.0 (all C, `qcc`, QNX native IPC)
| Process | Role | QNX APIs |
|---|---|---|
| `sensor_sim` | heartbeat/sensor generator with deterministic fault injection | `name_open`, `MsgSendPulse`, `clock_nanosleep(TIMER_ABSTIME)` |
| `rt_controller` | watchdog, sequence/bounds checks, local fail-safe latch, re-arm after authority-confirmed recovery | `name_attach`, `MsgReceive`, `TimerTimeout`, pulses |
| `safe_state_manager` | protective authority: SAFE_STOP / ACK handshake, RESET gated on CLEAR, fail-closed `UNKNOWN` on ACK timeout | `MsgSend` + `TimerTimeout`, `COIDDEATH` handling |
| `virtual_cell` | simulated PLC cycle (IDLE→APPROACH→GRIP→LIFT→CARRY→PLACE→RELEASE→RETURN) + virtual actuator | `name_attach`, `MsgReceive`/`MsgReply`, `MsgSendPulse` (ACK), `TimerTimeout`, `COIDDEATH`, `clock_nanosleep(TIMER_ABSTIME)` |
| `telemetry_bridge` | read-only JSON stream for observers (no control path) | POSIX sockets outward; `MsgSend` + `TimerTimeout` for its read-only queries toward the cell/manager |

Wire formats, channels and pulse encodings: `docs/INTERFACE_CONTRACTS.md`.
Architecture: `docs/ARCHITECTURE.md`. Every claim carries an evidence label
(`EXECUTION-TESTED`, `IMPLEMENTED`, …): `docs/IMPLEMENTATION_STATUS.md`.

## Virtual Cockpit (Godot 4, `godot/`)
A 3D digital twin of the cell: 6-axis robot (inverse-kinematics poses that really reach the
belt and the pallet), populated PLC cabinet with live status LEDs, safety fence, light
curtain, andon tower, orbit camera (drag / wheel / keys `1-4`, `O` = auto-orbit).

**Data honesty:** robot pose and workpiece follow the real `plc_state` from QNX; PLC LEDs,
andon and safety light follow real bridge fields; unused I/O channels stay dark; with the
link down everything freezes and goes neutral. The cockpit opens a read-only socket and
cannot send reset/resume/actuator commands (asserted by the test-suite).

## Build & run
Target: QNX SDP 8.0.0, `qcc` (gcc 12.2, `gcc_ntox86_64`), QNX 8.0 guest (VirtualBox / QEMU).
```sh
# host: cross-build into a dated, identity-recorded directory (never into src/)
bash tool/build_qnx_all.sh                       # -> build/qnx-cross/x86_64/<stamp>/
# select + verify + stage the five binaries.  Fails closed if no build matches the current src/
# tree (BUILD_IDENTITY.json must hash-match); it never falls back to a prebuilt binary in src/.
python tool/deploy_artifacts.py select --stage build/deploy/staged
scp build/deploy/staged/{sensor_sim,rt_controller,safe_state_manager,virtual_cell,telemetry_bridge} \
    tool/pulseguard_ctl.sh root@<guest>:/data/home/root/
ssh root@<guest> 'sh pulseguard_ctl.sh up'      # up | down | status | restart
```
After `select --stage`, that directory also contains a `DEPLOY_MANIFEST.json` (per-binary SHA-256 + build
stamp). It is produced by the step above and is not part of the repository: build output is never
committed. Deploying a binary straight out of `src/` is not supported: those files are build residue,
not a recorded build.
Cockpit (any host with Godot 4.4+):
```sh
cd godot && godot --path .          # enter guest IP, port 7777, Connect
```
Tests: `godot --headless --path godot --script res://tests/headless_{3d,task7_3d,ui,bridge}_test.gd`
and `tool/guest_phase1_tests.sh` on the guest (6/6 PASS reported).

## Real-time hardening & evidence
Opt-in `PRT_RT=1` gives every process `SCHED_FIFO` + `mlockall` with a priority order that keeps the observer path below the protective path (`src/prt_rt.h`). `tool/rt_bench` measures wake-up jitter and `MsgSend` round-trip (unloaded runs only; the loaded benchmark is disabled after a guest-instability incident) — see `docs/RT_EVIDENCE.md` (VirtualBox guest measurements, not a guarantee).

## Verification added in this revision
`src/plc_model.h` (scan cycle, I/O image, interlocks, fault injection, deterministic replay — 21 host
tests), `godot/scenes/cell_validation.gd` (joint limits, reach, collision-free transitions),
`tool/t_rt_verify.c` (RT claim vs OS state), priority-inheritance mutexes. Status ledger:
`docs/IMPLEMENTATION_STATUS.md`.

## IoT observability and AI diagnostics (cockpit side)
`godot/diagnostics/device_health.gd` derives ONLINE/STALE/DISCONNECTED/UNKNOWN from real telemetry, and
`godot/diagnostics/anomaly_detector.gd` is a statistical baseline that emits advisory flags. Both are
**read-only** and neither is a trained model or a control input. See `docs/TELEMETRY_IOT_ARCHITECTURE.md`.

## Evidence discipline
Every status claim here is qualified by a label defined in `docs/EVIDENCE_LABELS.md`
(`IMPLEMENTED`, `EXECUTION-TESTED`, `VERIFIED-BY-DOCUMENTATION`, `PROPOSED`, `UNVERIFIED`, `BLOCKED`).
Nothing in this repository is described as "works" without saying which of those it means.

## Submission materials
`submission/DEVPOST.md` (description, QNX evidence pointers, demo-video shot list) and
`submission/CHECKLIST.md` (what is done, what is still open). CI: `.github/workflows/ci.yml`.

## Codelab
`CODELAB.md` — *Build an Independent Protective Path on QNX 8.0* (11 steps, runnable code in `codelab/`).

## Limits (stated plainly)
- Everything ran on a **QNX 8.0 guest VM** with a **simulated** plant. There is no physical PLC, no
  robot, and therefore **no HIL result**.
- VM timing is **not** hard real-time; no latency figure here is a guarantee.
- The 3D model is illustrative and proves nothing about physical stopping.
- No SIL / IEC 61508 / certification claim is made.
- The PGRT evidence bundle is integrity-verified, but its trust tier stays `BLOCKED` without a
  production key.

See `docs/IMPLEMENTATION_STATUS.md` for the per-component ledger.

## Documentation map

| If you want to… | Read |
|---|---|
| understand the safety design | `docs/ARCHITECTURE.md`, `docs/FIVE_PROCESS_ARCHITECTURE.md`, `docs/SAFETY_STATE_OWNERSHIP.md` |
| see the wire protocol | `docs/INTERFACE_CONTRACTS.md`, `src/prt_proto.h` |
| build and run it | `docs/BUILD_AND_TEST.md` |
| know what each claim means | `docs/EVIDENCE_LABELS.md`, `docs/IMPLEMENTATION_STATUS.md` |
| replicate the real-time measurement | `docs/RT_ACCEPTANCE.md`, `docs/RT_EVIDENCE.md` |
| submit / demo | `submission/DEVPOST.md`, `docs/DEMO_SCRIPT.md`, `CODELAB.md` |
| see which QNX APIs are used, and where | `docs/QNX_TECHNOLOGY_EVIDENCE.md` (file:line table, generated by `tool/qnx_technology_refs.py`) |
| bind a result to the exact sources | `docs/SOURCE_BINDING.md`, `tool/source_manifest.py` |

License: MIT.

