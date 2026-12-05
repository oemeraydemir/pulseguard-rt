extends SceneTree

## Task 5.5 headless validation for the 3D robotic-cell cockpit.
## Run: godot --headless --path <godot> --script res://tests/headless_3d_test.gd
## Exit 0 = PASS, 1 = FAIL.

const GOOD := Color(0.240, 0.820, 0.520)
const BAD := Color(0.940, 0.320, 0.300)
const WARN := Color(0.980, 0.720, 0.220)
const NEUTRAL := Color(0.550, 0.600, 0.660)

var _fails: PackedStringArray = PackedStringArray()
var _done := false
var _view = null
var _ui = null

func _ck(cond: bool, msg: String):
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _initialize():
	_view = load("res://scenes/cell3d_view.tscn").instantiate()
	root.add_child(_view)
	_ui = load("res://main.tscn").instantiate()
	root.add_child(_ui)

func _process(_dt: float) -> bool:
	if _done:
		return true
	_done = true
	_run_checks()
	var n := _fails.size()
	print("RESULT fails=", n)
	if n == 0:
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)
	return true

func _find_label(node: Node, needle: String) -> bool:
	if node is Label and (node as Label).text == needle:
		return true
	for c in node.get_children():
		if _find_label(c, needle):
			return true
	return false

func _src(path: String) -> String:
	return FileAccess.get_file_as_string(path)

func _run_checks():
	# --- scene / viewport structure -----------------------------------------
	_ck(_view is SubViewportContainer, "cell3d_view.tscn instantiates a SubViewportContainer")
	_ck(_view.stretch == true, "3D viewport stretch enabled (resizes with panel)")
	var sv: SubViewport = _view.get_node("SubViewport")
	_ck(sv != null and sv is SubViewport, "embedded SubViewport present")
	_ck(sv.own_world_3d == true, "SubViewport owns its own World3D")
	var model = sv.get_node("RobotCell3D")
	_ck(model != null, "robot_cell_3d.tscn instanced inside the SubViewport")
	_ck(_view._continuous == false, "default render policy is render-on-change, not per-frame")

	# --- native 3D nodes -----------------------------------------------------
	var cam: Camera3D = model.get_node("Camera3D")
	var key: DirectionalLight3D = model.get_node("KeyLight")
	var fill: OmniLight3D = model.get_node("FillLight")
	var wenv: WorldEnvironment = model.get_node("WorldEnvironment")
	_ck(cam != null and cam.current, "three-quarter Camera3D is current")
	_ck(absf(cam.position.x) > 2.0 and cam.position.y > 2.0 and cam.position.z > 3.0,
		"camera uses an elevated three-quarter view")
	_ck(key != null and key.shadow_enabled, "DirectionalLight3D with shadows")
	_ck(fill != null, "OmniLight3D fill light")
	_ck(wenv != null and wenv.environment != null, "WorldEnvironment configured")
	_ck(model.get_mesh_count() >= 60, "procedural geometry built (%d meshes)" % model.get_mesh_count())

	# --- state colouring driven only by verified fields -----------------------
	_view.set_safety("NORMAL", GOOD, true, false)
	_ck(model._safety_mat.albedo_color.is_equal_approx(GOOD), "NORMAL -> green cell accents")
	_ck(model._lamp_mats[2].emission_energy_multiplier > 0.0
		and model._lamp_mats[0].emission_energy_multiplier == 0.0,
		"NORMAL -> green andon lamp only")
	_ck(model._curtain_mat.emission_energy_multiplier == 0.0, "NORMAL -> no intervention indicator")

	_view.set_safety("SAFE_STATE_ACTIVE", BAD, true, false)
	_ck(model._safety_mat.albedo_color.is_equal_approx(BAD), "SAFE_STATE_ACTIVE -> red cell accents")
	_ck(model._lamp_mats[0].emission_energy_multiplier > 0.0, "SAFE_STATE_ACTIVE -> red andon lamp")
	_ck(model._curtain_mat.emission_energy_multiplier > 0.0,
		"SAFE_STATE_ACTIVE -> protective-intervention indicator")

	_view.set_safety("NORMAL", GOOD, true, true)
	_ck(model._safety_mat.albedo_color.is_equal_approx(WARN), "STALE -> distinct amber, TCP still connected")
	_ck(model._linked == true, "STALE does not change TCP connection state")
	_ck(model._lamp_mats[1].emission_energy_multiplier > 0.0, "STALE -> amber andon lamp")

	_view.set_safety("SAFE_STATE_ACTIVE", BAD, false, false)
	_ck(model._safety_mat.albedo_color.is_equal_approx(NEUTRAL), "DISCONNECTED -> neutral gray accents")
	_ck(model._lamp_mats[0].emission_energy_multiplier == 0.0
		and model._lamp_mats[2].emission_energy_multiplier == 0.0,
		"DISCONNECTED -> all andon lamps off (no old snapshot shown as current)")
	_ck(key.light_energy < 1.0, "DISCONNECTED -> dimmed lighting")

	_view.set_safety("SOME_UNRECOGNISED_VALUE", NEUTRAL, true, false)
	_ck(model._safety_mat.albedo_color.is_equal_approx(NEUTRAL),
		"UNKNOWN/INVALID -> neutral gray, never rendered as NORMAL")
	_ck(model._lamp_mats[2].emission_energy_multiplier == 0.0,
		"UNKNOWN/INVALID -> no green NORMAL lamp")
	_ck(_view._state_col.is_equal_approx(NEUTRAL) and _view._linked == true,
		"3D view keeps Task 5.2-compatible _state_col / _linked fields")

	# --- Task 5.6: PLC-driven motion (real telemetry, not a timer-based demo) --
	var model_src := _src("res://scenes/robot_cell_3d.gd")
	var view_src := _src("res://scenes/cell3d_view.gd")
	_ck(model_src.contains("set_plc"), "3D model exposes set_plc() driven by live PLC state")
	_ck(model_src.contains("POSE_TABLE"), "3D model maps verified PLC states to arm poses")
	_ck(not model_src.contains("create_tween") and not model_src.contains("AnimationPlayer"),
		"3D model uses pose interpolation, NOT a tween/animation player (no fake cycles)")
	_ck(model_src.contains("_frozen") and model_src.contains("protective_active"),
		"3D model freezes motion when link down / PLC unavailable / protective stop")
	_ck(view_src.contains("UPDATE_ONCE") and view_src.contains("UPDATE_ALWAYS"),
		"3D viewport renders during live motion, rests otherwise (low idle GPU)")

	# functional: set_plc drives targets and freezes correctly
	model.set_plc("GRIP", true, false, true)
	_ck(model._plc_state == "GRIP", "set_plc records the verified PLC state")
	_ck(model._jtarget["grip"] > 0.8, "GRIP pose closes the gripper (target grip closed)")
	_ck(not model._frozen, "motion allowed with PLC available and no protective stop")
	model.set_plc("LIFT", false, false, true)
	_ck(model._frozen == true, "PLC data unavailable -> animation frozen")
	model.set_plc("CARRY", true, true, true)
	_ck(model._frozen == true, "SAFE_STATE_ACTIVE -> animation frozen")
	model.set_plc("IDLE", true, false, false)
	_ck(model._frozen == true, "TCP link down -> animation frozen")

	# --- HMI integration + Task 5.2 preservation -----------------------------
	_ck(_ui._cell is SubViewportContainer, "main.tscn center panel now hosts the 3D viewport")
	_ck(_find_label(_ui, "LIVE PROTECTIVE TELEMETRY"), "explicit LIVE PROTECTIVE TELEMETRY badge")
	_ck(_find_label(_ui, "ILLUSTRATIVE 3D MODEL"), "explicit ILLUSTRATIVE 3D MODEL badge")
	_ck(_find_label(_ui, "PLC MOTION DATA: NOT AVAILABLE"), "explicit PLC MOTION DATA: NOT AVAILABLE badge")
	_ck(_find_label(_ui, "OBSERVED STATE CHANGES — sampled telemetry, not a complete event log"),
		"Task 5.2 observed-state-changes timeline label preserved")
	_ck(_ui._conn_text != null and _ui._fresh_label != null and _ui._quality_label != null,
		"Task 5.2 TCP link / freshness / snapshot-quality panel preserved")
	_ck(_ui._history is Array, "Task 5.2 timeline data structure preserved")

	# --- read-only / no control commands -------------------------------------
	var forbidden: PackedStringArray = PackedStringArray([
		"put_data(", "put_packet(", "put_utf8_string(", ".send(", "send_bytes",
		"SIGUSR1", "kill -USR", "control_socket",
	])
	var targets: PackedStringArray = PackedStringArray([
		"res://main.gd", "res://bridge_client.gd", "res://bridge_snapshot.gd",
		"res://cell_illustration.gd", "res://scenes/robot_cell_3d.gd",
		"res://scenes/cell3d_view.gd",
	])
	var clean := true
	for p in targets:
		var s := _src(p)
		for tok in forbidden:
			if s.contains(tok):
				clean = false
				print("  forbidden token ", tok, " in ", p)
	_ck(clean, "NO control / recovery / socket-write commands in any cockpit source")
