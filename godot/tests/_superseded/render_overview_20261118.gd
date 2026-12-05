extends Node
## Renders cockpit page 1 (four-arm Overview) and related pages. Unique output dir, never overwrites.
## FIXTURE run: no env.  LIVE-no-bridge run: COCKPIT_AUTOCONNECT=1.
var OUT := "/home/claude/renders/overview_20261118_r3"
func _ready() -> void:
	if DisplayServer.get_name() == "headless": get_tree().quit(2); return
	var live := OS.get_environment("COCKPIT_AUTOCONNECT") == "1"
	OUT += "_live" if live else "_fixture"
	if DirAccess.dir_exists_absolute(OUT): push_error("refusing to overwrite"); get_tree().quit(2); return
	DirAccess.make_dir_recursive_absolute(OUT)
	var shell: Control = (load("res://cockpit/cockpit_shell.tscn") as PackedScene).instantiate()
	add_child(shell)
	call_deferred("_run", shell, live)
func _wait(n: int) -> void:
	for i in range(n): await get_tree().process_frame
func _snap(file: String) -> void:
	await _wait(5)
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	img.save_png(OUT + "/" + file)
	print("RENDERED ", OUT, "/", file, " ", img.get_width(), "x", img.get_height())
func _run(shell: Control, live: bool) -> void:
	await get_tree().create_timer(6.0 if live else 2.0).timeout
	var d = shell._dispatch
	d.autoplay = false
	var run_i := 0; var best := -1; var stop_i := -1; var bn := -1
	for i in range(d.rows.size()):
		var r: Dictionary = d.rows[i]
		if bool(r.get("stopped", false)):
			if stop_i < 0: stop_i = i
		elif r.get("packages", []).size() > bn: bn = r.get("packages", []).size(); best = i
	d.apply_row(d.rows[best], best)
	shell.goto_page("overview"); await _snap("O1_overview_live_no_bridge.png" if live else "O1_overview_fixture_running.png")
	if live:
		shell.goto_page("pipeline"); await _snap("O2_pipeline_live_no_bridge.png")
	else:
		d.apply_row(d.rows[stop_i], stop_i)
		shell.goto_page("overview"); await _snap("O2_overview_fixture_safe_stop.png")
		d.apply_row(d.rows[best], best)
		shell.goto_page("dispatch"); await _snap("O3_dispatch_page12_full.png")
		shell.goto_page("sorting"); await _snap("O4_legacy_single_cell_page2.png")
		shell.goto_page("overview"); await _snap("O5_overview_back_from_legacy.png")
	get_tree().quit(0)
