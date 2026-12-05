# Devpost submission text (copy/paste)

**Title:** PulseGuard RT — Independent Protective Control for Robotic Cells on QNX 8.0
**Category:** Robotics & Medical

**Inspiration.** In a robotic cell the PLC, the network and the HMI can all fail. The decision to stop must not depend on any of them.

**What it does.** Five native QNX 8.0 processes form a protective path: `sensor_sim` → `rt_controller` (absolute-time watchdog, sequence/bounds checks, local latch) → `safe_state_manager` (protective authority, SAFE_STOP/ACK handshake, RESET only after the condition clears, fail-closed UNKNOWN on timeout) → `virtual_cell` (simulated PLC + actuator). A read-only `telemetry_bridge` streams JSON to a Godot 3D digital-twin cockpit that can observe but never command.

**How we use QNX.** `name_attach/name_open`, `MsgSend/MsgReceive/MsgReply`, pulses, `TimerTimeout` bounded sends, `COIDDEATH` handling for peer restarts, `clock_nanosleep(TIMER_ABSTIME)`, opt-in `SCHED_FIFO` + `mlockall` priority layering.

**Why a real-time OS.** Bounded message passing and priority inheritance make the worst case provable; `tool/rt_bench` measures it (see `docs/RT_EVIDENCE.md`).

**Challenges.** Correct recovery after peer restarts (COIDDEATH), re-arming after recovery, fail-closed behaviour when ACKs never arrive, keeping the observer path unable to affect safety.

**What's next.** Real hardware (Raspberry Pi 5), CAN/EtherCAT I/O, certification-oriented evidence (IEC 61508 mapping).

**Honesty.** VM timing is not hard real-time; the 3D model is illustrative. Every claim in the repo is evidence-labelled (`docs/IMPLEMENTATION_STATUS.md`).

**Evidence of QNX use (for reviewers):** `src/*.c` (QNX APIs), `src/prt_proto.h`, `tool/pulseguard_ctl.sh`, `tool/rt_bench.c`, `docs/EVIDENCE_G3_G4.md`, demo video on QNX 8.0 guest. Bonus: `CODELAB.md`.
