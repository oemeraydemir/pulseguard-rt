extends SceneTree

## OBSOLETE after Phase C: uses removed local-model APIs of sorting_cell_3d.gd
## (force_step / set_seed / run.scan ...).  Superseded by tests/headless_shell_test.gd.
## NOT run in this delivery; kept for history.

## PulseGuard RT — Phase 2.0 Task 3.1
## ============================================================================
## Screenshot capture for the Smart Sorting Cell module, composed from the
## demo scene (3D cell + operator panel + module-nav overlay).  Renders at
## 1600x900.  MODEL / FIXTURE-driven — never claims live QNX.
##
## Usage: godot --path <godot> --script res://tests/shot_sorting_cell.gd -- OUT_DIR

var _sv: SubViewport
var _demo: Node3D
var _cell: Node3D
var _jobs: Array
var _i := 0
var _wait := 0
var _out := "user://sorting_shots"
var _frames_settle := 40

var _set_color := -1
var _set_dest := -1
var _set_step := -1
var _set_protective := false
var _set_fault := false
var _set_seed := 0

func _initialize():
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	_sv = SubViewport.new()
	_sv.size = Vector2i(1600, 900)
	_sv.msaa_3d = Viewport.MSAA_4X
	_sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(_sv)
	_demo = load("res://scenes/sorting_demo.tscn").instantiate()
	_sv.add_child(_demo)
	# NOTE: _demo.cell is created in the demo's _ready(), which has not run
	# yet during _initialize(). Resolve it lazily on the first _process tick.
	_cell = null

	_jobs = [
		{"name": "1_overview_run", "view": "OVERVIEW", "seed": 20261115, "run": true},
		{"name": "2_weigh_settle", "view": "WEIGH", "seed": 20261115, "step": 4, "set_ms": 180},
		{"name": "3_green_to_A", "view": "ROBOT", "seed": 20261115, "color": 0, "dest": 0, "step": 12},
		{"name": "4_blue_to_B", "view": "ROBOT", "seed": 20261115, "color": 1, "dest": 1, "step": 12},
		{"name": "5_red_to_C", "view": "ROBOT", "seed": 20261115, "color": 2, "dest": 2, "step": 12},
		{"name": "6_yellow_manual", "view": "OVERVIEW", "seed": 20261115, "color": 3, "dest": 3, "step": 17},
		{"name": "7_reject_route", "view": "OVERVIEW", "seed": 20261115, "color": 3, "dest": 4, "step": 16},
		{"name": "8_protective_stop", "view": "PLC", "seed": 20261115, "color": 0, "dest": 0, "step": 10, "protective": true},
		{"name": "9_process_fault", "view": "OVERVIEW", "seed": 20261115, "color": 0, "dest": 0, "step": 10, "fault": true},
	]

func _resolve_cell() -> bool:
	if _cell == null and _demo != null:
		_cell = _demo.cell
	return _cell != null

func _apply(job: Dictionary):
	_cell.set_seed(int(job.get("seed", 20261115)))
	_cell.set_camera_preset(job["view"])
	_cell.run.has_current = true
	var p := {}
	p["id"] = 0
	var color := int(job.get("color", 0))
	var dest := int(job.get("dest", 0))
	p["color"] = color
	p["measurement_status"] = SortingAdapter.MeasStatus.MEASURED
	match color:
		0:
			p["width_cm"] = 10; p["height_cm"] = 8; p["length_cm"] = 12; p["weight_g"] = 200
			p["classification"] = SortingAdapter.PkgClass.GREEN_SMALL_LIGHT
		1:
			p["width_cm"] = 22; p["height_cm"] = 18; p["length_cm"] = 24; p["weight_g"] = 550
			p["classification"] = SortingAdapter.PkgClass.BLUE_MEDIUM
		2:
			p["width_cm"] = 40; p["height_cm"] = 32; p["length_cm"] = 44; p["weight_g"] = 1500
			p["classification"] = SortingAdapter.PkgClass.RED_LARGE_HEAVY
		_:
			p["width_cm"] = 42; p["height_cm"] = 36; p["length_cm"] = 46; p["weight_g"] = 2000
			p["measurement_status"] = SortingAdapter.MeasStatus.UNKNOWN
			p["classification"] = SortingAdapter.PkgClass.YELLOW_UNKNOWN_OOS
	p["destination"] = dest
	p["current_station"] = SortingAdapter.PkgStation.DESTINATION
	p["processing_status"] = SortingAdapter.PkgProc.IN_PROGRESS
	_cell.run.current = p
	_cell.run.step = int(job.get("step", 4))
	_cell.run.step_ms = int(job.get("set_ms", 0))
	_cell.set_protective_stop(bool(job.get("protective", false)))
	if bool(job.get("fault", false)):
		_cell.force_process_fault()
	elif bool(job.get("protective", false)):
		_cell.run.step = SortingAdapter.PkgStep.SAFE_STOPPED

func _process(_dt: float) -> bool:
	if _i >= _jobs.size():
		quit(0)
		return true
	if _wait == 0:
		if not _resolve_cell():
			return false  # wait for the demo scene to become ready
		_apply(_jobs[_i])
	_wait += 1
	if _wait >= _frames_settle:
		var img := _sv.get_texture().get_image()
		var path := "%s/%s.png" % [_out, _jobs[_i]["name"]]
		img.save_png(path)
		print("SHOT ", path, " ", img.get_width(), "x", img.get_height())
		_i += 1
		_wait = 0
	return false
