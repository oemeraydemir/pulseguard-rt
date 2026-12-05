extends Node
## Renders the Evidence Explorer + Scenarios/Targets pages. Unique output dir; never overwrites.
## PGRT_RENDER_SET=real  -> repository evidence/ (real bundles)
## PGRT_RENDER_SET=synth -> PULSEGUARD_EVIDENCE_ROOT override with SYNTHETIC TEST DATA (the page shows an override banner)
var OUT := "/home/claude/renders/explorer_20261120_r2"
var shell: Control
func _ready() -> void:
	if DisplayServer.get_name() == "headless": get_tree().quit(2); return
	var set_name := OS.get_environment("PGRT_RENDER_SET")
	OUT += "_" + set_name
	if DirAccess.dir_exists_absolute(OUT): push_error("refusing to overwrite"); get_tree().quit(2); return
	DirAccess.make_dir_recursive_absolute(OUT)
	shell = (load("res://cockpit/cockpit_shell.tscn") as PackedScene).instantiate()
	add_child(shell)
	call_deferred("_run", set_name)
func _snap(file: String) -> void:
	for i in range(6): await get_tree().process_frame
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(OUT + "/" + file)
	print("RENDERED ", OUT, "/", file)
func _select(sub: String) -> bool:
	for i in range(shell._ev_runs.size()):
		if str(shell._ev_runs[i]).contains(sub):
			shell._ev_pick.select(i); shell._on_evidence_pick(i); return true
	print("NOT FOUND ", sub); return false
func _tab(n: int) -> void:
	(shell._ev_scn_pick.get_parent().get_parent().get_parent() as TabContainer).current_tab = n
func _run(set_name: String) -> void:
	await get_tree().create_timer(2.0).timeout
	shell.goto_page("evidence")
	if set_name == "real":
		_select("_host-model"); _tab(0); shell._on_evidence_verify()
		await _snap("R1_summary_verify_verified.png")
		_tab(1)
		var k := 0
		for i in range(shell._ev_scn_pick.item_count):
			if shell._ev_scn_pick.get_item_text(i) == "safe_stop_resume": k = i
		shell._ev_scn_pick.select(k); shell._on_evidence_filter(k)
		await _snap("R2_timeline_safe_stop_resume.png")
		_tab(2)
		for i in range(shell._ev_files.size()):
			if str(shell._ev_files[i]) == "target/probe.json": shell._ev_file_pick.select(i); shell._on_evidence_file(i)
		await _snap("R3_files_preview_probe.png")
		_select("_qnx-qemu"); _tab(0); shell._on_evidence_verify()
		await _snap("R4_blocked_qnx_bundle_verified_integrity.png")
		_select("run_20261118T114754Z"); _tab(0); shell._on_evidence_verify()
		await _snap("R5_legacy_no_manifest.png")
		_tab(1)
		await _snap("R6_legacy_timeline_no_delta.png")
		shell.goto_page("scenarios")
		await _snap("R7_scenarios_targets.png")
	else:
		_select("SYNTHETIC_tampered"); _tab(0); shell._on_evidence_verify()
		await _snap("S1_tampered_hash_mismatch.png")
		_select("SYNTHETIC_corrupt"); _tab(0); shell._on_evidence_verify()
		await _snap("S2_corrupt_events_invalid.png")
		_tab(1)
		await _snap("S3_corrupt_events_timeline.png")
		_select("FORGED_CLAIM"); _tab(0); shell._on_evidence_verify()
		await _snap("S4_forged_qnx_claim.png")
		# verify that cannot run: the same code path with an interpreter that does not exist (simulated unavailable Python)
		var v := EvidenceReader.run_verify(shell._ev_cur_run, EvidenceReader.evidence_root(), ["no_such_python_interpreter"])
		shell._ev_verify_lbl.text = EvidenceReader.format_verify(v, false) + "\n[color=#c586ff](render forced an unavailable interpreter to show this state)[/color]"
		await _snap("S5_verify_not_available.png")
	get_tree().quit(0)
