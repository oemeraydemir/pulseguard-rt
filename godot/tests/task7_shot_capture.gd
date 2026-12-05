extends SceneTree

## Task 7 offline render driver. Runs the REAL cockpit (main.tscn) in a
## non-headless window, drives the 3D cell through every verified operating
## state using exactly the same public API the live bridge path uses
## (_cell.set_safety / set_plc / set_plc_hw), and writes one PNG per state.
## Run: godot --path . --script res://tests/task7_shot_capture.gd

const OUT_DIR := "/home/claude/shots2"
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
	for s in ["IDLE", "APPROACH", "GRIP", "LIFT", "CARRY",
			"PLACE", "RELEASE", "RETURN", "STOPPED"]:
		_seq.append([s, s, false, true, false])
	_seq.append(["SAFE_STATE_ACTIVE", "STOPPED", true, true, true])
	_seq.append(["DISCONNECTED", "UNAVAILABLE", false, false, false])

func _continuous_render():
	if _ui._cell == null:
		return
	var sv = _ui._cell.get_node("SubViewport")
	sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS

func _process(_dt: float) -> bool:
	if _idx >= _seq.size():
		print("DONE captured=", _seq.size())
		quit(0)
		return true
	if not _wired:
		_wired = true
		_continuous_render()
		return false
	if _settle < 30:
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
	var fault: bool = cfg[4]
	var cell = _ui._cell
	var st := "SAFE_STATE_ACTIVE" if prot else "NORMAL"
	var col: Color = BAD if prot else GOOD
	cell.set_safety(st, col, linked, false)
	cell.set_plc(plc, linked, prot, linked)
	cell.set_plc_hw(plc, linked, linked, st, fault, "UNKNOWN")

func _capture(name: String):
	var img: Image = _ui.get_viewport().get_texture().get_image()
	if img == null:
		print("CAPTURE_FAIL no_image ", name)
		return
	var path: String = OUT_DIR.path_join(name + ".png")
	var err: int = img.save_png(path)
	print("CAPTURE ", name, " -> ", path, " err=", err, " size=", img.get_size())
