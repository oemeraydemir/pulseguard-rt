# HIL_ROBOT_CONDITIONAL_WORKSTREAM — PulseGuard RT four-arm / HIL conditional workstream

Status: authoritative separation of the Godot visual representation from any physical robot/HIL (2026-11-21). The visual is **display-only**; physical robot control and HIL are a **separate conditional hardware workstream** (owner decision D6), not implemented.

---

## 1. Godot visual representation (current, display-only)

- `godot/cockpit/overview_four_arm.gd` is a 4-zone (RED/BLUE/GREEN/YELLOW) sort cell page.
- **READ-ONLY:** no control path; every number shown comes from its own source field; a missing field is shown as NOT EXPOSED / NOT AVAILABLE, never 0.
- Source kinds never mixed: LIVE / FIXTURE / STALE / UNKNOWN.
- `"QNX SIMULATION"` is NOT a real PLC/IoT connection; `DEVICE I/O: NOT CONFIGURED`.
- **Status:** SOURCE-PRESENT; host headless tests (overview_four_arm 29 checks) PASS. Not physical robot control.

## 2. Simulation behavior

- The cell motion is deterministic simulated motion; zero-motion verification is software-simulated (`virtual_cell` ACK `zero_motion_flag`).
- No kinematics/physics beyond the demo need.

## 3. Physical robot control (NOT implemented; `HW`)

- No physical robot, controller, or real fieldbus control exists. Explicitly out of scope for the software demo (`PRODUCT_VISION.md` non-goals).

## 4. HIL integration (future, conditional `HW`)

The future HIL acceptance specification (not built) is proposed as:

| Item | Requirement |
|---|---|
| Hardware-in-loop test rig | real controller/robot or simulated-plant-interface with live I/O |
| Command interface | must mirror `SAFE_STOP`/`RESUME`/ACK semantics; only `safe_state_manager` authorizes |
| Safety authority | HIL never overrides protective state |
| Evidence | independent physical measurement of zero-motion; not software-simulated |
| Acceptance gate | owner-approved hardware workstream (D6); separate approval required |

## 5. Scope distinction statement

The Godot four-arm visual is a **representation**, not physical robot control. It does not demonstrate HIL. Any claim of physical robot/HIL capability requires the conditional hardware workstream and its evidence.

## 6. Owner decision

- D6: Physical PLC, robot, HIL = separate conditional hardware workstreams; kept separate from the current software demo. Work not started.

## 7. Addendum 2026-11-29 — acceptance gate is now executable (rig still absent)

§4's evidence rule is implemented as `tool/hil_gate.py` (spec: `docs/HIL_ACCEPTANCE_GATE_20261129.md`). It adds NO control path and NO physical capability: no rig, no HIL evidence and no approved criteria exist, so any real verdict today is `CRITERIA_NOT_DEFINED`. §3 (physical robot control) remains NOT implemented; component 11 hardware acceptance remains open.
