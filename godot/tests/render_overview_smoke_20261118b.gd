extends Node
## Smoke render (unique name, new output dir). FIXTURE playback only.
const OUT := "/home/claude/renders/smoke_20261118"
const SHELL_SCENE := "res://cockpit/cockpit_shell.tscn"
func _ready() -> void:
	if DisplayServer.get_name() == "headless":
		push_error("needs graphical renderer"); get_tree().quit(2); return
	DirAccess.make_dir_recursive_absolute(OUT)
	var shell: Control = (load(SHELL_SCENE) as PackedScene).instantiate()
	add_child(shell)
	shell.goto_page("dispatch")
	var d = shell._dispatch
	d.autoplay = false
	# pick the fixture row with the most packages, not stopped
	var best := 0; var bs := -1
	for i in range(d.rows.size()):
		var r: Dictionary = d.rows[i]
		if not bool(r.get("stopped", false)) and r.get("packages", []).size() > bs:
			bs = r.get("packages", []).size(); best = i
	d.apply_row(d.rows[best], best)
	d._set_view("OVERVIEW", true)
	for f in range(20): await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	print("IMG ", img.get_width(), "x", img.get_height(), " row=", best, " rows=", d.rows.size())
	img.save_png(OUT + "/overview.png")
	get_tree().quit(0)
