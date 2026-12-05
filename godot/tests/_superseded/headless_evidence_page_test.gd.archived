extends SceneTree
## Cockpit page 14 (Test Evidence) + EvidenceReader: read-only, honest tier display, manifest tamper detection.
## NOTE: all bundles built here are SYNTHETIC TEST DATA in user:// (never evidence, never in evidence/).
var _fails := 0
var _checks := 0
func _check(c: bool, n: String) -> void:
	_checks += 1
	if c: print("  ok: ", n)
	else:
		_fails += 1; print("FAIL: ", n)
func _w(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE); f.store_string(text); f.close()
func _initialize() -> void:
	# ---- synthetic bundles in user:// (never touches evidence/) ----
	var root := ProjectSettings.globalize_path("user://ev_test_%d" % Time.get_ticks_msec())
	for name in ["run_20260101T000000Z_abc1234_host-model", "run_20260102T000000Z_abc1234_qnx-qemu"]:
		DirAccess.make_dir_recursive_absolute(root.path_join(name).path_join("logs"))
	var rh := root.path_join("run_20260101T000000Z_abc1234_host-model")
	_w(rh.path_join("logs/a.txt"), "hello")
	_w(rh.path_join("summary.json"), JSON.stringify({"run_id": "x", "tier": "HOST_MODEL", "source_kind": "HOST MODEL RUN — NOT QNX",
		"target": {"target": "host-model", "kind": "host-model", "reachable": true, "reason": "simulation"},
		"scenarios": [{"id": "s1", "classification": "PASS", "limits": ["ack_observed"]}], "measurements": [],
		"latency": {"qnx_latency_jitter": "NOT MEASURED (no measurement was taken on a verified QNX target in this run)"},
		"binary_hashes": {"t_x": "a".repeat(64)}, "host_guest_hash_match": "NOT APPLICABLE (not a QNX run)", "totals": {"scenarios": {"PASS": 1}}}))
	_w(rh.path_join("manifest.json"), JSON.stringify({"files": {"logs/a.txt": FileAccess.get_sha256(rh.path_join("logs/a.txt")), "summary.json": FileAccess.get_sha256(rh.path_join("summary.json"))}}))
	var rb := root.path_join("run_20260102T000000Z_abc1234_qnx-qemu")
	_w(rb.path_join("summary.json"), JSON.stringify({"run_id": "y", "tier": "BLOCKED", "source_kind": "BLOCKED — target not marked authorized_isolated=true; nothing was executed",
		"scenarios": [{"id": "s1", "classification": "BLOCKED", "reason": "target not authorized"}], "measurements": [], "totals": {}}))
	var runs := EvidenceReader.list_runs(root)
	_check(runs.size() == 2 and str(runs[0]).contains("20260102"), "runs listed newest first")
	var d := EvidenceReader.load_run(root, str(runs[1]))
	var t: String = str(d["text"])
	_check(t.contains("TIER: HOST_MODEL") and t.contains("NOT QNX"), "host bundle shows HOST_MODEL, not QNX")
	_check(t.contains("MANIFEST OK"), "manifest verified (2 files)")
	_check(t.contains("limits (not observed): ack_observed"), "limits visible")
	_check(t.contains("NOT MEASURED"), "no measurement -> NOT MEASURED")
	_check(not t.contains("TIER: QNX_TARGET"), "host bundle never shows QNX_TARGET")
	var b := EvidenceReader.load_run(root, str(runs[0]))
	_check(str(b["text"]).contains("TIER: BLOCKED") and str(b["text"]).contains("target not authorized"), "blocked bundle shows reason")
	_check(str(b["text"]).contains("NOT HASH-CHECKED") and not str(b["text"]).contains("MANIFEST PROBLEMS"), "missing manifest is stated as not hash-checked (not as tamper)")
	# tamper
	_w(rh.path_join("logs/a.txt"), "tampered")
	var d2 := EvidenceReader.load_run(root, str(runs[1]))
	_check(str(d2["text"]).contains("MANIFEST PROBLEMS") and str(d2["text"]).contains("modified after run: logs/a.txt"), "modified file detected")
	# ---- cockpit page ----
	var shell: Control = (load("res://cockpit/cockpit_shell.tscn") as PackedScene).instantiate()
	root_node(shell)
	await process_frame
	var ids: Array = []
	for p in shell.PAGES: ids.append(p[0])
	_check(ids.has("evidence") and ids.has("scenarios") and ids.size() == 15, "cockpit has 15 pages incl. evidence + scenarios")
	shell.goto_page("evidence")
	await process_frame
	_check(shell._pages["evidence"].visible, "evidence page visible")
	var txt: String = (shell._txt["evidence"] as RichTextLabel).text
	_check(txt.contains("TIER:") or txt.contains("NOT AVAILABLE"), "evidence page shows a tier or NOT AVAILABLE")
	_check(shell._pages["overview"].visible == false, "overview hidden while evidence shown")
	shell.goto_page("overview")
	await process_frame
	_check(shell._dispatch.get_parent() == shell._ov_slot, "overview still hosts the four-arm cell")
	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	quit(1 if _fails > 0 else 0)
func root_node(n: Node) -> void: root.add_child(n)
