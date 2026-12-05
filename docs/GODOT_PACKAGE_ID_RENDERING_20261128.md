# Godot package-ID rendering (lane + AMR cargo) — 2026-11-28

Status: SOURCE IMPLEMENTED, HOST TESTED (Godot 4.7.2 headless). Not visually accepted, not live-QNX-bridge evidence, not physical-equipment evidence.

## Data path (inspected)
D13 snapshot `lane_id[8]` / `cargo_id[6]` / `hand_package_id` -> bridge JSON -> `BridgeSnapshot.parse_four_arm` -> `FourArmTwinState.from_live` / `FourArmReplay.twin_state()` (canonical state, per-arm) -> `dispatch_cell.apply_four_arm_state` -> `FourArmTwinState.identity_plan()` -> `_fa_set_stack` -> carton `MeshInstance3D` (`FACarton_<kind>_<ZONE>_<n>`) with child `PackageLabel` (Label3D) and metadata `fa_kind, fa_zone, fa_zone_index, fa_slot, fa_key, fa_package_id, fa_identity, fa_flag`.
Live and replay both enter through the same canonical state and the same `identity_plan()`; there is no second mapping.

## Behaviour
| Case | Result |
|---|---|
| zero packages | no carton |
| count N, N valid ids | slot k shows `#id[k]`; unchanged package keeps its carton instance |
| ids absent | N cartons, all "ID n/a", diagnostic `lane/cargo IDs MISSING` in arm text |
| ids.size != count | N (authoritative) cartons, ALL "ID n/a" (nothing truncated, padded or guessed), diagnostic MISMATCH |
| invalid element (negative, NOT_RECORDED, >uint32, fractional) | only that carton "ID n/a"; neighbours keep ids |
| duplicate ids | drawn as given, repeats labelled "#id dup" (wire contract has no uniqueness rule; display diagnostic only) |
| id 0 | VALID (model counter starts at 0) |
| removal / replacement | removed package's carton is released (hidden, id+label cleared); id never transferred |
| replay frame without ids | state layer -> INVALID, no values, no cartons (ids stay missing; nothing inferred) |
| held package | separate `held` mesh + label; never touches lane/cargo cartons |

State layer (C validator, PGRT, `FourArmTwinState`) still rejects absent/mismatched ids as a whole-snapshot INVALID — unchanged. The renderer logic is defense-in-depth. Counts above lane/cargo capacity are not clamped by the renderer (upstream rejects them); documented limitation.
Observational only: no inconsistency here becomes a protective decision.

## Defects fixed on the way
1. `FourArmTwinState.content_key` ignored ids -> an id-only change at equal counts/revision was skipped as "identical content".
2. `leave_four_arm_mode` hid only `_fa_root`; cargo cartons (children of shared AMR nodes) and the held label stayed.
Both were reproduced by mutation (reverting each fix fails 8 resp. 2 checks of the new test).

## Test
`godot/tests/headless_package_id_render_test.gd` — 68 checks, instantiated scene nodes + metadata + tree walk.

## Addendum: 2D overview and Evidence Explorer (2026-11-28)
`OverviewFourArm.arm_view()` now carries `line3` (lane ids) and `line4` (AMR cargo ids), built by `OverviewFourArm.ids_line()` from `FourArmTwinState.identity_plan()` (the same interpretation as the 3D scene).
Live (`build_model`) and replay (`FourArmReplay.overview_model()`, rendered by the Evidence Explorer) share it. Format: `lane: #1000 #1001`, `cargo: none`, first 3 ids then `+N`, `(dup)` flag,
`n/a` per invalid entry, `ids n/a (MISSING|MISMATCH)` when the list is absent/mismatched; non-OBSERVED records show no ids. Test: `headless_overview_package_id_test.gd` (27 checks, mutation-checked).
Pixel layout / legibility NOT visually inspected (headless).
