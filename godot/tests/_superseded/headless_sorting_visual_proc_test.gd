extends SceneTree

## OBSOLETE after Phase C: uses removed local-model APIs of sorting_cell_3d.gd
## (force_step / set_seed / run.scan ...).  Superseded by tests/headless_shell_test.gd.
## NOT run in this delivery; kept for history.

## PulseGuard RT — Phase 2.0 Task 3.2
## ============================================================================
## Visual / physical-process correction tests for the Smart Sorting Cell.
##
## Verifies, against the scene code and the C-model ordering (mirror of
## src/sorting_plc.h):
##   * Weighing representation: package rests ON the weigh platform during the
##     weigh/settle step and is NOT held by the gripper.
##   * No classification / destination before WEIGHT_STABLE.
##   * Protective stop: red safety curtain is confined to the cell safety
##     perimeter (never a full-screen sheet), the andon lamp turns red, the
##     operator panel reads "PROTECTIVE STOP — MOTION FROZEN", robot joints and
##     package position freeze at the stop pose, and there is no auto-resume.
##
## Run:
##   godot --headless --path <godot> --script res://tests/headless_sorting_visual_proc_test.gd
## Exit 0 = PASS, nonzero = FAIL.

const SCAN_MS := 60

var _fails: PackedStringArray = PackedStringArray()
var _demo: Node3D
var _cell: Node3D
var _done := false

func _ck(cond: bool, msg: String) -> void:
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _initialize() -> void:
	print("== Sorting-cell visual / process-correction tests ==")

func _scan_until(target: int, protect: bool, budget: int) -> bool:
	var r = _cell.run
	for i in budget:
		r.scan(SCAN_MS, protect)
		if r.step == target:
			return true
	return false

func _process(_dt: float) -> bool:
	if _done:
		return true
	_done = true
	_demo = load("res://scenes/sorting_demo.tscn").instantiate()
	root.add_child(_demo)
	_cell = _demo.cell
	if _cell == null:
		_ck(false, "demo scene builds the cell")
		_finish()
		return true
	_test_weigh_representation()
	_test_classify_after_settle()
	_test_protective_stop_visual()
	_test_no_auto_resume()
	_finish()
	return true

func _finish() -> void:
	print("RESULT fails=", _fails.size())
	if _fails.is_empty():
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)

func _force_weigh_state() -> void:
	# Deterministically place the scene in a WEIGHING state with a blue package.
	var r = _cell.run
	r.reset_after_resume()
	for i in 60:
		r.scan(SCAN_MS, false)
		if r.has_current:
			break
	r.has_current = true
	var p := {}
	p["id"] = 7
	p["color"] = 1
	p["measurement_status"] = SortingAdapter.MeasStatus.MEASURED
	p["width_cm"] = 22
	p["height_cm"] = 18
	p["length_cm"] = 24
	p["weight_g"] = 550
	p["classification"] = SortingAdapter.PkgClass.BLUE_MEDIUM
	p["destination"] = SortingAdapter.PkgDest.STATION_B
	p["current_station"] = SortingAdapter.PkgStation.WEIGHING
	r.current = p
	r.step = SortingAdapter.PkgStep.WEIGHING
	r.step_ms = 200
	_cell._spawn_active_package()
	# snap the package straight to the weigh target so no lerp wait is needed
	_cell._pkg_pos = _cell._belt_target_for_step()
	_cell._pkg_target = _cell._pkg_pos

func _test_weigh_representation() -> void:
	_force_weigh_state()
	_cell._process(0.016)  # one settle frame
	var pos: Vector3 = _cell._pkg_pos
	_ck(pos.x > -2.5 and pos.x < -1.5, "package rests at the weigh station (x=%s)" % str(pos.x))
	_ck(pos.y > 0.85 and pos.y < 1.05, "package sits ON the weigh platform (y=%s)" % str(pos.y))
	_ck(absf(pos.z - 1.8) < 0.01, "package centred on the line (z=%s)" % str(pos.z))
	_ck(_cell._carried != null and _cell._carried.visible == false, "package NOT held by the gripper during weighing")
	_ck(_cell._show_safe == false and _cell._show_fault == false, "no safety/accent overlay during weighing")

func _test_classify_after_settle() -> void:
	var r = _cell.run
	r.reset_after_resume()
	if not _scan_until(SortingAdapter.PkgStep.WEIGHING, false, 200):
		_ck(false, "(classify) reached WEIGHING")
		return
	var pass_stable := false
	var classified := false
	for i in 140:
		r.scan(SCAN_MS, false)
		if r.step == SortingAdapter.PkgStep.WEIGHT_STABLE:
			pass_stable = true
		if r.step == SortingAdapter.PkgStep.CLASSIFICATION:
			classified = _scan_until(SortingAdapter.PkgStep.ROUTE_SELECTION, false, 40)
			break
	_ck(pass_stable, "WEIGHT_STABLE reached before classification")
	_ck(classified, "classification (route) only after settle")

func _test_protective_stop_visual() -> void:
	var r = _cell.run
	r.reset_after_resume()
	if not _scan_until(SortingAdapter.PkgStep.ROBOT_GRIP, false, 240):
		_ck(false, "(protect) reached ROBOT_GRIP")
		return
	_cell.set_protective_stop(true)
	for i in 8:
		_cell._process(0.016)
	_ck(r.step == SortingAdapter.PkgStep.SAFE_STOPPED, "protective stop -> SAFE_STOPPED")
	_ck(_cell._show_safe == true, "safety accent = safe (red)")
	var lamp0: StandardMaterial3D = _cell._lamp_mats[0]
	_ck(lamp0.albedo_color == _cell.BAD, "andon red lamp is lit")
	_ck(_cell._andon_light.light_energy > 0.0, "andon light energy on")
	# frozen pose
	var joints0: Dictionary = _cell._joints.duplicate()
	var pos0: Vector3 = _cell._pkg_pos
	for i in 10:
		_cell._process(0.016)
	var joints1: Dictionary = _cell._joints
	var pos1: Vector3 = _cell._pkg_pos
	_ck(joints1["yaw"] == joints0["yaw"] and joints1["shoulder"] == joints0["shoulder"]
		and joints1["elbow"] == joints0["elbow"] and joints1["wrist"] == joints0["wrist"],
		"robot joints frozen at the stop pose")
	_ck(pos1 == pos0, "package position frozen during stop")
	# curtain confined to the safety perimeter (frame, not full-screen sheet)
	var curtain = _cell.get_node_or_null("Geometry/ProtectiveCurtain")
	_ck(curtain != null, "ProtectiveCurtain group exists")
	if curtain:
		var front_max_w := 0.0
		var count := 0
		for ch in curtain.get_children():
			if ch is MeshInstance3D:
				count += 1
				var sz: Vector3 = ch.mesh.size
				if ch.position.z > 0.0:
					front_max_w = maxf(front_max_w, sz.x)
		_ck(count >= 4, "curtain = multiple perimeter strips (count=%d)" % count)
		_ck(front_max_w <= 1.2, "no full-width curtain sheet at the front (max front strip w=%s)" % str(front_max_w))
	_ck(_cell._curtain_mat.albedo_color.a <= 0.35,
		"curtain opacity kept low (a=%s)" % str(_cell._curtain_mat.albedo_color.a))
	# operator panel text (drive the panel update directly — it is throttled to
	# 0.15 s in _process, which may not elapse within this short test window)
	var panel = _demo._panel
	if panel != null:
		panel._update()
		var stl: Label = panel._labels["status"]
		_ck(stl.text == "PROTECTIVE STOP — MOTION FROZEN",
			"operator panel shows 'PROTECTIVE STOP — MOTION FROZEN'")
	else:
		_ck(false, "operator panel status label reachable")

func _test_no_auto_resume() -> void:
	var r = _cell.run
	_ck(r.step == SortingAdapter.PkgStep.SAFE_STOPPED, "still SAFE_STOPPED before resume check")
	var cc0: int = r.completed_cycles
	for i in 12:
		r.scan(SCAN_MS, true)
	_ck(r.step == SortingAdapter.PkgStep.SAFE_STOPPED, "no auto-resume while protective stays asserted")
	_ck(r.completed_cycles == cc0, "no cycle progress while stopped")
	var cc1: int = r.completed_cycles
	r.reset_after_resume()
	_ck(r.step == SortingAdapter.PkgStep.IDLE, "reset_after_resume -> IDLE")
	_ck(not r.has_current, "reset clears the current package")
	var done := false
	for i in 400:
		r.scan(SCAN_MS, false)
		if r.step == SortingAdapter.PkgStep.IDLE and not r.has_current and r.completed_cycles >= cc1 + 1:
			done = true
			break
	_ck(done and r.completed_cycles == cc1 + 1, "exactly one fresh cycle after resume (no frozen reprocessing)")
