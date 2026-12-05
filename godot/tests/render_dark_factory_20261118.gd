extends Node
## Renders the 4-arm dispatch cell (FIXTURE playback) and the component library
## to a NEW output directory. Never overwrites. Requires a graphical renderer.
const OUT_ROOT := "/home/claude/renders/dark_factory_20261118_r10"
const SHELL_SCENE := "res://cockpit/cockpit_shell.tscn"
var _shell: Control
var _d: Control
var _n := 0
var _log: Array[String] = []

func _ready() -> void:
	if DisplayServer.get_name() == "headless":
		push_error("graphical renderer required"); get_tree().quit(2); return
	if DirAccess.dir_exists_absolute(OUT_ROOT):
		push_error("refusing to overwrite " + OUT_ROOT); get_tree().quit(2); return
	DirAccess.make_dir_recursive_absolute(OUT_ROOT + "/main_cell")
	DirAccess.make_dir_recursive_absolute(OUT_ROOT + "/library")
	_shell = (load(SHELL_SCENE) as PackedScene).instantiate()
	add_child(_shell)
	_shell.goto_page("dispatch")
	_d = _shell._dispatch
	_d.autoplay = false
	call_deferred("_run")

func _cnt(row: Dictionary, loc: String, zone := -1) -> int:
	var c := 0
	for p in row.get("packages", []):
		if str(p.get("loc", "")) == loc and (zone < 0 or int(p.get("zone", -1)) == zone):
			c += 1
	return c

func _pick(kind: String, zone := -1) -> int:
	var best := 0; var bs := -2147483648
	for i in range(_d.rows.size()):
		var r: Dictionary = _d.rows[i]
		var s := -1
		var stopped := bool(r.get("stopped", false))
		match kind:
			"overview": if not stopped: s = r.get("packages", []).size()
			"dws": if str(r.get("dws_step", "")) in ["WEIGHING", "WEIGHT_STABLE"]: s = 10 + _cnt(r, "DWS")
			"sorter": s = _cnt(r, "BELT") + _cnt(r, "LANE")
			"zone": s = _cnt(r, "HAND", zone) * 100 + _cnt(r, "LANE", zone)
			"reject": s = _cnt(r, "REJECT")
			"manual": s = int(r.get("manual", 0))
			"stop": if stopped: s = r.get("packages", []).size()
		if s > bs: bs = s; best = i
	return best

func _shot(sub: String, file: String, desc: String) -> void:
	for f in range(14): await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := "%s/%s/%s" % [OUT_ROOT, sub, file]
	img.save_png(path)
	_n += 1
	print("RENDERED ", path, " ", img.get_width(), "x", img.get_height(), " :: ", desc)

func _cam(az: float, el: float, dist: float, tgt: Vector3) -> void:
	var a := deg_to_rad(az); var e := deg_to_rad(el)
	_d._cam.position = tgt + Vector3(cos(e) * sin(a), sin(e), cos(e) * cos(a)) * dist
	_d._cam.look_at(tgt, Vector3.UP)

func _run() -> void:
	var rows_i := {"overview": _pick("overview"), "dws": _pick("dws"), "sorter": _pick("sorter"),
		"reject": _pick("reject"), "manual": _pick("manual"), "stop": _pick("stop")}
	for z in range(4): rows_i["z%d" % z] = _pick("zone", z)
	print("ROWS ", rows_i)
	var plan := [
		["01_overview_four_arm.png", "overview", "OVERVIEW", "full four-arm cell"],
		["02_dws_inspection.png", "dws", "DWS", "DWS / inspection"],
		["03_diverter_four_arms.png", "sorter", "SORTER", "T-diverter + four arms"],
		["04_zone_red.png", "z0", "ZONE_RED", "RED arm"],
		["05_zone_blue.png", "z1", "ZONE_BLUE", "BLUE arm"],
		["06_zone_green.png", "z2", "ZONE_GREEN", "GREEN arm"],
		["07_zone_yellow.png", "z3", "ZONE_YELLOW", "YELLOW arm"],
		["08_shared_reject.png", "reject", "REJECT", "shared reject buffer"],
		["09_manual_inspection.png", "manual", "MANUAL", "manual / inspection area"],
		["11_simulated_safe_stop.png", "stop", "OVERVIEW", "fixture SAFE_STOP"],
	]
	for p in plan:
		var ri: int = rows_i[p[1]]
		_d.apply_row(_d.rows[ri], ri)
		_d._set_view(p[2], true)
		await _shot("main_cell", p[0], "%s (row %d)" % [p[3], ri])
	# proposed recycling bins: custom camera along the bin column (x~5.2)
	var ri2: int = rows_i["overview"]
	_d.apply_row(_d.rows[ri2], ri2)
	_d._set_view("RECYCLING", true)
	await _shot("main_cell", "10_recycling_bins_proposed.png", "four PROPOSED recycling bins")
	# component library
	var lib := ComponentLibraryViewer.new()
	_shell.visible = false
	add_child(lib)
	await get_tree().process_frame
	await _shot("library", "L00_library_overview.png", "component library overview")
	for cat in ComponentCatalog.CATEGORIES:
		lib.focus_category(cat)
		await _shot("library", "L_%s.png" % str(cat).to_lower(), "library category " + str(cat))
	print("RENDER_SET_COMPLETE count=", _n)
	get_tree().quit(0)
