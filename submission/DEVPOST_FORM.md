# Devpost form — copy and paste, field by field (English)

Every field below is final text. Limits: project name 60 characters, elevator pitch 200 characters.
Repository: https://github.com/oemeraydemir/pulseguard-rt (tag `v1.1-hackathon`).

---

## Project name

PulseGuard RT

## Elevator pitch

An independent protective control path for robotic cells on QNX 8.0: five native processes, a kernel-bounded SAFE_STOP/ACK handshake, a fail-closed latch, and a read-only 3D cockpit.

## Category (select exactly one)

Robotics & Medical

## Bonus prizes (select both if the form offers both fields)

- Best use of QNX-specific Technologies — evidence: `docs/QNX_TECHNOLOGY_EVIDENCE.md`
- Best Codelab / Tutorial — URL: https://github.com/oemeraydemir/pulseguard-rt/blob/main/CODELAB.md

## About the project

### Inspiration

A robotic cell must stop safely even when the PLC, the network or the operator screen misbehaves. Most demos put
"safety" inside the same program that draws the dashboard. We wanted to see how far a real-time OS lets you go the
other way: the protective decision lives in its own processes, on its own message channels, with timeouts the kernel
enforces, and everything else (PLC, telemetry, 3D view, AI advice) is only allowed to observe.

### What it does

PulseGuard RT is a protective control path for a four-arm sorting cell. Five native QNX 8.0 processes form the chain:

- `sensor_sim` — heartbeat and sensor generator with deterministic fault injection.
- `rt_controller` — absolute-time watchdog, sequence and bounds checks, local fail-safe latch.
- `safe_state_manager` — the single protective authority: drives SAFE_STOP, correlates the actuator ACK, allows
  RESET only after an observed CLEAR, and fails closed to `UNKNOWN` if the ACK never arrives.
- `virtual_cell` — simulated PLC cycle plus a virtual actuator; optionally backed by a native C virtual PLC over Modbus TCP.
- `telemetry_bridge` — read-only JSON stream. The Godot 3D cockpit can watch; it cannot command.

Around the QNX core there is a Godot 3D digital twin and evidence explorer, a deterministic virtual factory with
replayable incidents, an evidence pipeline (hash-bound builds, source-tree binding, integrity-verified bundles), and
an offline advisory engine that explains anomalies but has no authority over the stop.

### How we built it

C with `qcc` (QNX SDP 8.0) for the five processes; QNX native IPC throughout. The cockpit is Godot 4, the virtual
factory and tooling are Python. Everything is cross-built for x86_64 and aarch64le, deployed to a QNX 8.0 guest, and
checked by a master chain of 29 stages. Each claim in the repository carries an evidence label
(`docs/EVIDENCE_LABELS.md`), and an evidence run is bound to the exact source tree by `tool/source_manifest.py`.

### How it uses QNX 8.0

- `name_attach` / `name_open` — discovery without a broker in the path.
- `MsgSend` / `MsgReceive` / `MsgReply` — synchronous message passing between separate processes.
- `MsgSendPulse` — non-blocking heartbeat and ACK pulses, so a stalled receiver cannot stall the producer.
- `TimerTimeout` with `SIGEV_UNBLOCK_INIT`, armed before each blocking send — the wait for an actuator ACK is bounded
  by the kernel, not by an application timer.
- `_PULSE_CODE_COIDDEATH` — a peer restart is detected, not assumed, and cannot silently clear the latch.
- `clock_nanosleep(TIMER_ABSTIME)` — drift-free cycles.
- Opt-in `SCHED_FIFO` + `mlockall` with priority-inheritance mutexes and a priority order that keeps the observer
  below the protective path.

File and line references are generated from the sources in `docs/QNX_TECHNOLOGY_EVIDENCE.md`, which also lists what
is not used (resource managers, startup customisation, security policies, the Hypervisor at runtime).

### What we verified, and on what

- Five processes, SAFE_STOP -> ACK -> recovery, heartbeat loss, process restart and the receipt-drop case ran on a
  QNX 8.0 x86_64 guest VM. The guest battery passed 4/4 with host and guest binary hashes matching.
- A native C virtual PLC ran on the same guest (12/12 checks), and `virtual_cell` confirmed a stop against it over
  Modbus TCP (13/13 checks, hash-bound).
- Host and Godot suites: 21 pass, 0 fail, 4 blocked (the blocked ones need the guest or physical hardware). The
  invalid-sensor injection cases (invalid status, out-of-range status, sequence 0, future timestamp) are covered by
  89 assertions in the sorting-pipeline detail test.
- The QNX `MsgSend` round trip was measured on the guest (2000 round trips per variant, unloaded): mean 4.95 µs with
  default scheduling and 4.52 µs with `SCHED_FIFO` in the final source-bound run; twelve measurements across six runs
  all land in single-digit microseconds. Wake-up latency is a different story: six runs gave p99 between 10 and 228 ms,
  and `SCHED_FIFO` helped in five of six but made it worse in one. No latency figure is presented as a guarantee.

### Challenges

- Peer restart during recovery: `COIDDEATH` plus re-arming, without letting a restarted peer clear a latch.
- Failing closed on a missing ACK: the manager must never finalise a reset it did not get a receipt for.
- Keeping the observer inert: the telemetry and cockpit side is structurally unable to influence safety, and tests
  assert it.
- Evidence discipline: most early "defects" were harness defects. Each was root-caused and fixed in the harness, and
  the failed runs were kept rather than deleted.

### Accomplishments we are proud of

A protective chain whose timeouts are enforced by the kernel, a hash-bound path from source to deployed binary to
evidence, and a repository that says plainly what it does not prove.

### What we learned

On a message-passing microkernel the safest design is mostly about who is allowed to talk to whom. Putting the
authority in one small process, and making every other component an observer by construction, made recovery logic
easier to reason about than any amount of defensive code in a monolith.

### Scope of this hackathon build

PulseGuard RT is built to run on what the hackathon provides: QNX 8.0 on a guest VM (QEMU or VirtualBox), with the
plant simulated in software. That is a deliberate scope, not a gap: it lets anyone reproduce the whole chain on a laptop.

- The QNX side is real: five native processes, native IPC and kernel timeouts, running on a QNX 8.0 guest.
- The plant is simulated: a virtual cell and a native C virtual PLC (Modbus TCP) stand in for hardware.
- Timings come from a VM, so they are measurements, not guarantees; the design targets a real-time board next.
- Out of scope for this build: physical robots, certification, and booting the QNX Hypervisor.
- Of the 15 planned components, 7 are complete and 7 more pass every software stage; the Hypervisor stops at boot.

### What is next

A Raspberry Pi 5 target, a real PLC adapter over a fieldbus, and a load profile measured on real-time hardware
against the acceptance criterion that is already defined in `config/pulseguard/rt_acceptance.json`.

## Built with

c, qnx, qcc, posix, godot, gdscript, python, modbus-tcp, virtualbox, github-actions

## Links

- Code repository: https://github.com/oemeraydemir/pulseguard-rt
- Demo video (YouTube, public): paste the URL here after upload
- Codelab: https://github.com/oemeraydemir/pulseguard-rt/blob/main/CODELAB.md

## Build and run instructions field

Target: QNX 8.0.0 x86_64 guest (VirtualBox or QEMU). Toolchain: QNX SDP 8.0 `qcc` (`-Vgcc_ntox86_64`). Host: Windows or
Linux with Python 3, a C compiler and Godot 4.4+ for the cockpit.

```sh
bash tool/build_qnx_all.sh                              # cross-build, identity recorded
python tool/deploy_artifacts.py select --stage build/deploy/staged
scp build/deploy/staged/{sensor_sim,rt_controller,safe_state_manager,virtual_cell,telemetry_bridge} tool/pulseguard_ctl.sh root@<guest>:/data/home/root/
ssh root@<guest> 'sh pulseguard_ctl.sh up'
```

Full instructions: `docs/BUILD_AND_TEST.md`. Without QNX, reviewers can still run the host checks:
`python tool/check_submission_claims.py`, `python tool/test_virtual_plc.py`, `python tool/check_codelab_builds.py`.

## Evidence of QNX use field

Start with `docs/QNX_TECHNOLOGY_EVIDENCE.md` (every QNX API, with file and line), then `src/safe_state_manager.c`,
`src/rt_controller.c`, `src/prt_proto.h`, `tool/build_qnx_all.sh` and `tool/pulseguard_ctl.sh`. Guest results:
`evidence/vplc_guest/20261205T1740/` and `evidence/vplc_cell_guest/20261205T2342/`. Binding of runs to sources:
`docs/SOURCE_BINDING.md`.

## Built during the submission period

The submission period runs from 2026-11-02 to 2026-12-15. The first recorded work in the repository is the Sprint 0
QNX feasibility report dated 2026-11-13 (`docs/SPRINT0_QNX_FEASIBILITY.md`); everything else was built after it.
