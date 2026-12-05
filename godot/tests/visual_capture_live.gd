extends SceneTree

# Captures the LIVE-mode disconnected/unknown source state.
# Requires COCKPIT_AUTOCONNECT=1 so the shell attempts to reach the QNX bridge.
# With no bridge reachable, source_info() should report DISCONNECTED/UNKNOWN.
# Saves genuine rendered screenshots to repo-root artifacts/visual_verification/<RUN_ID>/.

var shell: Node
var frame := 0
var out_dir := ""

func _initialize() -> void:
	var base := ProjectSettings.globalize_path("res://").trim_suffix("/").trim_suffix("\\")
	var repo := base.get_base_dir()
	var run_id := OS.get_environment("VISUAL_RUN_ID")
	if run_id.is_empty():
		run_id = Time.get_datetime_string_from_system().replace(":", "").replace("-", "").replace(" ", "_")
	out_dir = repo + "/artifacts/visual_verification/" + run_id
	DirAccess.make_dir_recursive_absolute(out_dir)
	shell = load("res://cockpit/cockpit_shell.tscn").instantiate()
	root.add_child(shell)
	print("LIVE out_dir=", out_dir)

func _save(name: String) -> void:
	var img := root.get_viewport().get_texture().get_image()
	if img == null:
		print("LIVE WARN null image ", name); return
	var path := out_dir + "/" + name + ".png"
	img.save_png(path)
	print("LIVE saved ", path, " ", img.get_width(), "x", img.get_height())

func _process(_dt: float) -> bool:
	frame += 1
	if frame == 30:
		_save("live_early_source")
		print("LIVE source_early=", shell.source_info())
	elif frame == 120:
		_save("live_late_source")
		print("LIVE source_late=", shell.source_info())
	elif frame == 150:
		shell.goto_page("overview")
		_save("live_disconnected_overview")
		print("LIVE done")
		quit()
	return false
