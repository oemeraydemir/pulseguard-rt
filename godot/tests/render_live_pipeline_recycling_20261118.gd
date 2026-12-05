extends Node

## Task B visual acceptance renderer (2026-11-18).
##
## Renders two REAL views from the running QNX stack:
##   1. Cockpit page 13 «Live 4-Zone Pipeline» in LIVE · QNX SIMULATION mode,
##      with direct per-zone terminal counters (RED/BLUE/GREEN/YELLOW) read from
##      the additive `pipeline3` block of the live bridge stream.
##   2. Dispatch 3D cell showing the four recycling/reject bins (one beside each
##      robot arm) labelled «RECYCLING / REJECT · <COLOR>» with a "PROPOSED /
##      SIMULATED ROUTING" note.
##
## Requires a running QNX telemetry bridge (default 192.168.56.103:7777) and a
## graphical renderer.  Run:
##   COCKPIT_AUTOCONNECT=1 godot --path . --script res://tests/render_live_pipeline_recycling_20261118.gd
##
## Output: res://artifacts/live_pipeline_recycling_20261118/*.png

const OUTPUT_DIR := "res://artifacts/live_pipeline_recycling_20261118"
const SHELL_SCENE := "res://cockpit/cockpit_shell.tscn"

var _shell: Control
var _live_ready := false
var _snap_count := 0
var _steps := 0
var _deadline_ms := 90_000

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
	# The shell auto-connects to the QNX bridge when COCKPIT_AUTOCONNECT=1.
	_shell.goto_page("pipeline")
	_shell.main_page.client.snapshot_received.connect(_on_snap)

func _on_snap(snap: Dictionary) -> void:
	_snap_count += 1
	if _snap_count == 1:
		print("LIVE_FIRST_SNAP stale=", snap.get("stale"),
			" cap=", snap.get("capabilities", {}).get("pipeline3"))

func _capture(file: String, label: String) -> bool:
	for frame in range(12):
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	if image == null or image.is_empty() or image.get_width() < 800 or image.get_height() < 600:
		push_error("Invalid screenshot for " + file)
		return false
	var path := ProjectSettings.globalize_path(OUTPUT_DIR.path_join(file))
	var err := image.save_png(path)
	if err != OK:
		push_error("Failed to save " + path)
		return false
	print("RENDERED ", path, " size=", image.get_width(), "x", image.get_height(), " ", label)
	return true

func _process(_dt: float) -> void:
	_steps += 1
	if Time.get_ticks_msec() > _deadline_ms:
		print("TIMEOUT no live pipeline made it before deadline")
		get_tree().quit(1)
		return
	if _live_ready:
		return
	if _snap_count >= 2 and _steps > 30:
		_live_ready = true
		print("LIVE_CAPTURE_START snaps=", _snap_count)
		_run_capture_sequence()

func _run_capture_sequence() -> void:
	var ok := await _capture("01_cockpit_page13_live_pipeline.png",
		"cockpit page 13 LIVE pipeline")
	if not ok:
		get_tree().quit(1)
		return
	# Switch to the Dispatch 3D cell to show the recycling bins.
	_shell.goto_page("dispatch")
	ok = await _capture("02_dispatch_recycling_bins.png",
		"dispatch 3D recycling bins")
	if not ok:
		get_tree().quit(1)
		return
	get_tree().quit(0)
