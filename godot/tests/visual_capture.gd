extends SceneTree

# Visual capture harness — PULSEGUARD RT Cockpit.
# Runs inside the real Godot 4.7.2 engine (GUI, GL compatibility). Loads the real
# main scene, navigates every registered page, saves genuine rendered viewport
# screenshots to repo-root artifacts/visual_verification/<RUN_ID>/.

var shell: Node
var frame := 0
var phase := 0
var page_idx := 0
var out_dir := ""
var pending_pages: Array = []
var cam_idx := 0
var cams := ["OVERVIEW", "CONVEYOR", "WEIGH", "ROBOT", "PLC", "MANUAL"]


func _initialize() -> void:
	var base := ProjectSettings.globalize_path("res://")          # .../pulseguard-rt/godot/
	base = base.trim_suffix("/").trim_suffix("\\")
	var repo := base.get_base_dir()                                # .../pulseguard-rt
	var run_id := OS.get_environment("VISUAL_RUN_ID")
	if run_id.is_empty():
		run_id = Time.get_datetime_string_from_system().replace(":", "").replace("-", "").replace(" ", "_")
	out_dir = repo + "/artifacts/visual_verification/" + run_id
	DirAccess.make_dir_recursive_absolute(out_dir)
	print("CAPTURE out_dir=", out_dir)

	shell = load("res://cockpit/cockpit_shell.tscn").instantiate()
	root.add_child(shell)
	for p in shell.PAGES:
		pending_pages.append(p[0])
	print("CAPTURE pages=", pending_pages)


func _save(name: String) -> void:
	var vp := root.get_viewport()
	var img := vp.get_texture().get_image()
	if img == null:
		print("CAPTURE WARN null image ", name)
		return
	var path := out_dir + "/" + name + ".png"
	var err := img.save_png(path)
	print("CAPTURE saved path=", path, " err=", err, " size=", img.get_width(), "x", img.get_height())


func _process(_dt: float) -> bool:
	frame += 1
	print("DBG frame=", frame, " phase=", phase, " page_idx=", page_idx)
	match phase:
		0:
			if frame >= 30:
				phase = 1
				frame = 0
		1:
			_save("00_initial_overview")
			phase = 2
			frame = 0
		2:
			if page_idx < pending_pages.size():
				var id: String = pending_pages[page_idx]
				shell.goto_page(id)
				if frame >= 25:
					_save("%02d_%s" % [page_idx + 1, id])
					page_idx += 1
					frame = 0
			else:
				phase = 3
				frame = 0
		3:
			shell.goto_page("sorting")
			if frame >= 25:
				if cam_idx < cams.size():
					shell._cam_preset(cams[cam_idx])
					_save("3d_%s" % cams[cam_idx].to_lower())
					cam_idx += 1
					frame = 0
				else:
					phase = 4
					frame = 0
		4:
			shell.goto_page("overview")
			_save("99_final_overview")
			print("CAPTURE done")
			quit()
	return false
