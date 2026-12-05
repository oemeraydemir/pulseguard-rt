extends SceneTree
## PULSEGUARD RT — Four-robot scenario capture harness.
## Runs inside the REAL Godot 4.7.2 GUI engine. Instantiates the genuine
## dispatch_cell.tscn (4-zone sorting cell), advances the authoritative C
## fixture trace row by row, frames each required camera, and saves genuine
## SubViewport (3D) renderings as PNGs.
## Reads rows from the cell's own loaded fixture (FI_PATH) — no new model.

var cell                           # dispatch_cell instance (Control)
var rows: Array = []
var out_dir := ""
var plan: Array = []               # [{file,row,view,kind,z,tgt,el,az,dist}]
var step_i := 0
var frame := 0
var settle := 0
var captures_done := 0
var log_lines: Array = []

func _initialize() -> void:
	var resource := load("res://dispatch/dispatch_cell.tscn")
	cell = resource.instantiate()
	root.add_child(cell)
	# deterministic stepping: we drive rows ourselves
	cell.autoplay = false
	var full := ProjectSettings.globalize_path("res://")
	var repo := full.trim_suffix("/").trim_suffix("\\").get_base_dir()
	out_dir = repo + "/artifacts/four_robot_scenario_verification/" + _run_id()
	DirAccess.make_dir_recursive_absolute(out_dir)
	log_lines.append("OUT_DIR=" + out_dir)

func _run_id() -> String:
	var t := Time.get_datetime_string_from_system(false)
	return t.replace("-", "").replace(":", "").replace(" ", "_")

func _build_plan() -> void:
	# Each shot: row index in the authoritative fixture, camera spec.
	plan = [
		{"file": "01_overview_all4robots", "row": 577, "view": "OVERVIEW"},
		{"file": "02_red_workstation", "row": 579, "kind": "robot", "z": 0},
		{"file": "03_blue_workstation", "row": 147, "kind": "robot", "z": 1},
		{"file": "04_green_workstation", "row": 340, "kind": "robot", "z": 2},
		{"file": "05_yellow_workstation", "row": 537, "kind": "robot", "z": 3},
		{"file": "06_four_t_branch_conveyors", "row": 577, "view": "B4"},
		{"file": "07_main_flat_belt_conveyor", "row": 82, "view": "BELT"},
		{"file": "08_dws_station", "row": 78, "view": "DWS"},
		{"file": "09_plc_cabinet_stand", "row": 82, "view": "PLC"},
		{"file": "10_shared_reject_buffer", "row": 1959, "view": "REJECT"},
		{"file": "11_manual_handling_area", "row": 82, "view": "MANUAL"},
		{"file": "12_multiple_amrs_routes", "row": 602, "view": "FLEET"},
		{"file": "12a_amr_extended_transfer_lane", "row": 602, "view": "AMR"},
		{"file": "13_robot_gripping_package", "row": 579, "kind": "robot", "z": 0, "close": true},
		{"file": "14_robot_carrying_package", "row": 588, "kind": "robot", "z": 0, "close": true},
		{"file": "15_robot_placing_package", "row": 592, "kind": "robot", "z": 0, "close": true},
		{"file": "16_amr_loading", "row": 601, "kind": "amr", "z": 0},
		{"file": "17_amr_delivery_storage", "row": 643, "kind": "amr", "z": 0, "deliver": true},
		{"file": "18_multiple_packages_concurrent", "row": 577, "view": "BELT"},
		{"file": "19_backpressure_capacity", "row": 602, "view": "OVERVIEW"},
		{"file": "20_final_sorting_cell_state", "row": rows.size() - 1, "view": "OVERVIEW"},
	]

func _apply(i: int) -> void:
	var p = plan[i]
	var idx: int = int(p["row"])
	if idx >= rows.size():
		idx = rows.size() - 1
	cell.apply_row(rows[idx])
	_setup_camera(p)

func _setup_camera(p: Dictionary) -> void:
	if p.has("view") and cell.VIEWS.has(str(p["view"])):
		cell._set_view(str(p["view"]))
		return
	var target: Vector3
	var preset: String = str(p.get("view", ""))
	match preset:
		"B4":
			target = Vector3(1.8, 0.6, 0.0)
			_frame(target, 34.0, 20.0, 13.0)
			return
		"BELT":
			target = Vector3(0.0, 1.0, 1.2)
			_frame(target, 20.0, 12.0, 9.0)
			return
		"FLEET":
			cell._set_view("FLEET")
			return
		_:
			pass
	var el := 18.0
	var az := -35.0
	var dist := 4.0
	if p.get("kind", "") == "robot":
		var z: int = p["z"]
		if z >= cell.ROBOT_XYZ.size(): return
		target = cell.ROBOT_XYZ[z] + Vector3(0, 1.6, 0)
		if p.get("close", false):
			dist = 3.0; el = 12.0; az = -25.0
		else:
			dist = 4.2; el = 20.0; az = -34.0
	elif p.get("kind", "") == "amr":
		var z2: int = p["z"]
		if z2 >= cell.AMR_XYZ.size(): return
		target = cell.AMR_XYZ[z2] + Vector3(0, 1.2, 0)
		if p.get("deliver", false):
			dist = 5.4; el = 16.0; az = -42.0
			target = cell.STORE_XYZ[z2] + Vector3(-1.2, 1.2, 0)
		else:
			dist = 3.4; el = 14.0; az = -40.0
	else:
		return
	var a := deg_to_rad(az)
	var e := deg_to_rad(el)
	var off := Vector3(cos(e) * sin(a), sin(e), cos(e) * cos(a)) * dist
	cell._cam.position = target + off
	cell._cam.look_at(target, Vector3.UP)

func _frame(target: Vector3, az: float, el: float, dist: float) -> void:
	var a := deg_to_rad(az)
	var e := deg_to_rad(el)
	var off := Vector3(cos(e) * sin(a), sin(e), cos(e) * cos(a)) * dist
	cell._cam.position = target + off
	cell._cam.look_at(target, Vector3.UP)

func _process(dt: float) -> bool:
	frame += 1
	if plan.is_empty() and cell.rows.size() > 0:
		rows = cell.rows
		log_lines.append("rows=" + str(rows.size()))
		_build_plan()
		_apply(0)
	# give the engine a few frames to render the first shot and settle IK
	if step_i < plan.size():
		settle += 1
		if settle >= 24:
			var p = plan[step_i]
			_capture(p)
			step_i += 1
			settle = 0
			if step_i < plan.size():
				_apply(step_i)
	if step_i >= plan.size():
		_save_log()
		quit()
		return true
	return false

func _capture(p: Dictionary) -> void:
	var vp: SubViewport = cell._disp3d
	if vp == null:
		log_lines.append("NO_VIEWPORT " + p["file"]); return
	# force a render pass before reading the texture
	var img: Image = vp.get_texture().get_image()
	var path: String = out_dir + "/" + p["file"] + ".png"
	if img == null or img.get_width() <= 0:
		log_lines.append("CAPTURE_WARN null " + p["file"]); return
	var err: int = img.save_png(path)
	captures_done += 1
	log_lines.append("CAPTURE file=" + p["file"] + " row=" + str(p.get("row","")) +
		" view=" + str(p.get("view","")) + " size=" + str(img.get_width()) + "x" +
		str(img.get_height()) + " err=" + str(err))

func _save_log() -> void:
	var f := FileAccess.open(out_dir + "/capture_run.log", FileAccess.WRITE)
	if f:
		for l in log_lines: f.store_line(l)
		f.close()
