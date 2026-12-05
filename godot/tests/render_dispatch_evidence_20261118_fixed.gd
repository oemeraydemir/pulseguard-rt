extends Node

const OUTPUT_DIR := "res://artifacts/hackathon_reshoot_20261118_fixed"
const SHELL_SCENE := "res://cockpit/cockpit_shell.tscn"
const ZONE_VIEWS := ["ZONE_RED", "ZONE_BLUE", "ZONE_GREEN", "ZONE_YELLOW"]
const ZONE_NAMES := ["RED", "BLUE", "GREEN", "YELLOW"]

var _shell: Control
var _dispatch: Control
var _shots: Array[Dictionary] = []

func _ready() -> void:
	if DisplayServer.get_name() == "headless":
		push_error("Evidence captures require a graphical renderer.")
		get_tree().quit(2)
		return
	var output_path := ProjectSettings.globalize_path(OUTPUT_DIR)
	if DirAccess.dir_exists_absolute(output_path):
		push_error("Refusing to overwrite existing evidence directory: " + output_path)
		get_tree().quit(2)
		return
	var mkdir_error := DirAccess.make_dir_recursive_absolute(output_path)
	if mkdir_error != OK:
		push_error("Could not create evidence directory: " + output_path)
		get_tree().quit(2)
		return
	var shell_scene := load(SHELL_SCENE) as PackedScene
	if shell_scene == null:
		push_error("Could not load cockpit scene: " + SHELL_SCENE)
		get_tree().quit(2)
		return
	_shell = shell_scene.instantiate()
	add_child(_shell)
	_shell.goto_page("dispatch")
	_dispatch = _shell._dispatch
	if _dispatch == null or not _dispatch.has_method("apply_row"):
		push_error("DispatchCell did not initialize from the project scene.")
		get_tree().quit(2)
		return
	_dispatch.autoplay = false
	_build_shot_list()
	call_deferred("_capture_sequence")

func _count_location(row: Dictionary, location: String, zone: int = -1) -> int:
	var count := 0
	for package in row.get("packages", []):
		if str(package.get("loc", "")) == location \
				and (zone < 0 or int(package.get("zone", -1)) == zone):
			count += 1
	return count

func _select_row(kind: String, zone: int = -1) -> int:
	var best_index := -1
	var best_score := -2147483648
	var stop_time := -1
	if kind == "resume":
		for row in _dispatch.rows:
			if bool(row.get("stopped", false)):
				stop_time = maxi(stop_time, int(row.get("t_ms", -1)))
	for index in range(_dispatch.rows.size()):
		var row: Dictionary = _dispatch.rows[index]
		var score := -1
		match kind:
			"overview":
				if not bool(row.get("stopped", false)):
					score = row.get("packages", []).size()
			"dws":
				if str(row.get("dws_step", "")) in ["WEIGHING", "WEIGHT_STABLE"]:
					score = 10 + _count_location(row, "DWS")
			"sorter":
				score = _count_location(row, "BELT") + _count_location(row, "LANE")
			"zone":
				score = _count_location(row, "HAND", zone) * 100
				score += _count_location(row, "LANE", zone)
			"grip":
				var robot_steps: Array = row.get("zones", {}).get("rstep", [])
				if zone >= 0 and zone < robot_steps.size() \
						and str(robot_steps[zone]) == "ROBOT_GRIP" \
						and _count_location(row, "HAND", zone) > 0:
					score = 100
			"reject":
				score = _count_location(row, "REJECT")
			"manual":
				score = int(row.get("manual", 0))
			"cargo":
				score = _count_location(row, "CARGO")
			"stop":
				if bool(row.get("stopped", false)):
					score = row.get("packages", []).size()
			"resume":
				if stop_time >= 0 and not bool(row.get("stopped", false)) \
						and int(row.get("t_ms", -1)) >= stop_time + 1000 \
						and not row.get("packages", []).is_empty():
					score = -int(row.get("t_ms", 0))
		if score > best_score:
			best_score = score
			best_index = index
	return best_index

func _add_shot(file_name: String, title: String, view: String, kind: String, zone: int = -1) -> void:
	var index := _select_row(kind, zone)
	if index < 0:
		push_error("No fixture row exists for capture scenario: " + kind)
		return
	_shots.append({
		"file": file_name, "title": title, "view": view,
		"row": index, "page": "dispatch",
	})

func _build_shot_list() -> void:
	_add_shot("00_overview_fixture.png", "Full four-zone overview", "OVERVIEW", "overview")
	_add_shot("01_dws_weighting.png", "DWS / weighing station", "DWS", "dws")
	_add_shot("02_four_way_diverter.png", "Four-way branch overview", "SORTER", "sorter")
	for zone in range(ZONE_VIEWS.size()):
		_add_shot("%02d_zone_%s_robot.png" % [zone + 3, ZONE_NAMES[zone].to_lower()],
			"%s robot and destination" % ZONE_NAMES[zone],
			ZONE_VIEWS[zone], "zone", zone)
	_add_shot("07_shared_reject_buffer.png", "One shared reject buffer", "REJECT", "reject")
	_add_shot("08_manual_inspection_hold.png", "Manual inspection holding area", "MANUAL", "manual")
	_add_shot("09_robot_grip_closeup.png", "Robot grip / pick state", "TRANSFER", "grip", 1)
	_add_shot("10_amr_cargo_handoff.png", "AMR cargo from fixture", "AMR", "cargo")
	_add_shot("11_simulated_safe_stop.png", "Fixture SAFE_STOP frozen state", "OVERVIEW", "stop")
	_add_shot("12_post_stop_fixture_row.png", "Post-stop fixture row", "OVERVIEW", "resume")
	_shots.append({
		"file": "13_hypervisor_not_configured.png",
		"title": "Cockpit Hypervisor status",
		"page": "hypervisor",
		"row": -1,
	})
	if _shots.size() != 14:
		push_error("Expected 14 distinct evidence scenarios; found %d." % _shots.size())
		get_tree().quit(2)

func _capture_sequence() -> void:
	for shot in _shots:
		_shell.goto_page(str(shot["page"]))
		if str(shot["page"]) == "dispatch":
			_dispatch.apply_row(_dispatch.rows[int(shot["row"])], int(shot["row"]))
			_dispatch._set_view(str(shot["view"]), true)
		for frame in range(10):
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var image := get_viewport().get_texture().get_image()
		if image == null or image.is_empty() or image.get_width() < 800 or image.get_height() < 600:
			push_error("Renderer returned an invalid screenshot for " + str(shot["file"]))
			get_tree().quit(1)
			return
		var output_path := ProjectSettings.globalize_path(
			OUTPUT_DIR.path_join(str(shot["file"])))
		var save_error := image.save_png(output_path)
		if save_error != OK:
			push_error("Failed to save screenshot: " + output_path)
			get_tree().quit(1)
			return
		print("RENDERED ", output_path, " size=", image.get_width(), "x", image.get_height(),
			" row=", shot["row"], " title=", shot["title"])
		print("VISUAL_ACCEPTANCE_REQUIRED ", shot["file"])
		await get_tree().process_frame
	print("RENDER_SET_COMPLETE count=", _shots.size(), " path=", ProjectSettings.globalize_path(OUTPUT_DIR))
	get_tree().quit(0)
