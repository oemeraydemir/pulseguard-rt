# PulseGuard RT — Phase 2.0 Task 3
# Smart Sorting Cell — Godot 4.7.2 Digital Twin (3D Scene + Operator Panel)

**Status:** COMPLETE (visual + logic integration of the sorting-cell model)
**Evidence label:** `IMPLEMENTED` + `EXECUTION-TESTED` (Godot headless suite + 1600×900 renders)

---

## 1. Scope

Integrate the verified production sorting-cell model (`src/sorting_plc.h`, 60/60 C tests)
into the existing Godot 4.7.2 digital twin as a **3D Smart Sorting Cell scene** plus a
**compact operator panel**. The PLC model is the single source of truth; the scene adds
no second state machine.

## 2. Data honesty

This twin is **MODEL / FIXTURE-driven**. It runs a local deterministic `SortingRun`
(1:1 GD port of `src/sorting_plc.h`). There is **no bridge, no virtual_cell, no claim
of live QNX telemetry** — live integration is Task 8. The operator panel and every
screenshot carry an explicit "MODEL/FIXTURE-DRIVEN, NOT LIVE QNX" label.

## 3. Files created/modified

| File | Role |
|------|------|
| `src/sorting_plc.h` | (existing, unchanged behavior) authoritative C model |
| `godot/scenes/sorting_model.gd` | adapter / view-model (enums + statics), matches C |
| `godot/scenes/sorting_run.gd` | `SortingRun` state-machine instance (1:1 C port) |
| `godot/scenes/sorting_cell_3d.gd` | **new** 3D sorting-cell scene script |
| `godot/scenes/sorting_cell_3d.tscn` | **new** scene file (Geometry/Camera/Lights/WEnv) |
| `godot/scenes/sorting_panel.gd` | **new** operator panel (CanvasLayer HUD) |
| `godot/scenes/sorting_demo.gd` + `.tscn` | **new** composition entrypoint (cell + panel) |
| `godot/tests/headless_sorting_scene_test.gd` | **new** scene integration test suite |
| `godot/tests/shot_sorting_cell.gd` | **new** screenshot capture harness (1600×900) |

## 4. What the 3D scene contains

- **Conveyor** with infeed -> detect -> weigh -> classify -> transfer anchors and roller/arrow markings.
- **Detection sensor** (`DETECT`) through-beam with emissive beam that lights when a package is detected.
- **Weighing station** with digital readout + settle progress bar that fills as `WEIGHT_STABLE` approaches.
- **Classification scanner** (`CLASSIFY`) beam over the line.
- **Destinations** — physically distinct: Station A/B/C bins, a Manual Inspection table, and a Reject chute.
- **Articulate robot**: turret/shoulder/elbow/wrist/fingers, IK pose table, gripper tip tracked; the carried package rides the gripper during robot steps.
- **PLC cabinet**: CPU/DI/DO/COMM/SAFE modules, RUN/COMM/IO0/IO1/FAULT/SAFESTOP/PWR LEDs, step/cycles/dest labels.
- **Safety**: perimeter fence (mesh), hazard striping, andon tower (green/amber/red lamps), floor glow ring, protective curtain that turns red on SAFE_STOPPED.

## 5. Model-driven animation (single source of truth)

- `SortingRun.scan(dt, protective_stop)` is called every frame with real time (scan period clamped 1–60 ms).
- Package mesh **lerps** between per-step targets — no teleporting; it follows the gripper when the robot carries it.
- `SS_SAFE_STOPPED`: the package position, robot joints, LEDs, and counters **freeze** (no auto-resume); panel shows red "PROTECTIVE STOP (frozen, no auto-resume)".
- `SS_PROCESS_FAULT`: latched amber "PROCESS FAULT" with distinct coloring from SAFE_STOPPED.
- After a freeze, `reset_after_resume()` returns to IDLE; the interrupted package is never reprocessed (next cycle starts fresh).

## 6. Tests

### 6.1 Model/adapter parity (`headless_sorting_model_test.gd`)
56/56 PASS (matches the C model).

### 6.2 Scene integration (`headless_sorting_scene_test.gd`)
**PASS (0 fails)** covering:
- Scene instantiates (Geometry/Camera/Lights/WEnv), owns a `SortingRun`.
- Operator panel attached.
- HUD maps model step -> names; idle state.
- Settle-before-classify: destination only set after `WEIGHT_STABLE`.
- Routing counters: green→A, blue→B, red→C, yellow→manual (each == 1 in an isolated run).
- Manual vs Reject separation (REJECT_ROUTE is a distinct state).
- Protective freeze: SAFE_STOPPED preserves package, freezes counters/cycles.
- Resume: exactly one new completed cycle after reset, no frozen reprocessing.
- PROCESS_FAULT vs SAFE_STOPPED visually distinct in HUD and safety accent.

### 6.3 Regression
`headless_3d_test.gd` still PASS (existing cockpit preserved).

## 7. Visual evidence (1600×900)

Rendered with `shot_sorting_cell.gd` into
`artifacts/validation/product_integration_phase2_0/tests/task3_shots/`:

| File | View | Content |
|------|------|---------|
| `1_overview_run.png` | OVERVIEW | full line: conveyor, stations, robot, PLC, fence, panel |
| `2_weigh_settle.png` | WEIGH | weighing station + settle bar + readout |
| `3_green_to_A.png` | ROBOT | green package at gripper → Station A |
| `4_blue_to_B.png` | ROBOT | blue package → Station B |
| `5_red_to_C.png` | ROBOT | red package → Station C |
| `6_yellow_manual.png` | OVERVIEW | yellow package → Manual Inspection |
| `7_reject_route.png` | OVERVIEW | Reject route via REJECT_ROUTE |
| `8_protective_stop.png` | PLC | SAFE_STOPPED: red safety accent, frozen |
| `9_process_fault.png` | OVERVIEW | PROCESS_FAULT: amber accent, latched |
| `contact_sheet.png` | — | 3×3 composite of all nine renders |

**Inspection** (the vision model is unavailable in this session; verified
programmatically from the rendered PNGs):
- All shots are 1600×900 and non-empty (≈53–90% non-background pixels).
- Robot (orange) is present in the centre band of overview / robot / weigh views.
- Protective-stop shot shows a dominant red safety accent (≈6.8k red samples; ≈90% non-background) — distinct from the amber fault shot.
- Routing shots 3/4/5 differ in the centre (gripper) band by ≈29–31% pixel difference, confirming the green/blue/red packages render distinctly.

## 8. Commands

```
# import (register scripts)
Godot_v4.7.2-stable_win64_console.exe --headless --import .

# model parity
Godot_v4.7.2-stable_win64_console.exe --headless --path godot --script res://tests/headless_sorting_model_test.gd   # 56/56 PASS

# scene integration
Godot_v4.7.2-stable_win64_console.exe --headless --path godot --script res://tests/headless_sorting_scene_test.gd  # PASS

# regression
Godot_v4.7.2-stable_win64_console.exe --headless --path godot --script res://tests/headless_3d_test.gd            # PASS

# run demo scene
Godot_v4.7.2-stable_win64_console.exe --path godot --scene res://scenes/sorting_demo.tscn

# render screenshots
Godot_v4.7.2-stable_win64_console.exe --path godot --script res://tests/shot_sorting_cell.gd -- <out_dir>
```

## 9. Safety & process limits respected

- No QNX process-lifecycle operations.
- No latch / watchdog / out-of-bounds changes to the protective core.
- No hypervisor configuration.
- No AI protective control.
- No commit / push / deploy / release.

## 10. Remaining gaps

- **Task 8** will be the first point where this twin can claim live QNX telemetry. Until then every visual is labelled as model/fixture-driven.
- Screenshot **visual inspection** was done via programmatic pixel analysis (vision model unavailable); a human or vision-enabled review of the PNGs is still recommended before any presentation use.
