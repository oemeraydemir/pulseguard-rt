class_name SortingRun
extends RefCounted

## DEPRECATED (Phase C): test-only parity port of sorting_cell_scan().  NOT used by
## the Cockpit or the 3D scene any more (the production state is owned by the C
## model src/sorting_plc.h; Godot only renders it).  It does NOT contain the
## Phase B resume policy (interrupted package -> MANUAL_INSPECTION), so it is
## no longer a faithful mirror.  Kept (not deleted) only so old parity tests load.

## PulseGuard RT — Phase 2.0 Task 3
## ============================================================================
## The sorting-cell state machine instance — a 1:1 GD port of
## `sorting_cell_t` / `sorting_cell_scan()` in `src/sorting_plc.h`
## (the verified C model, 60/60 tests).  This is the single state machine the
## digital twin displays; it is NOT an independent second implementation.
##
## Uses SortingAdapter for enums and classification/routing helpers.

var recipe: Dictionary
var seed: int
var pkg_id_counter: int = 0
var current: Dictionary = {}
var has_current: bool = false
var step: int = SortingAdapter.PkgStep.IDLE
var step_ms: int = 0
var completed_cycles: int = 0
var fault_flags: int = 0
var cnt_A := 0
var cnt_B := 0
var cnt_C := 0
var cnt_manual := 0
var cnt_reject := 0

func _init(seed_val: int) -> void:
	recipe = SortingAdapter.recipe_defaults()
	seed = seed_val
	step = SortingAdapter.PkgStep.IDLE
	has_current = false

func start() -> void:
	has_current = true
	var res := SortingAdapter.next_package(pkg_id_counter, seed)
	seed = res[0]
	current = res[1]
	pkg_id_counter += 1
	current["processing_status"] = SortingAdapter.PkgProc.IN_PROGRESS
	current["current_station"] = SortingAdapter.PkgStation.INFEED

func scan(dt_ms: int, protective_stop: bool) -> void:
	var dwell := int(recipe["step_dwell_ms"])
	if protective_stop:
		if step != SortingAdapter.PkgStep.SAFE_STOPPED:
			fault_flags = fault_flags | 1
			step = SortingAdapter.PkgStep.SAFE_STOPPED
		return
	if step == SortingAdapter.PkgStep.SAFE_STOPPED:
		return
	if step != SortingAdapter.PkgStep.PROCESS_FAULT:
		step_ms += dt_ms
	match step:
		SortingAdapter.PkgStep.IDLE:
			if step_ms >= dwell:
				start(); step = SortingAdapter.PkgStep.INFEED; step_ms = 0
		SortingAdapter.PkgStep.INFEED:
			if step_ms >= dwell:
				current["current_station"] = SortingAdapter.PkgStation.IDENTIFICATION
				step = SortingAdapter.PkgStep.PACKAGE_DETECTED; step_ms = 0
		SortingAdapter.PkgStep.PACKAGE_DETECTED:
			if step_ms >= dwell:
				step = SortingAdapter.PkgStep.IDENTIFICATION; step_ms = 0
		SortingAdapter.PkgStep.IDENTIFICATION:
			if step_ms >= dwell:
				current["current_station"] = SortingAdapter.PkgStation.WEIGHING
				step = SortingAdapter.PkgStep.WEIGHING; step_ms = 0
		SortingAdapter.PkgStep.WEIGHING:
			if step_ms >= int(recipe["weight_settle_ms"]):
				step = SortingAdapter.PkgStep.WEIGHT_STABLE; step_ms = 0
		SortingAdapter.PkgStep.WEIGHT_STABLE:
			if step_ms >= dwell:
				current["current_station"] = SortingAdapter.PkgStation.CLASSIFICATION
				step = SortingAdapter.PkgStep.CLASSIFICATION; step_ms = 0
		SortingAdapter.PkgStep.CLASSIFICATION:
			if step_ms >= dwell:
				current["classification"] = SortingAdapter.classify(current, recipe)
				current["destination"] = SortingAdapter.destination_for(int(current["classification"]))
				current["current_station"] = SortingAdapter.PkgStation.CLASSIFICATION
				step = SortingAdapter.PkgStep.ROUTE_SELECTION; step_ms = 0
		SortingAdapter.PkgStep.ROUTE_SELECTION:
			if step_ms >= dwell:
				if int(current["destination"]) == SortingAdapter.PkgDest.MANUAL_INSPECTION:
					step = SortingAdapter.PkgStep.MANUAL_INSPECTION
				elif int(current["destination"]) == SortingAdapter.PkgDest.REJECT:
					step = SortingAdapter.PkgStep.REJECT_ROUTE
				else:
					step = SortingAdapter.PkgStep.CONVEYOR_INDEXING
				step_ms = 0
		SortingAdapter.PkgStep.CONVEYOR_INDEXING:
			if step_ms >= dwell:
				current["current_station"] = SortingAdapter.PkgStation.TRANSFER
				step = SortingAdapter.PkgStep.ROBOT_APPROACH; step_ms = 0
		SortingAdapter.PkgStep.ROBOT_APPROACH:
			if step_ms >= dwell:
				step = SortingAdapter.PkgStep.ROBOT_GRIP; step_ms = 0
		SortingAdapter.PkgStep.ROBOT_GRIP:
			if step_ms >= dwell:
				step = SortingAdapter.PkgStep.ROBOT_LIFT; step_ms = 0
		SortingAdapter.PkgStep.ROBOT_LIFT:
			if step_ms >= dwell:
				step = SortingAdapter.PkgStep.ROBOT_TRANSFER; step_ms = 0
		SortingAdapter.PkgStep.ROBOT_TRANSFER:
			if step_ms >= dwell:
				current["current_station"] = SortingAdapter.PkgStation.DESTINATION
				step = SortingAdapter.PkgStep.ROBOT_PLACE; step_ms = 0
		SortingAdapter.PkgStep.ROBOT_PLACE:
			if step_ms >= dwell:
				step = SortingAdapter.PkgStep.DESTINATION_VERIFY; step_ms = 0
		SortingAdapter.PkgStep.DESTINATION_VERIFY:
			if step_ms >= dwell:
				current["processing_status"] = SortingAdapter.PkgProc.COMPLETED
				current["current_station"] = SortingAdapter.PkgStation.DESTINATION
				match int(current["destination"]):
					SortingAdapter.PkgDest.STATION_A: cnt_A += 1
					SortingAdapter.PkgDest.STATION_B: cnt_B += 1
					SortingAdapter.PkgDest.STATION_C: cnt_C += 1
				completed_cycles += 1
				step = SortingAdapter.PkgStep.PACKAGE_COMPLETE; step_ms = 0
		SortingAdapter.PkgStep.PACKAGE_COMPLETE:
			if step_ms >= dwell:
				has_current = false
				step = SortingAdapter.PkgStep.IDLE; step_ms = 0
		SortingAdapter.PkgStep.MANUAL_INSPECTION:
			if step_ms >= dwell:
				current["processing_status"] = SortingAdapter.PkgProc.COMPLETED
				current["current_station"] = SortingAdapter.PkgStation.DESTINATION
				cnt_manual += 1
				completed_cycles += 1
				step = SortingAdapter.PkgStep.PACKAGE_COMPLETE; step_ms = 0
		SortingAdapter.PkgStep.REJECT_ROUTE:
			if step_ms >= dwell:
				current["processing_status"] = SortingAdapter.PkgProc.COMPLETED
				current["current_station"] = SortingAdapter.PkgStation.REJECT
				cnt_reject += 1
				completed_cycles += 1
				step = SortingAdapter.PkgStep.PACKAGE_COMPLETE; step_ms = 0
		SortingAdapter.PkgStep.PROCESS_FAULT:
			pass  # latched until reset

func reset_after_resume() -> void:
	step = SortingAdapter.PkgStep.IDLE
	step_ms = 0
	fault_flags = fault_flags & ~1
	has_current = false

func step_name() -> String:
	return SortingAdapter.STEP_NAMES[step] if step >= 0 and step < SortingAdapter.STEP_NAMES.size() else "?"

func summary() -> Dictionary:
	return {
		"step": step, "step_name": step_name(),
		"step_ms": step_ms,
		"has_current": has_current,
		"current": current,
		"completed_cycles": completed_cycles,
		"fault_flags": fault_flags,
		"cnt_A": cnt_A, "cnt_B": cnt_B, "cnt_C": cnt_C,
		"cnt_manual": cnt_manual, "cnt_reject": cnt_reject,
		"protective_stop": step == SortingAdapter.PkgStep.SAFE_STOPPED,
		"process_fault": step == SortingAdapter.PkgStep.PROCESS_FAULT,
	}
