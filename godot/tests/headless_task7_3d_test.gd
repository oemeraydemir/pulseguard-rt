extends SceneTree

## Task 7 headless validation for the genuine 3D robotic cell:
## articulated robot + industrial PLC cabinet + carried workpiece + safety state.
## Run: godot --headless --path <godot> --script res://tests/headless_task7_3d_test.gd
## Exit 0 = PASS, 1 = FAIL.

const GOOD := Color(0.240, 0.820, 0.520)
const BAD := Color(0.940, 0.320, 0.300)
const WARN := Color(0.980, 0.720, 0.220)
const NEUTRAL := Color(0.550, 0.600, 0.660)

var _fails: PackedStringArray = PackedStringArray()
var _done := false
var _model = null

func _ck(cond: bool, msg: String):
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _initialize():
	var view = load("res://scenes/cell3d_view.tscn").instantiate()
	root.add_child(view)
	_model = view.get_node("SubViewport/RobotCell3D")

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

func _run_checks():
	var m = _model

	# --- genuine articulated robot structure --------------------------------
	_ck(m._arm_root != null, "robot arm root present")
	_ck(m._turret != null, "rotating base/turret pivot present")
	_ck(m._shoulder != null, "shoulder pivot present")
	_ck(m._elbow != null, "elbow pivot present")
	_ck(m._wrist != null, "wrist pivot present")
	_ck(m._finger_l != null and m._finger_r != null, "two-finger gripper pivots present")
	_ck(m._carried_part != null and m._carried_part is MeshInstance3D,
		"carried workpiece node present (gripper-mounted)")

	# --- genuine 3D PLC cabinet ---------------------------------------------
	_ck(m._plc_root != null, "3D PLC cabinet root present")
	_ck(not m._plc_leds.is_empty(), "PLC status-LED materials created")
	for name in ["PWR", "RUN", "COMM", "FAULT", "SAFESTOP"]:
		_ck(m._plc_leds.has(name), "PLC LED '%s' exists" % name)
	_ck(m._plc_step_label != null, "PLC CPU state readout (Label3D) present")
	_ck(m._plc_cycles_label != null, "PLC CPU cycles readout (Label3D) present")
	_ck(m.get_mesh_count() > 118, "procedural geometry grew with PLC/platform/stations (%d meshes)" % m.get_mesh_count())

	# --- PLC LEDs driven only by telemetry (no fabrication) -----------------
	# Normal running: linked + available + NORMAL -> RUN on, FAULT off, SAFE off.
	m.set_plc_hw("APPROACH", true, true, "NORMAL", false, "UNKNOWN")
	_ck(m._plc_leds["RUN"].emission_energy_multiplier > 0.0, "RUN LED on while cycle running")
	_ck(m._plc_leds["FAULT"].emission_energy_multiplier == 0.0, "FAULT LED off when no fault")
	_ck(m._plc_leds["SAFESTOP"].emission_energy_multiplier == 0.0, "SAFE_STOP LED off in NORMAL")
	_ck(m._plc_leds["COMM"].emission_energy_multiplier > 0.0, "COMM LED on when link+data live")
	_ck(m._plc_leds["PWR"].emission_energy_multiplier > 0.0, "PWR LED on when telemetry linked")

	# Protective stop: SAFE_STATE_ACTIVE -> SAFE_STOP LED on, RUN off.
	m.set_plc_hw("STOPPED", true, true, "SAFE_STATE_ACTIVE", true, "SAFE_STOPPED")
	_ck(m._plc_leds["SAFESTOP"].emission_energy_multiplier > 0.0,
		"SAFE_STOP LED on during SAFE_STATE_ACTIVE")
	_ck(m._plc_leds["RUN"].emission_energy_multiplier == 0.0, "RUN LED off during protective stop")
	_ck(m._plc_leds["FAULT"].emission_energy_multiplier > 0.0, "FAULT LED on when fault_active")

	# Disconnected: all LEDs dark (no fabricated live indication).
	m.set_plc_hw("UNAVAILABLE", false, false, "UNKNOWN", false, "UNKNOWN")
	for name in ["PWR", "RUN", "COMM", "FAULT", "SAFESTOP", "IO0", "IO1"]:
		_ck(m._plc_leds[name].emission_energy_multiplier == 0.0,
			"PLC LED '%s' dark when link down" % name)

	# --- carried part follows PLC cycle, freezes on safe stop ----------------
	m.set_plc("IDLE", true, false, true)
	_ck(m._carried_part.visible == false, "no carried part in IDLE")
	m.set_plc("GRIP", true, false, true)
	_ck(m._carried_part.visible == true, "carried part visible during GRIP")
	m.set_plc("CARRY", true, false, true)
	_ck(m._carried_part.visible == true, "carried part visible during CARRY")
	m.set_plc("RELEASE", true, false, true)
	_ck(m._carried_part.visible == false, "carried part released (not held) during RELEASE")
	m.set_plc("RETURN", true, false, true)
	_ck(m._carried_part.visible == false, "carried part hidden after RETURN")
	# SAFE stop mid-carry preserves the carried state (not cleared).
	m.set_plc("CARRY", true, true, true)
	_ck(m._carried_part.visible == true, "carried part preserved under SAFE_STOP freeze")
	m.set_plc("CARRY", true, false, false)
	_ck(m._carried_part.visible == false, "carried part hidden when link down")

	# --- articulated motion: each joint target maps to a verified PLC state --
	_ck(m.POSE_TABLE.has("IDLE") and m.POSE_TABLE.has("APPROACH")
		and m.POSE_TABLE.has("GRIP") and m.POSE_TABLE.has("LIFT")
		and m.POSE_TABLE.has("CARRY") and m.POSE_TABLE.has("PLACE")
		and m.POSE_TABLE.has("RELEASE") and m.POSE_TABLE.has("RETURN"),
		"full 8-state PLC cycle present (IDLE..RETURN)")
	_ck(m.POSE_TABLE["GRIP"]["grip"] > 0.8, "GRIP closes the gripper")
	_ck(m.POSE_TABLE["RELEASE"]["grip"] < 0.5, "RELEASE opens the gripper")
	_ck(m.POSE_TABLE["APPROACH"]["yaw"] != m.POSE_TABLE["CARRY"]["yaw"],
		"APPROACH vs CARRY use distinct shoulder/yaw poses")
	_ck(m.POSE_TABLE["LIFT"]["shoulder"] < m.POSE_TABLE["APPROACH"]["shoulder"],
		"LIFT raises the shoulder relative to APPROACH")

	# --- read-only / no control tokens (Task 7 scope preserved) -------------
	var forbidden: PackedStringArray = PackedStringArray([
		"put_data(", "put_packet(", "put_utf8_string(", ".send(", "send_bytes",
		"SIGUSR1", "kill -USR", "control_socket",
	])
	var src := FileAccess.get_file_as_string("res://scenes/robot_cell_3d.gd")
	var clean := true
	for tok in forbidden:
		if src.contains(tok):
			clean = false
			print("  forbidden token ", tok)
	_ck(clean, "NO control / recovery / socket-write commands in robot_cell_3d.gd")
