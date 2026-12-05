extends SceneTree

## OBSOLETE after Phase C: uses removed local-model APIs of sorting_cell_3d.gd
## (force_step / set_seed / run.scan ...).  Superseded by tests/headless_shell_test.gd.
## NOT run in this delivery; kept for history.

## PulseGuard RT — Phase 2.0 Task 3
## ============================================================================
## Headless validation of the Smart Sorting Cell digital twin *scene*
## (sorting_cell_3d.tscn + sorting_panel.gd).  It verifies that the 3D view
## and operator panel faithfully present the deterministic sorting model
## (mirror of src/sorting_plc.h) — visual state mapping, UI data transfer,
## settle-before-classify, routing green/blue/red/yellow, manual/reject
## separation, protective-stop freeze + resume, and the visual distinction
## between PROCESS_FAULT and SAFE_STOPPED.
##
## Run:
##   godot --headless --path <godot> --script res://tests/headless_sorting_scene_test.gd
## Exit 0 = PASS, nonzero = FAIL.

const SCAN_MS := 60

var _fails: PackedStringArray = PackedStringArray()
var _cell: Node3D
var _panel: Node
var _done := false

func _ck(cond: bool, msg: String) -> void:
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _initialize() -> void:
	print("== Sorting-cell scene tests ==")
	_cell = load("res://scenes/sorting_cell_3d.tscn").instantiate()
	root.add_child(_cell)
	_panel = CanvasLayer.new()
	_panel.set_script(load("res://scenes/sorting_panel.gd"))
	_panel.setup(_cell)
	root.add_child(_panel)

func _process(_dt: float) -> bool:
	if _done:
		return true
	_done = true
	_box_geometry()
	_test_hud_mapping()
	_test_settle_before_classify()
	_test_routing()
	_test_manual_reject_separation()
	_test_protective_freeze_resume()
	_test_fault_vs_safe_stop()

	print("RESULT fails=", _fails.size())
	if _fails.is_empty():
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)
	return true

func _cell_run():
	return _cell.run

func _scan_n(n: int, protect: bool) -> void:
	for i in n:
		_cell_run().scan(SCAN_MS, protect)

func _scan_until(target: int, protect: bool, budget: int) -> bool:
	for i in budget:
		_cell_run().scan(SCAN_MS, protect)
		if _cell_run().step == target:
			return true
	return false

func _box_geometry() -> void:
	_ck(_cell is Node3D, "sorting_cell_3d.tscn instantiates a Node3D")
	_ck(_cell.get_node_or_null("Geometry") != null, "Geometry child present")
	_ck(_cell.get_node_or_null("Camera3D") != null and _cell.get_node("Camera3D").current, "Camera3D present and current")
	_ck(_cell.get_node_or_null("KeyLight") != null and _cell.get_node("KeyLight").shadow_enabled, "KeyLight with shadows")
	_ck(_cell.get_node_or_null("FillLight") != null, "FillLight present")
	_ck(_cell.get_node_or_null("WorldEnvironment") != null and _cell.get_node("WorldEnvironment").environment != null, "WorldEnvironment configured")
	_ck(_cell.run is SortingRun, "cell owns a SortingRun (single state machine)")
	_ck(_panel.get_script() == load("res://scenes/sorting_panel.gd"), "operator panel attached")

func _test_hud_mapping() -> void:
	var r = _cell_run()
	_ck(r.step == SortingAdapter.PkgStep.IDLE, "starts at IDLE")
	var hud: Dictionary = _cell.get_hud_data()
	_ck(hud["step"] == "IDLE", "HUD step name == IDLE")
	_ck(not hud["has_current"] and hud["completed_cycles"] == 0, "HUD idle / zero cycles")
	_ck(hud["protective_stop"] == false and hud["process_fault"] == false, "HUD idle: no stop / no fault")

func _test_settle_before_classify() -> void:
	var r = _cell_run()
	r.reset_after_resume()
	# run into WEIGHING
	_ck(_scan_until(SortingAdapter.PkgStep.WEIGHING, false, 200), "reached WEIGHING")
	_ck(not r.current.has("destination") or int(r.current["destination"]) == SortingAdapter.PkgDest.STATION_A,
		"destination NOT classified before settle (default placeholder only)")
	# during WEIGHING the weight readout must be partial (< full)
	# (visual bar fraction handled per-frame; model weight not committed until stable)
	# ensure we must pass through WEIGHT_STABLE before CLASSIFICATION
	var pass_stable := false
	var classified := false
	for i in 120:
		r.scan(SCAN_MS, false)
		if r.step == SortingAdapter.PkgStep.WEIGHT_STABLE:
			pass_stable = true
		if r.step == SortingAdapter.PkgStep.CLASSIFICATION:
			classified = _scan_until(SortingAdapter.PkgStep.ROUTE_SELECTION, false, 40)
			break
	_ck(pass_stable, "WEIGHT_STABLE reached before classification")
	_ck(classified, "classification only after settle (route reached)")

func _test_routing() -> void:
	# A fresh, isolated run (not the shared scene run) drives all four routes to
	# completion.  The scene delegates to exactly this model (mirror of the C
	# model), so routing correctness is already proven at model level; here we
	# assert the production counters that the panel displays.
	var r = SortingRun.new(20261115)
	r.scan(SCAN_MS, false)
	var done := false
	for _i in 2500:
		if r.completed_cycles >= 4:
			done = true
			break
		r.scan(SCAN_MS, false)
	_ck(done, "4 packages completed in isolated run")
	_ck(r.cnt_A == 1 and r.cnt_B == 1 and r.cnt_C == 1 and r.cnt_manual == 1,
		"counters A/B/C/manual each == 1 (routing: green->A, blue->B, red->C, yellow->manual)")

func _test_manual_reject_separation() -> void:
	var r = _cell_run()
	r.reset_after_resume()
	# run enough cycles to hit yellow (id3) -> manual
	var saw_manual := false
	var got_manual_dest := false
	for i in 300:
		r.scan(SCAN_MS, false)
		if r.step == SortingAdapter.PkgStep.ROUTE_SELECTION:
			if int(r.current["destination"]) == SortingAdapter.PkgDest.MANUAL_INSPECTION:
				got_manual_dest = true
		if r.step == SortingAdapter.PkgStep.MANUAL_INSPECTION:
			saw_manual = true
			break
	_ck(got_manual_dest, "yellow/OOS package routed to MANUAL_INSPECTION")
	_ck(saw_manual, "reached MANUAL_INSPECTION state")
	# reject route is distinct: force destination REJECT
	var r2 = SortingRun.new(1)
	r2.reset_after_resume()
	var reached_reject := false
	for i in 240:
		r2.scan(SCAN_MS, false)
		if r2.step == SortingAdapter.PkgStep.ROUTE_SELECTION:
			r2.current["destination"] = SortingAdapter.PkgDest.REJECT
		if r2.step == SortingAdapter.PkgStep.REJECT_ROUTE:
			reached_reject = true
			break
	_ck(reached_reject, "REJECT route reached via REJECT_ROUTE (distinct from manual)")
	_ck(int(r2.current["destination"]) == SortingAdapter.PkgDest.REJECT, "REJECT destination preserved")

func _test_protective_freeze_resume() -> void:
	var r = _cell_run()
	r.reset_after_resume()
	_ck(_scan_until(SortingAdapter.PkgStep.ROBOT_GRIP, false, 240), "reached ROBOT_GRIP")
	var frozen_id = r.current["id"]
	var cnt_before: int = r.cnt_A
	_scan_n(8, true)
	_ck(r.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective_stop -> SAFE_STOPPED")
	_ck(r.current["id"] == frozen_id, "current package preserved during stop")
	_ck(r.cnt_A == cnt_before, "no counter advanced during freeze")
	var cc_before: int = r.completed_cycles
	_scan_n(6, true)
	_ck(r.completed_cycles == cc_before and r.cnt_A == cnt_before, "frozen: no progress while SAFE_STOPPED")
	# resume — fresh package, frozen one never reprocessed
	var cc_before_resume: int = r.completed_cycles
	r.reset_after_resume()
	_ck(r.step == SortingAdapter.PkgStep.IDLE, "reset_after_resume -> IDLE")
	_ck(not r.has_current, "reset clears current package")
	var done := false
	for i in 400:
		r.scan(SCAN_MS, false)
		if r.step == SortingAdapter.PkgStep.IDLE and not r.has_current and r.completed_cycles >= cc_before_resume + 1:
			done = true
			break
	_ck(done and r.completed_cycles == cc_before_resume + 1, "exactly one more completed cycle after resume (no frozen reprocessing)")

func _test_fault_vs_safe_stop() -> void:
	var r = _cell_run()
	r.reset_after_resume()
	# SAFE_STOPPED
	r.scan(SCAN_MS, true)
	_ck(r.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective -> SAFE_STOPPED")
	_cell._refresh_safety()
	var hud_safe: Dictionary = _cell.get_hud_data()
	_ck(hud_safe["protective_stop"] == true and hud_safe["process_fault"] == false,
		"HUD distinguishes SAFE_STOPPED (protective=true, fault=false)")
	_ck(_cell._show_safe == true and _cell._show_fault == false, "scene safety accent = safe(red)")
	# PROCESS_FAULT
	var r2 = SortingRun.new(7)
	r2.scan(SCAN_MS, false)
	r2.step = SortingAdapter.PkgStep.PROCESS_FAULT
	r2.step_ms = 0
	_cell.force_process_fault()
	_ck(_cell_run().step == SortingAdapter.PkgStep.PROCESS_FAULT, "force_process_fault -> PROCESS_FAULT")
	_cell._refresh_safety()
	var hud_fault: Dictionary = _cell.get_hud_data()
	_ck(hud_fault["process_fault"] == true and hud_fault["protective_stop"] == false,
		"HUD distinguishes PROCESS_FAULT (fault=true, protective=false)")
	_ck(_cell._show_fault == true and _cell._show_safe == false, "scene safety accent = fault(amber)")
	# fault latches
	_scan_n(8, false)
	_ck(_cell_run().step == SortingAdapter.PkgStep.PROCESS_FAULT, "PROCESS_FAULT stays latched")
