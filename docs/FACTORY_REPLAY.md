# Virtual Factory Replay (cockpit page 17)

**Evidence class: SIMULATION / SYNTHETIC.** The page replays a recording of `tool/virtual_factory.py` (virtual PLC + virtual plant).
It is not live, not QNX, not a PGRT evidence bundle and not physical. It has no control path: it cannot start a scenario or command a PLC,
robot or QNX process (checked by `headless_factory_replay_view_test`).

## Why a separate format
The existing Digital Twin replay (`FourArmReplay`) consumes recorded pgrt events of the d13 sorting-cell model (steps, AMR states, lanes).
The virtual factory models something else (belt, products, PLC states, arm IDLE/BUSY/DONE). Forcing it into the d13 schema would invent state,
so it has its own schema, `pulseguard.factory_trace/1`, with the same honesty rules.

## Pipeline
```
python tool/factory_replay_export.py export godot/fixtures/factory_traces      # 8 scenarios + index.json
python tool/factory_replay_export.py verify godot/fixtures/factory_traces/conveyor_jam.json [--pki PKIDIR]
godot --path godot                                                           # cockpit -> "17 Virtual Factory Replay"
```
Optional: `export --sign PKIDIR` binds each trace to `PGRT-ROBOT-SIM-001` (DEMO PKI, never production authentication).

## What a trace holds
Frames every 100 ms of simulation time plus one frame at every event: PLC state/faults/scan/ACK, the four arms (IDLE/BUSY/DONE), products on the belt
(position, class, state), counters. Events are derived from the simulation: PLC state changes, faults, belt on/off, command judgements,
supervisor latch/release, controller heartbeat/link changes, products entering/sorted/rejected, scenario markers.

## 3D mode ("3D view" in the toolbar)
`godot/factory/factory_scene3d.gd` renders the same held frame in 3D: belt, four arms, products, a PLC lamp, camera presets (overview / side / top), mouse
drag to orbit, wheel to zoom. It keeps no plant model of its own; `summary()` is the readback of what it shows and is what the tests check.

* **Arm pose is derived from the recorded arm STATE** (IDLE / BUSY / DONE). The trace holds no joint angles, so this is a state-based pose, not kinematics;
  the scene says so on screen.
* Products sit at their recorded belt positions; a sorted product is shown lifted beside the arm that sorted it, a rejected one tinted red.
* The belt turns red and the lamp changes colour with the recorded PLC state; nothing is interpolated.
* **Why this is not page 12.** The 3D Digital Twin (`godot/dispatch/dispatch_cell.gd`) models the d13 sorting cell: DWS, sorter, lanes, AMRs, stores.
  The virtual factory has none of those objects. Feeding this trace into that scene would show things the simulation does not contain, so the
  factory has its own 3D view that shares the same trace player.

Tests: `headless_factory_scene3d_test` (43 checks: lamp colours, state-derived poses, positions, hidden products, held frames, rejected traces,
camera presets, no control/network path). Mutation-checked: pose ignoring state, belt never alerting, products never hidden, shifted positions and
a lamp ignoring the PLC state each make it fail.

## Bug found while building the 3D mode
A blanket edit of the view moved a `return` into the 3D branch of `_refresh()`: in 3D mode the time label and status line stopped following the play head,
and a rejected trace no longer returned early. Found from a screenshot (label said 0.00 s while the scene showed 21 s), fixed, and covered by two regression tests
that fail when the bug is put back.

## Integrity and honesty rules (all tested)
* `frames_sha256` is recomputed in Godot from canonical frame lines and must equal the exporter's (cross-language check). An edited frame is rejected.
* A structure check still refuses time going backwards or a frame without four arms **even when the attacker recomputes the hash**.
* A trace that claims `physical`, `live`, or lacks `simulation_trace` is rejected. A rejected trace shows the reason and cannot be played.
* Between two recorded frames the earlier one is **held** and labelled "held"; nothing is interpolated. Playback speed is a UI pace only.
* Invariants over every frame of every shipped trace: belt motion is never on while the PLC is not in RUN; no product off the belt.
* Not recorded (listed on the page): arm kinematics, physical motion, anything between frames, real-time timing.

## Model correction found while building this page
The first replay showed a product entering the belt at x = 0 while the belt was de-energised. The infeed is now interlocked to belt motion
(`Plant.step`), covered by `test_nothing_is_fed_onto_a_stopped_belt` (mutation-checked). Scenario traces that include a stop changed; the
scenarios that never stop (normal production, close pair, replay injection) are bit-identical to before.

## Screenshots (rendered under Xvfb, Godot 4.4)
2D: `docs/img/factory_replay_fault_heartbeat.png`, `factory_replay_stopped_jam.png`, `factory_replay_strict_reject.png`.
3D: `docs/img/factory_replay_3d_busy.png`, `factory_replay_3d_sorted.png`, `factory_replay_3d_jam_stopped.png`, `factory_replay_3d_fault.png`.

## Install into an existing tree
Copy the new files, then `python tool/apply_factory_replay_patch.py` (idempotent; touches only `godot/cockpit/cockpit_shell.gd`,
`godot/tests/TEST_STATUS.json`, `tool/pg_master.py`; keeps line endings; refuses and changes nothing if an anchor is missing).
