extends Node
## Renders the cockpit in LIVE mode with NO reachable bridge (COCKPIT_AUTOCONNECT=1,
## default host unreachable). The cockpit must show DISCONNECTED / STALE / NOT_AVAILABLE
## and must not fall back silently to fixture data. Unique output dir; never overwrites.
const OUT := "/home/claude/renders/stale_20261118_r2"
const SHELL_SCENE := "res://cockpit/cockpit_shell.tscn"
func _ready() -> void:
	if DisplayServer.get_name() == "headless":
		get_tree().quit(2); return
	if DirAccess.dir_exists_absolute(OUT):
		push_error("refusing to overwrite"); get_tree().quit(2); return
	DirAccess.make_dir_recursive_absolute(OUT)
	var shell: Control = (load(SHELL_SCENE) as PackedScene).instantiate()
	add_child(shell)
	call_deferred("_run", shell)
func _wait(n: int) -> void:
	for i in range(n): await get_tree().process_frame
func _snap(file: String) -> void:
	await _wait(4)
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	img.save_png(OUT + "/" + file)
	print("RENDERED ", OUT, "/", file, " ", img.get_width(), "x", img.get_height())
func _run(shell: Control) -> void:
	print("STALE_RUN start")
	await get_tree().create_timer(8.0).timeout   # wall-clock: let the connect attempt fail
	shell.goto_page("overview");  await _snap("S1_overview_live_no_bridge.png")
	shell.goto_page("pipeline");  await _snap("S2_pipeline_not_available.png")
	shell.goto_page("dispatch");  await _snap("S3_dispatch_context_live_no_bridge.png")
	shell.goto_page("hypervisor"); await _snap("S4_hypervisor_not_configured.png")
	get_tree().quit(0)
