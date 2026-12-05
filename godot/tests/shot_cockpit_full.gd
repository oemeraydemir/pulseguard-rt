extends SceneTree

## PulseGuard RT — Phase C/D post-integration: full GUI render capture.
## Runs the real main scene (cockpit_shell.tscn) in FIXTURE mode and captures
## the Overview page plus the Smart Sorting Cell under every camera preset
## (overview / conveyor / weigh / robot / plc / manual) and then the
## analytics / ai / hypervisor pages.
## Usage:  godot --path godot --script res://tests/shot_cockpit_full.gd -- OUT_DIR

var _out := "user://cockpit_full_shots"
var _shell: Control
var _frame := 0
var _job := 0
var _pie := 60

var _jobs: Array = []

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	_jobs = [
		{"kind": "page", "page": "overview", "name": "overview"},
		{"kind": "sorting_cam", "cam": "OVERVIEW", "name": "sorting_overview"},
		{"kind": "sorting_cam", "cam": "CONVEYOR", "name": "sorting_conveyor"},
		{"kind": "sorting_cam", "cam": "WEIGH", "name": "sorting_weigh"},
		{"kind": "sorting_cam", "cam": "ROBOT", "name": "sorting_robot"},
		{"kind": "sorting_cam", "cam": "PLC", "name": "sorting_plc"},
		{"kind": "sorting_cam", "cam": "MANUAL", "name": "sorting_manual"},
		{"kind": "page", "page": "analytics", "name": "analytics"},
		{"kind": "page", "page": "ai", "name": "ai"},
		{"kind": "page", "page": "hypervisor", "name": "hypervisor"},
	]
	change_scene_to_file("res://cockpit/cockpit_shell.tscn")

func _process(_dt: float) -> bool:
	_frame += 1
	if _shell == null:
		for c in root.get_children():
			if c is Control and c.has_method("goto_page"):
				_shell = c
				break
		if _shell == null:
			return false
	if _job >= _jobs.size():
		quit(0)
		return true
	if _frame < _pie:
		return false
	var j: Dictionary = _jobs[_job]
	if j["kind"] == "page":
		_shell.goto_page(j["page"])
	else:
		if _shell._cur_page != "sorting":
			_shell.goto_page("sorting")
		_shell._cam_preset(j["cam"])
	var img := root.get_texture().get_image()
	var path := "%s/%s.png" % [_out, j["name"]]
	img.save_png(path)
	print("SHOT ", path, " ", img.get_width(), "x", img.get_height())
	_job += 1
	_frame = 0
	return false
