extends SceneTree

## Task 7.1 offline render driver. Runs the REAL cockpit (main.tscn) in a
## non-headless window, drives the 3D cell through the six mandated acceptance
## states using exactly the same public API the live bridge path uses, and
## writes one PNG per state. Also prints a projection probe so the composition
## (robot joints, PLC cabinet, fence gate) can be verified objectively.
## Run: godot --path . --script res://tests/task7_1_shot_capture.gd

var OUT_DIR := OS.get_environment("SHOT_OUT") if OS.get_environment("SHOT_OUT") != "" else "user://shots"
const GOOD := Color(0.240, 0.820, 0.520)
const BAD := Color(0.940, 0.320, 0.300)
const WARN := Color(0.980, 0.720, 0.220)
const NEUTRAL := Color(0.550, 0.600, 0.660)

var _ui = null
var _seq := []
var _idx := 0
var _settle := 0
var _wired := false

func _initialize():
	DirAccess.make_dir_recursive_absolute(OUT_DIR)
	_ui = load("res://main.tscn").instantiate()
	root.add_child(_ui)
	# [name, plc_state, protective_active, linked]
	_seq.append(["task7_1_idle", "IDLE", false, true])
	_seq.append(["task7_1_approach", "APPROACH", false, true])
	_seq.append(["task7_1_grip", "GRIP", false, true])
	_seq.append(["task7_1_carry", "CARRY", false, true])
	_seq.append(["task7_1_safe_stop", "STOPPED", true, true])
	_seq.append(["task7_1_disconnected", "UNAVAILABLE", false, false])

func _continuous_render():
	if _ui._cell == null:
		return
	var sv = _ui._cell.get_node("SubViewport")
	sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS

func _process(_dt: float) -> bool:
	if _idx >= _seq.size():
		_probe()
		print("DONE captured=", _seq.size())
		quit(0)
		return true
	if not _wired:
		_wired = true
		_continuous_render()
		return false
	if _settle < 35:
		_settle += 1
		_apply(_seq[_idx])
		return false
	_settle = 0
	_capture(_seq[_idx][0])
	_idx += 1
	return false

func _apply(cfg: Array):
	var name: String = cfg[0]
	var plc: String = cfg[1]
	var prot: bool = cfg[2]
	var linked: bool = cfg[3]
	var cell = _ui._cell
	var st := "SAFE_STATE_ACTIVE" if prot else "NORMAL"
	var col: Color = BAD if prot else GOOD
	cell.set_safety(st, col, linked, false)
	cell.set_plc(plc, linked, prot, linked)
	cell.set_plc_hw(plc, linked, linked, st, false, "UNKNOWN")

func _capture(name: String):
	var img: Image = _ui.get_viewport().get_texture().get_image()
	if img == null:
		print("CAPTURE_FAIL no_image ", name)
		return
	var path: String = OUT_DIR.path_join(name + ".png")
	var err: int = img.save_png(path)
	print("CAPTURE ", name, " -> ", path, " err=", err, " size=", img.get_size())

func _probe():
	if _ui._cell == null:
		return
	var sv = _ui._cell.get_node("SubViewport")
	var m = sv.get_node("RobotCell3D")
	if m == null:
		return
	var cam = m._cam
	if cam == null:
		return
	var size: Vector2 = sv.size
	var probes := {
		"turret": m._turret.global_position,
		"shoulder": m._shoulder.global_position,
		"elbow": m._elbow.global_position,
		"wrist": m._wrist.global_position,
		"finger_l": m._finger_l.global_position,
		"plc_top": m._plc_root.global_position + Vector3(0, 2.0, 0),
		"fence_gate": Vector3(-2.425, 0.9, 2.32),
	}
	print("PROBE subviewport_size=", size)
	for k in probes:
		var sp: Vector2 = cam.unproject_position(probes[k])
		var inside: bool = sp.x >= 0 and sp.x <= size.x and sp.y >= 0 and sp.y <= size.y
		print("PROBE ", k, " world=", probes[k], " screen=", sp, " inside=", inside)
