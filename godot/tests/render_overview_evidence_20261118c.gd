extends SceneTree

## Renders the four-arm Overview, its source/stale states, the evidence page and the
## legacy single-cell page to PNG.  Needs a real renderer (not --headless).
## Unique output dir, never overwrites.  Env PG_RENDER_OUT = output dir.
## LIVE state is produced by INJECTING a recorded QNX capture line through the
## cockpit's snapshot hook (NOT a live connection) — the file name says so.

var _out := ""
var _shell: Control

func _initialize() -> void:
	_out = OS.get_environment("PG_RENDER_OUT")
	if _out.is_empty() or DirAccess.dir_exists_absolute(_out) or DisplayServer.get_name() == "headless":
		push_error("need PG_RENDER_OUT (new dir) and a non-headless display")
		quit(2)
		return
	DirAccess.make_dir_recursive_absolute(_out)
	_shell = (load("res://cockpit/cockpit_shell.tscn") as PackedScene).instantiate()
	root.add_child(_shell)
	_run.call_deferred()

func _wait(n: int) -> void:
	for i in range(n):
		await process_frame

func _snap(file: String) -> void:
	await _wait(6)
	await RenderingServer.frame_post_draw
	var img := root.get_texture().get_image()
	img.save_png(_out.path_join(file))
	print("RENDERED ", file, " ", img.get_width(), "x", img.get_height())

var _live_line := ""
func _tick() -> void:
	if not _live_line.is_empty():
		_inject(_live_line)

func _inject(line: String) -> void:
	_shell.main_page.client._last_message_msec = Time.get_ticks_msec()
	_shell._live_connected = true
	_shell._on_live_snapshot(BridgeSnapshot.parse_line(line))

func _run() -> void:
	var cap := OS.get_environment("PG_CAPTURE_LINE")
	await create_timer(3.0).timeout
	_shell.goto_page("dispatch")                          # let the fixture dispatch trace advance
	await create_timer(14.0).timeout
	_shell.goto_page("overview")
	await _snap("R1_overview_fixture_replay.png")
	_shell.goto_page("evidence")
	await _snap("R2_evidence_page.png")
	_shell.goto_page("sorting")
	await _snap("R3_legacy_single_cell_page2.png")
	_shell.goto_page("overview")
	_shell._set_mode("LIVE")                              # live selected, nothing received
	await create_timer(0.5).timeout
	await _snap("R4_overview_live_selected_no_data_UNKNOWN.png")
	if not cap.is_empty():
		_live_line = cap
		process_frame.connect(_tick)                      # keep data fresh despite slow software rendering
		await _wait(3)
		await _snap("R5_overview_INJECTED_recorded_qnx_capture.png")
		_live_line = ""
		process_frame.disconnect(_tick)
		_shell._live_connected = false                    # link lost
		await create_timer(0.6).timeout
		await _snap("R6_overview_link_lost_STALE.png")
	# ---- Run Explorer / Scenarios / Library (real evidence folders found on disk) ----
	_shell._set_mode("FIXTURE")
	_shell.goto_page("evidence")
	await _wait(4)
	var ex = _shell._explorer
	ex.tabs.current_tab = 0
	await _snap("R7_run_explorer_summary.png")
	ex.tabs.current_tab = 1
	await _snap("R8_run_explorer_scenarios_tab.png")
	ex.tabs.current_tab = 2
	await _snap("R9_run_explorer_timeline.png")
	ex.tabs.current_tab = 3
	await _snap("R10_run_explorer_files_measurements.png")
	ex.tabs.current_tab = 4
	ex._on_verify()
	await _snap("R11_run_explorer_verify.png")
	_shell.goto_page("scenarios")
	await _wait(3)
	_shell._scen_page.tree.get_root().get_child(2).select(0)
	_shell._scen_page._on_select()
	await _snap("R12_scenarios_targets_SC03.png")
	_shell.goto_page("library")
	await create_timer(2.0).timeout
	await _snap("R13_component_library_legacy_reference.png")
	_shell.goto_page("overview")
	await _snap("R14_overview_with_navigation.png")
	quit(0)
