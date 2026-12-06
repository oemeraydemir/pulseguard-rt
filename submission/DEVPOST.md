# Devpost submission — PulseGuard RT

Everything a judge or reviewer needs, on one page. Copy the fields below into the Devpost form.

---

## Title

**PulseGuard RT — Independent Protective Control for Robotic Cells on QNX 8.0**

## Category

**Robotics & Medical** — industrial-robotics use case (a four-arm sorting cell). The category asks for real-time
applications where timing, safety or reliability is critical; the product is a protective control path, not a developer tool and
not a medical device. No medical claim is made.

## One-line pitch

The safety decision for a robotic cell has to happen even when the PLC, the network and the HMI all
fail. PulseGuard RT puts it on QNX, in its own processes, on its own channel, with a fail-closed latch.

## What it does

Five native QNX 8.0 processes form one protective chain:

```text
sensor_sim ──heartbeat──▶ rt_controller ──PROTECT──▶ safe_state_manager ──SAFE_STOP──▶ virtual_cell
 (sensor)     pulses       watchdog, seq     MsgSend      protective authority    ACK      (PLC+actuator)
                           checks, latch     + timeout    latch, reset gate
                                                                  │
                                                         telemetry_bridge (read-only JSON :7777)
                                                                  │
                                                    Godot 3D cockpit (observer, never writes)
```

1. `sensor_sim` emits heartbeat and sensor pulses with deterministic fault injection.
2. `rt_controller` runs an absolute-time watchdog, validates sequence numbers and value bounds, and
   keeps a local fail-safe latch.
3. `safe_state_manager` is the **sole protective authority**: it drives SAFE_STOP, correlates the
   actuator ACK, allows RESET only after an observed CLEAR, and fails closed to `UNKNOWN` if the ACK
   never arrives.
4. `virtual_cell` is a simulated PLC (IDLE→APPROACH→GRIP→LIFT→CARRY→PLACE→RELEASE→RETURN) plus a
   virtual actuator.
5. `telemetry_bridge` is a read-only JSON stream. The cockpit can watch; it cannot command.

## How it uses QNX 8.0

| Mechanism | Where | Why it matters here |
|---|---|---|
| `name_attach` / `name_open` | all five processes | discovery without a broker in the path |
| `MsgSend` / `MsgReceive` / `MsgReply` | manager ↔ cell | synchronous, bounded, priority-inheriting |
| Pulses (`MsgSendPulse`) + `TimerTimeout` | controller, manager | a timeout is enforced by the kernel, not by an app-side timer |
| `COIDDEATH` | manager, controller | peer restart is detected, not assumed |
| `clock_nanosleep(TIMER_ABSTIME)` | sensor cycle | no drift accumulation |
| `SCHED_FIFO` + `mlockall` (opt-in `PRT_RT=1`) | all processes | priority layering keeps the observer below the protective path |

## Why a real-time OS is the right choice

A stop decision that arrives "usually in time" is not a safety function. QNX gives a bounded
message-passing path and priority inheritance, so the worst case is *reasoned about* rather than
hoped for. `tool/rt_bench` measures wake-up jitter and the `MsgSend` round trip; the load profile
and acceptance criterion live in `config/pulseguard/rt_acceptance.json`.

## Status of the 15 planned components (as of run master_20261206T002932Z)

Source: `CIKAN/master_20261206T002932Z`: 29 stage records, 0 FAILED (25 PASS, 3 BLOCKED, 1 SKIPPED). The BLOCKED ones are
`S06b_host_posix_integration` (needs a Linux host; it is not a required stage of any component) and the Hypervisor launch stages.
Software stages are verified for 14 of 15 components; Component 14 stops at the boot stage. A component is
counted COMPLETE only when it needs no hardware and no open owner decision.

| Status | Components | Meaning |
|---|---|---|
| COMPLETE (7) | 3 five QNX processes, 5 IPC/safety state machine, 6 cross-build, 7 deployment/lifecycle, 12 digital twin/replay, 13 cockpit/evidence explorer, 15 offline AI advisory | executed on a QNX 8.0 guest VM or on the host, as labelled in `docs/EVIDENCE_LABELS.md` |
| Software verified, held open (7) | 1, 2, 4, 8, 9, 10, 11 | all required stages PASS; closing needs a plant, PLC, robot arms, an RT target, a PRODUCTION key or a named design approval |
| BLOCKED (1) | 14 QNX Hypervisor | install, qvmconf generation and both guest images (`vm1_safety`, `vm2_observer`) are built and hash-bound; boot is not run because no Hypervisor host is available |

Component 14 is not claimed as working. `INSTALLED != CONFIGURED != BUILT != BOOTED != ISOLATION VERIFIED`:
the first three are evidenced, boot and isolation are not.

## Virtual factory (SIMULATION scope, separate from the QNX evidence)

Without a physical plant, PLC or robot arms, the project ships a software factory around the QNX safety core. **It runs on the
host (Python and Godot), not on QNX**, and it is reported in its own "Simulation scope" section of the master report; it never raises the
COMPLETE count. Owner decision 16 (virtual factory scope) is recorded in `config/pulseguard/scope_decision.json`.

The optional native C port is separate from that host-side factory: **the Virtual PLC ran on a QNX 8.0 guest** as a `qcc`-built
x86_64 binary, passing 12/12 wire-probe checks. The result is classified `QNX_GUEST_OBSERVED` in
`evidence/vplc_guest/20261205T1740/vplc_guest_check.json`, with the binaries hash-bound in
`build/qnx-cross-vplc/x86_64/20261205T1740/SHA256SUMS.txt`. It is scoped to that guest, those binaries and those 12 checks:
a software PLC simulator, not a physical PLC, a real-time result or isolation evidence; it does not change the COMPLETE count.

On that same QNX 8.0 guest, `virtual_cell -P vplc` also ran against the native PLC over Modbus TCP: 13/13 checks passed,
including PLC RUN with motion 1 while healthy and `SAFE STATE ACTIVATED` + `ACK RECEIVED` with PLC motion 0 after an
injected sensor fault (`evidence/vplc_cell_guest/20261205T2342/`, `binding BOUND`). The cell's own model remains the plant
and `safe_state_manager` remains the sole protective authority; this is not a physical PLC, robot, real-time or isolation result.

| Part | What it is | Evidence |
|---|---|---|
| Virtual PLC (`tool/virtual_plc.py`) | software PLC speaking real Modbus TCP: 10 ms scan, heartbeat and comms watchdogs, SAFE_STOP latch, gated RESET, sequence/ACK judgement | 16 tests, mutation-checked |
| Virtual plant and four-arm cell (`tool/virtual_factory.py`) | deterministic belt, products, sensors, four sorting arms, cell controller, independent jam supervisor; infeed interlocked to belt motion | 12 tests; 8 scenarios, each run twice with identical trace hash |
| Scenarios | normal production, heartbeat timeout, link loss, sensor fault, conveyor jam with gated recovery, close product pair (strict vs defer), replayed/duplicate command injection | recorded checks per scenario |
| SIMULATION_ACCEPTANCE (`tool/sim_acceptance.py`) | 10 criteria, every figure tagged `SIMULATION_CLOCK` or `HOST_LOOPBACK` | 10/10 |
| Demo PKI (`tool/demo_pki.py`) | self-issued DEMO identities, signed envelopes, nonce ledger, evidence-bundle binding | 14 tests, mutation-checked |
| Replay in the cockpit (page 17, 2D and 3D) | recorded scenario traces replayed read-only; hash recomputed in Godot; frames held, never interpolated | 46 + 28 + 43 Godot checks, `docs/FACTORY_REPLAY.md`, screenshots in `docs/img/` |

What this is: evidence that the protocol, watchdog, latch, recovery and replay logic behave as specified in a deterministic
virtual plant. What it is not: see the next section. `python tool/check_submission_claims.py` checks that this document stays
consistent with the latest master report and contains no over-claim.

## Bonus prize: Best use of QNX-specific Technologies

What is used, with file and line references generated from the sources: `docs/QNX_TECHNOLOGY_EVIDENCE.md`.
In short: native `MsgSend`/`MsgReceive`/`MsgReply` between separate processes, `name_attach`/`name_open`, non-blocking
`MsgSendPulse` for heartbeat and ACK, kernel-enforced `TimerTimeout` armed before each blocking send, `COIDDEATH` peer-death
handling, `clock_nanosleep(TIMER_ABSTIME)` cycles, and opt-in `SCHED_FIFO` + `mlockall` with priority-inheritance mutexes and a
priority order that keeps the observer below the protective path. It is also stated there what is **not** used: resource managers,
startup customisation, security policies and the Hypervisor at runtime. Under the official rules a project may win one Overall
prize, one Bonus prize and one Community Choice prize, so enter both the QNX-specific-technologies bonus and the Codelab bonus
if the form allows both fields (`CODELAB.md`).

## Built during the submission period

The official Submission Period starts 2026-11-02 11:00 ET and ends 2026-12-15 14:00 ET (20:00 CET).
The first recorded work in this repository is the Sprint 0 QNX feasibility report dated 2026-11-13 (`docs/SPRINT0_QNX_FEASIBILITY.md`),
i.e. after the start; everything else (five processes, protocol, PLC adapter, virtual PLC, cockpit, evidence tooling) was built
after it. The project was therefore created during the Submission Period, not merely pre-existing.

## Evidence of QNX use (for reviewers)

Start here, in this order:

1. `src/safe_state_manager.c` — the protective authority: latch, RESET gate, ACK correlation, Option A
   bounded reassertion (`PRT_REASSERT_STOP_ON_REJECTED_RESET`, ON in the production build).
2. `src/prt_proto.h` — wire formats and the pulse encoding, with signed-int range proofs.
3. `src/rt_controller.c` — watchdog, sequence/bounds checks, latch.
4. `tool/pulseguard_ctl.sh` and `tool/build_qnx_all.sh` — the real QNX lifecycle and cross-build.
5. `docs/INTERFACE_CONTRACTS.md` — channels, message types, pulse layouts.
6. `docs/EVIDENCE_LABELS.md` — how each claim in the repo is qualified.
7. `docs/QNX_TECHNOLOGY_EVIDENCE.md` — every QNX API used, with file:line, and what is not used.
8. `docs/SOURCE_BINDING.md` — how an evidence run is bound to the exact sources (`tool/source_manifest.py`).

Build and run instructions: `docs/BUILD_AND_TEST.md` (QNX version, target, toolchain).

## What is intentionally *not* claimed

Stated plainly, because a safety-adjacent project should be:

- **No physical hardware.** Everything ran on a QNX 8.0 **guest VM** with a **simulated** plant.
  There is no real PLC, no real robot, and therefore **no HIL result**.
- **No hard-real-time proof.** VM timing is not a real-time target; the measured numbers are
  explicitly not presented as a latency guarantee.
- **No certification.** No SIL, IEC 61508 mapping, or functional-safety claim.
- **No authenticated production evidence tier.** The PGRT evidence bundle is integrity-verified but
  its trust tier stays `BLOCKED` without a production key.
- **The 3D cockpit is illustrative.** It visualises real bridge fields; it proves nothing about
  physical stopping.
- **The virtual factory is a host simulation.** The virtual PLC, plant, supervisor and replay run in Python and Godot on the
  host. They are not QNX processes and not a physical PLC; a pass shows logic and protocol behaviour only.
- **Simulation timing is not real-time timing.** `SIMULATION_CLOCK` latencies are exact by construction and the Modbus round trip is a
  wall-clock loopback sample on a general-purpose host; neither replaces the SCHED_FIFO acceptance criterion on a real target.
- **The demo PKI is self-issued.** Its identities are `DEMO` class; `production_authenticated` is always false.
- **A replay is a recording.** It is not live, not a PGRT bundle and not physical. Arm poses in 3D are derived from the recorded arm state
  (IDLE/BUSY/DONE), not from kinematics. `frames_sha256` detects edits; it is not an authority.

## Challenges we hit

- **Peer restart during recovery** — `COIDDEATH` plus re-arming, without letting a restarted peer
  silently clear a latch.
- **Fail-closed on a missing ACK** — the manager must not finalise a reset it never got a receipt for.
- **Keeping the observer path inert** — the telemetry/cockpit side must be structurally unable to
  influence safety, and this is asserted by tests rather than by convention.
- **Evidence discipline** — almost every early "defect" turned out to be a harness defect (duration
  parameters, PID extraction, snapshot timing). Each was root-caused and fixed in the harness, and
  the failed runs were preserved rather than deleted.
- **The replay found model bugs.** Rendering the first replay showed a product entering a belt that the PLC had just
  de-energised; the infeed is now interlocked to belt motion and covered by a mutation-checked test. A screenshot also exposed a UI
  regression (labels frozen in 3D mode) that the headless tests had not covered, so two regression tests were added.

## What's next

Raspberry Pi 5 target, a real PLC adapter over CAN/EtherCAT, and a load profile measured on real
hardware against the acceptance criterion that is already defined.

## Bonus: codelab

`CODELAB.md` — *Build an Independent Protective Path on QNX 8.0*, an 11-step runnable codelab with
code in `codelab/`.

---

## Demo video script (under 3 minutes)

| Time | Shot | Point being made |
|---|---|---|
| 0:00–0:20 | Cell running; cockpit shows live PLC state, robot following real `plc_state` | the twin is driven by real data, not animation |
| 0:20–0:45 | Inject an out-of-bounds sensor value | the protective path reacts |
| 0:45–1:10 | Manager log: `SAFE STATE ACTIVATED`, `SAFE_STOP` sent, ACK correlated | the decision and the actuator handshake are visible |
| 1:10–1:35 | Disconnect the cockpit, keep the cell running | safety does not depend on the HMI |
| 1:35–2:00 | Reconnect: recorded protective history is listed and rendered | evidence survives the observer's absence |
| 2:00–2:25 | `RESET` refused before the condition clears; accepted only after CLEAR | the reset gate is real |
| 2:25–2:45 | Receipt-drop case: Option A reasserts `SAFE_STOP` exactly once | fail-closed under a lost ACK |
| 2:45–3:00 | Terminal: `qcc` build, five processes on QNX, `ps`/`pidin` output | it really runs on QNX 8.0 |

### Optional extended cut (+40 s, only if the 3-minute limit allows; label it as simulation on screen)

| Time | Shot | Point being made |
|---|---|---|
| +0:00 | Cockpit page 17, scenario `heartbeat_timeout`, 3D view, scrub to the fault | the PLC faults and the belt is de-energised; recovery needs an accepted reset (SIMULATION REPLAY banner visible) |
| +0:15 | Scenario `close_pair_strict` then `close_pair_defer` | the same two products: refused (arm busy) vs sorted when the controller waits |
| +0:30 | Hover the "Not recorded" list | what the recording does not contain: arm kinematics, physical motion, real-time timing |

Recording notes: no third-party music, no trademarks, upload public to YouTube.
