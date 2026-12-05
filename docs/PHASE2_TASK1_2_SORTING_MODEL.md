# PulseGuard RT — Phase 2.0 Task 1 + Task 2: Smart Sorting Cell Domain Model & PLC State Machine

- **Status:** IMPLEMENTED + EXECUTION-TESTED (host unit-test suite on the QNX 8.0 guest)
- **Date:** 2026-11-15
- **Evidence:**
  - `src/sorting_plc.h` — the authoritative deterministic model (Task 1 domain model + Task 2 PLC state machine)
  - `tool/t_sorting_plc.c` — 60 focused unit tests
  - `tool/run_sorting_plc_tests.sh` — host wrapper (cross-build via `qcc -V gcc_ntox86_64` → scp to guest → run)
  - `artifacts/validation/product_integration_phase2_0/tests/sorting_plc_tests_output.txt` — 60/60 PASS
  - `artifacts/validation/product_integration_phase2_0/build/task1_2/t_sorting_plc` — built guest binary

---

## 1. Scope and non-negotiable rules honored

This milestone delivers the **production domain model** (Task 1) and the **deterministic
PLC state machine** (Task 2) for the Smart Sorting Cell. It is a **pure C** model with
no QNX dependency, so it is host-testable and replayable.

The following Phase 2.0 rules were respected:

- **No lifecycle/guest process operations** — the test is a standalone process; no
  `slay`/launch of production services was performed.
- **No watchdog-threshold widening, no OOB disable, no protective-latch clearing** —
  this milestone did not touch the protective core at all.
- **No commit / push / deploy / release.**
- **Never claimed hypervisor integration** — not in scope here.
- The model is **fail-closed by construction**: a `protective_stop` input preempts
  production into `SAFE_STOPPED` and freezes the current package.

## 2. Task 1 — production domain model

`sorting_plc.h` defines:

| Symbol | Meaning |
|---|---|
| `package_t` | package identity (id), color, envelope dimensions (cm), mass (g), measurement status, classification, destination, current station, processing status |
| `sorting_recipe_t` | **configurable** production recipe thresholds (green/blue/red bounds, settle & step dwell) |
| `pkg_class_t` | `GREEN_SMALL_LIGHT`, `BLUE_MEDIUM`, `RED_LARGE_HEAVY`, `YELLOW_UNKNOWN_OOS` |
| `pkg_dest_t` | `STATION_A/B/C`, `MANUAL_INSPECTION`, `REJECT` |
| `sorting_pkg_rng()` | deterministic seeded LCG (Numerical Recipes) driving the package sequence |
| `sorting_next_package()` | deterministic package generation; same seed → identical sequence |

Key design point: classification thresholds are **not hardcoded industrial constants**;
they live in a `sorting_recipe_t` that callers configure. Changing a threshold changes
classification (proven in tests).

## 3. Task 2 — deterministic PLC state machine

`sorting_cell_t` owns a **21-state** production machine (`SS_IDLE` … `SS_SAFE_STOPPED`).
Every transition is a real sequential step; a package **never teleports** to a
destination without the corresponding process transition. The machine owns the process
state (station, classification, destination, processing status, destination counters).

Notable behaviors:

- **Weighing settling:** `SS_WEIGHING` does not advance to `SS_WEIGHT_STABLE` until the
  configured `weight_settle_ms` elapses (default 400 ms > nominal step dwell 350 ms).
- **Classification/routing** happen only after the stable-weight step, using the recipe.
- **Routing:** green → A, blue → B, red → C, yellow/unknown (or any out-of-spec) →
  manual inspection; an explicit `REJECT` destination routes to `SS_REJECT_ROUTE`.
- **Protective stop:** `protective_stop=1` preempts into `SS_SAFE_STOPPED`, latches a
  fault flag, freezes the current package (identity/station preserved), and halts the
  step timer. `sorting_cell_reset_after_resume()` clears the stop, returns to `SS_IDLE`,
  and restarts with a **fresh** package — the frozen package is never double-processed.
- **PROCESS_FAULT** is a latched state (timer frozen); a protective stop still overrides it.

## 4. Test evidence (60/60 PASS on the QNX guest)

Required validation cases and their outcomes:

| # | Case | Result |
|---|---|---|
| 1 | Generation determinism (same seed → identical sequence) | PASS |
| 2 | Fresh attributes per class (green/blue/red/yellow) | PASS |
| 3 | Default-recipe classification | PASS |
| 4 | Configurable recipe changes classification | PASS |
| 5 | Destination mapping (green→A, blue→B, red→C, yellow→manual) | PASS |
| 6 | Full cycle IDLE→…→PACKAGE_COMPLETE→IDLE; step sequence strictly sequential (+1 transitions, no teleporting); counters/status verified | PASS |
| 7 | Weighing settle: WEIGHING held exactly 4 scans (400 ms > 350 ms) before WEIGHT_STABLE | PASS |
| 8 | protective_stop freeze: package preserved, timer frozen, no counter advanced | PASS |
| 9 | Resume: reset_after_resume → IDLE, fresh package starts, frozen package not re-run (exactly one completed cycle) | PASS |
| 10 | Lifecycle ordering: station monotonic, TRANSFER before DESTINATION, DESTINATION only post-transfer, completed package at DESTINATION | PASS |
| 11 | Multi-package counter accuracy (8 pkgs → A:2, B:2, C:2, manual:2; reject:0) | PASS |
| 12 | Reject route (REJECT → REJECT_ROUTE → cnt_reject) | PASS |
| 13 | PROCESS_FAULT latch (stays put, timer frozen; protective stop still wins) | PASS |

Guest result line: `RESULT checks=60 fails=0` / `RESULT PASS`.

## 5. Integration boundary

The model is unit-tested standalone. Wiring it into the live QNX `virtual_cell`
(so the conveyor/robot/scene react to the sorting cell) is **Task 8 (integration and
validation)** and is intentionally deferred — we will not claim a live sorting
demonstration until that integration is executed and verified.
