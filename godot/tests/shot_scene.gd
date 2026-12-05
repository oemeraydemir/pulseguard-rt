extends SceneTree
## Offline scene-only renderer: 1600x900 SubViewport, one PNG per (state, view).
## Usage: godot --path . --script res://tests/shot_scene.gd -- OUT_DIR [view ...]
var _sv: SubViewport
var _cell: Node
var _jobs := []
var _i := 0
var _wait := 0
var _out := "/tmp/shots"

func _initialize():
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	var views := ["OVERVIEW"]
	if args.size() > 1:
		views = args.slice(1)
	_sv = SubViewport.new()
	_sv.size = Vector2i(1600, 900)
	_sv.msaa_3d = Viewport.MSAA_4X
	_sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(_sv)
	_cell = load("res://scenes/robot_cell_3d.tscn").instantiate()
	_sv.add_child(_cell)
	for v in views:
		for s in (OS.get_environment("SHOT_STATES").split(",") if OS.get_environment("SHOT_STATES") != "" else ["IDLE", "GRIP", "CARRY", "SAFE"]):
			_jobs.append([v, s])

func _apply(job: Array):
	_cell.set_view(job[0], true)
	var plc: String = job[1]
	var prot := false
	var st := "NORMAL"
	var col := Color(0.24, 0.82, 0.52)
	if plc == "SAFE":
		plc = "STOPPED"
		prot = true
		st = "SAFE_STATE_ACTIVE"
		col = Color(0.94, 0.32, 0.30)
	_cell.set_safety(st, col, true, false)
	_cell.set_plc(plc, true, prot, true)
	_cell.set_plc_hw(plc, true, true, st, prot, "SAFE_STOPPED" if prot else "OK")

func _process(_dt: float) -> bool:
	if _i >= _jobs.size():
		quit(0)
		return true
	if _wait == 0:
		_apply(_jobs[_i])
	_wait += 1
	if _wait > 6:
		var img := _sv.get_texture().get_image()
		var path := "%s/%s_%s.png" % [_out, _jobs[_i][0], _jobs[_i][1]]
		img.save_png(path)
		print("SHOT ", path)
		_i += 1
		_wait = 0
	return false
