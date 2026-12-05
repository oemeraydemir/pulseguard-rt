extends SceneTree

## Headless test: Evidence / Run Explorer + Scenarios page + EvidenceIndex.
## Builds SYNTHETIC evidence folders in user:// (clearly synthetic; never real runs) and checks that:
##  - runs are listed with id/date/tier/result/source/scenario count/hash,
##  - mock/self-test and malformed folders are NOT accepted as evidence,
##  - a missing QNX run is shown BLOCKED / UNAVAILABLE and nothing QNX is ever fabricated,
##  - unmeasured values stay NOT MEASURED, un-observable ACK/restart stays NOT OBSERVED,
##  - verify only runs the fixed command on listed PGEV_* folders, and "not available" is never shown as success,
##  - the UI has no control path and no network/IPC primitives.
## Run: godot --headless --path godot --script res://tests/headless_evidence_explorer_test.gd
##
## NOTE: The UI section (EvidenceExplorer / ScenariosPage) is exercised from _process(),
## after the nodes are inside a valid SceneTree. During SceneTree._initialize() the root
## window is not yet live and get_tree() returns null, which would break the explorer's
## cockpit-group handoff (_on_select calls get_tree().call_group). We deliberately do NOT
## weaken or bypass that handoff; we only run it at a time when the tree is valid.

var _fails := 0
var _checks := 0
var _base := ""
var _started := false

func _ck(c: bool, m: String) -> void:
	_checks += 1
	if c: print("PASS  ", m)
	else:
		_fails += 1
		print("FAIL  ", m)

func _w(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()

func _manifest(dir: String) -> void:
	var lines: PackedStringArray = []
	_collect(dir, "", lines)
	_w(dir.path_join("SHA256SUMS.txt"), "\n".join(lines) + "\n")

func _collect(root: String, sub: String, out: PackedStringArray) -> void:
	var d := root.path_join(sub) if not sub.is_empty() else root
	var da := DirAccess.open(d)
	for f in da.get_files():
		if f == "SHA256SUMS.txt": continue
		var rel := (sub + "/" + f) if not sub.is_empty() else f
		out.append("%s  %s" % [FileAccess.get_sha256(d.path_join(f)), rel])
	for s in da.get_directories():
		_collect(root, (sub + "/" + s) if not sub.is_empty() else s, out)

func _mk_run(id: String, kind: String, tier: String, extra: Dictionary = {}) -> String:
	var dir := _base.path_join(id)
	var raw := "PASS: alpha\nPASS: beta\n"
	_w(dir.path_join("raw/t1.stdout.log"), raw)
	var ev: PackedStringArray = []
	var evs := [["run_start", "runner", {}], ["test_start", "t1", {}], ["assertion", "t1", {"result": "PASS", "line": 1, "text": "alpha"}], ["assertion", "t1", {"result": "PASS", "line": 2, "text": "beta"}], ["test_end", "t1", {"status": "PASS"}], ["run_end", "runner", {}]]
	var n := 0
	for e in evs:
		n += 1
		var d := {"seq": n, "mono_ns": 1000000 * n, "run_id": id, "event": e[0], "source": e[1]}
		d.merge(e[2])
		ev.append(JSON.stringify(d))
	_w(dir.path_join("events.jsonl"), "\n".join(ev) + "\n")
	var s := {"schema": "pg-evidence-1", "run_id": id, "source_kind": kind, "counts": {"PASS": 1, "FAIL": 0, "BLOCKED": 1, "NOT RUN": 0},
		"tests": {"t1": {"id": "t1", "status": "PASS", "exit_code": 0, "assertions": 2, "failed": 0, "raw_stdout": "raw/t1.stdout.log", "binary_sha256": "ab".repeat(32)}, "g1": {"id": "g1", "status": "BLOCKED"}},
		"scenarios": [{"id": "SC01", "title": "four zones", "host_model_status": "PASS", "qnx_guest_status": "NOT REQUIRED", "overall": "PASS"},
			{"id": "SC03", "title": "ack", "host_model_status": "PASS", "qnx_guest_status": "BLOCKED", "overall": "BLOCKED"}],
		"git": {"commit": "0123456789abcdef"}, "git_dirty_entries": 3, "command_ack_latency": "NOT MEASURED", "heartbeat_jitter": "NOT MEASURED",
		"host_guest_binary_hash_match": "NOT APPLICABLE (synthetic)", "environment": {"os": "synthetic"}}
	if not tier.is_empty():
		s["target"] = {"tier": tier, "label": "synthetic test target"}
	s.merge(extra, true)
	_w(dir.path_join("summary.json"), JSON.stringify(s))
	_manifest(dir)
	return dir

func _initialize() -> void:
	_base = ProjectSettings.globalize_path("user://pg_explorer_test_%d" % Time.get_ticks_usec())
	DirAccess.make_dir_recursive_absolute(_base)
	_mk_run("PGEV_20261101T100000Z_aaaa", "HOST_MODEL_TEST", "")
	var qnx_extra := {"tests": {"guest_rt_bench_default": {"id": "guest_rt_bench_default", "status": "PASS", "measured": {"platform": "synthetic", "rate_hz": 1000, "samples": 10, "busy_threads": 0, "wakeup_latency_us": {"p99": 12.5, "max": 20.0}, "ipc_rtt_us": {"p99": 7.5}}}},
		"counts": {"PASS": 1, "FAIL": 0, "BLOCKED": 0, "NOT RUN": 0}, "host_guest_binary_hash_match": "MATCH",
		"scenarios": [{"id": "SC03", "title": "ack", "host_model_status": "see host run", "qnx_guest_status": "PASS", "overall": "PASS"}]}
	_mk_run("PGEV_QNXG_20261102T100000Z_bbbb", "QNX_GUEST_TEST", "T2_QNX_TARGET", qnx_extra)
	_mk_run("PGEV_20261103T100000Z_cccc", "MOCK_SELFTEST", "")
	var d_dir := _mk_run("PGEV_20261104T100000Z_dddd", "HOST_MODEL_TEST", "")
	_w(d_dir.path_join("raw/t1.stdout.log"), "PASS: alpha\nPASS: beta\nFAIL: injected after manifest\n")     # tamper
	DirAccess.make_dir_recursive_absolute(_base.path_join("not_a_run"))
	DirAccess.make_dir_recursive_absolute(_base.path_join("PGEV_bad name"))

func _process(_dt: float) -> bool:
	if _started:
		return false
	_started = true
	_run_checks()
	return true

func _run_checks() -> void:
	# ---- index ----------------------------------------------------------------------
	var rows := EvidenceIndex.list_runs(_base)
	_ck(rows.size() == 4, "only PGEV_* folders listed (not_a_run / 'PGEV_bad name' ignored)")
	_ck(str(rows[0]["run_id"]).ends_with("dddd") and str(rows[3]["run_id"]).ends_with("aaaa"), "runs sorted newest first")
	var by := {}
	for r in rows: by[str(r["run_id"]).right(4)] = r
	_ck(str(by["aaaa"]["tier"]) == "T0_HOST_MODEL" and str(by["aaaa"]["tier_label"]) == "HOST MODEL", "host run tier derived from source kind when summary has no target")
	_ck(str(by["bbbb"]["tier"]) == "T2_QNX_TARGET" and str(by["bbbb"]["date"]) == "2026-11-02 10:00 UTC", "QNX run tier + date parsed from run id")
	_ck(str(by["cccc"]["state"]) == "INVALID" and str(by["cccc"]["result"]) == "INVALID", "mock/self-test run is INVALID, not accepted evidence")
	_ck(int(by["aaaa"]["scenario_count"]) == 2 and str(by["aaaa"]["hash"]).begins_with("abababab"), "scenario count and short binary hash shown")
	_ck(str(by["aaaa"]["result"]) == "PASS · 1 BLOCKED", "result text keeps BLOCKED visible, not a bare PASS")
	var ov := EvidenceIndex.tier_overview(rows)
	_ck(str(ov["T2_QNX_TARGET"]["state"]).begins_with("PASS"), "QNX tier shows its own run when one exists")
	var only_host: Array = rows.filter(func(r: Dictionary) -> bool: return str(r["tier"]) != "T2_QNX_TARGET")
	var ov2 := EvidenceIndex.tier_overview(only_host)
	_ck(str(ov2["T2_QNX_TARGET"]["state"]) == "BLOCKED", "no QNX run -> QNX tier BLOCKED (nothing fabricated)")
	_ck(str(ov2["T3_PHYSICAL"]["state"]) == "BLOCKED" and str(ov2["T1_FIXTURE_REPLAY"]["state"]) != "PASS", "physical tier BLOCKED; replay tier never PASS")
	_ck(EvidenceIndex.list_runs("/nonexistent_dir_pg").is_empty(), "missing evidence directory -> empty list, no invented rows")

	# ---- events / files / measurements --------------------------------------------
	var ev := EvidenceIndex.load_events(str(by["aaaa"]["dir"]))
	_ck(int(ev["total"]) == 6 and float((ev["rows"] as Array)[0]["rel_ms"]) == 0.0 and absf(float((ev["rows"] as Array)[5]["rel_ms"]) - 5.0) < 0.001, "timeline: 6 events, relative time from first event")
	_ck(str(EvidenceIndex.load_events("/nonexistent")["state"]) == "NOT AVAILABLE", "no events.jsonl -> NOT AVAILABLE")
	var kinds := {}
	for f in EvidenceIndex.list_files(str(by["aaaa"]["dir"])): kinds[str(f["kind"])] = true
	_ck(kinds.has("RAW LOG") and kinds.has("EVENT LOG") and kinds.has("SUMMARY") and kinds.has("MANIFEST"), "files classified (raw log, event log, summary, manifest)")
	var ml_h := "\n".join(EvidenceIndex.measurement_lines(EvidenceIndex.load_summary(str(by["aaaa"]["dir"]))))
	_ck(ml_h.contains("NOT MEASURED") and not ml_h.contains("µs · MsgSend"), "host run: latency/jitter/QNX bench are NOT MEASURED")
	var ml_q := "\n".join(EvidenceIndex.measurement_lines(EvidenceIndex.load_summary(str(by["bbbb"]["dir"]))))
	_ck(ml_q.contains("p99 12.5 µs") and ml_q.contains("guest clock") and ml_q.contains("command -> ACK latency: NOT MEASURED"), "QNX run: bench values shown with context; command->ACK stays NOT MEASURED")

	# ---- verify (fixed command) -----------------------------------------------------
	for bad in ["../etc", "PGEV_x;rm -rf /", "PGEV_nonexistent", ""]:
		_ck(str(EvidenceIndex.verify(bad, _base)["state"]) == "NOT AVAILABLE", "verify refuses run id '%s'" % bad)
	var va := EvidenceIndex.verify("PGEV_20261101T100000Z_aaaa", _base)
	var vd := EvidenceIndex.verify("PGEV_20261104T100000Z_dddd", _base)
	if str(va["state"]) == "DONE":
		_ck(str(va["result"]) == "VERIFIED_PARTIAL", "verify: intact run whose binaries are not shipped is VERIFIED_PARTIAL (never plain VERIFIED)")
		_ck(str(vd["result"]) == "FAILED", "verify: tampered run FAILED")
	else:
		_ck(str(va["state"]) == "NOT AVAILABLE" and str(vd["state"]) == "NOT AVAILABLE", "verify unavailable -> reported NOT AVAILABLE (never success): " + str(va.get("reason", "")))

	# ---- catalogue --------------------------------------------------------------------
	var runner := FileAccess.get_file_as_string(ProjectSettings.globalize_path("res://").path_join("../tool/pg_evidence_run.py").simplify_path())
	var re := RegEx.new()
	re.compile("\\(\"(SC\\d\\d)\"")
	var ids := {}
	for m in re.search_all(runner): ids[m.get_string(1)] = true
	var cat_ids := {}
	for sc in ScenarioCatalog.all(): cat_ids[str(sc["id"])] = true
	_ck(not ids.is_empty() and ids.keys().size() == cat_ids.keys().size() and ids.keys().all(func(k: String) -> bool: return cat_ids.has(k)), "scenario catalogue matches the runner's scenario matrix (%d ids)" % ids.keys().size())
	var sc03 := ScenarioCatalog.by_id("SC03")
	_ck(str(ScenarioCatalog.status_for(sc03, "qnx", {}, {})["state"]) == "BLOCKED", "SC03 on QNX without a run -> BLOCKED")
	_ck(str(ScenarioCatalog.status_for(ScenarioCatalog.by_id("SC02"), "replay", {}, {})["state"]) == "NOT OBSERVABLE", "SC02 in replay -> NOT OBSERVABLE")
	_ck(str(ScenarioCatalog.status_for(sc03, "hil", {}, {})["state"]) == "BLOCKED", "hardware tier -> BLOCKED")
	_ck(str(ScenarioCatalog.status_for(ScenarioCatalog.by_id("SC01"), "host", {}, {})["state"]) == "NO RUN", "host scenario without any run -> NO RUN (not PASS)")

	# ---- UI -----------------------------------------------------------------------------
	var ex := EvidenceExplorer.new()
	ex.base_override = _base
	root.add_child(ex)
	ex.refresh()
	_ck(ex.tree.get_root().get_child_count() == 4, "explorer tree lists the 4 run folders")
	_ck(ex.tier_box.get_child_count() >= 4, "explorer shows the four target tiers")
	_ck(ex.t_summary.text.contains("NOT MEASURED") and not ex.t_summary.text.contains("LIVE"), "selected (newest) run summary: NOT MEASURED present, never labelled LIVE")
	var it := ex.tree.get_root().get_child(3)          # aaaa = oldest = last row
	it.select(0)
	ex._on_select()
	_ck(ex.t_summary.text.contains("NOT AVAILABLE") and ex.t_summary.text.contains("receipt ACK"), "host run without chain file: chain NOT AVAILABLE + RESUME_RECEIVED caveat")
	_ck(ex.t_scen.text.contains("NOT OBSERVED") and ex.t_scen.text.contains("ACK"), "scenario tab lists ACK as NOT OBSERVED on the host tier")
	it = ex.tree.get_root().get_child(1)               # cccc mock
	it.select(0)
	ex._on_select()
	_ck(ex.t_summary.text.contains("INVALID") and ex.t_summary.text.contains("NOT accepted"), "mock run selected: shown INVALID / not accepted")
	it = ex.tree.get_root().get_child(2)               # bbbb qnx
	it.select(0)
	ex._on_select()
	_ck(ex.t_summary.text.contains("QNX TARGET") and ex.t_summary.text.contains("synthetic test target"), "QNX run summary shows tier and target note")
	ex._on_verify()
	_ck(ex.t_verify.text.contains("VERIFIED") or ex.t_verify.text.contains("NOT AVAILABLE") or ex.t_verify.text.contains("PARTIAL"), "verify tab shows a verification outcome or NOT AVAILABLE")
	ex.f_kind.select(2)
	ex._fill_timeline()
	_ck(ex.t_time.text.contains("assertion") and not ex.t_time.text.contains("run_start"), "timeline filter: assertions only")
	var sp := ScenariosPage.new()
	sp.base_override = _base
	root.add_child(sp)
	sp.refresh()
	_ck(sp.tree.get_root().get_child_count() == ScenarioCatalog.all().size(), "scenario page lists every catalogue scenario")
	sp.tree.get_root().get_child(2).select(0)           # SC03
	sp._on_select()
	_ck(sp.detail.text.contains("run PGEV_QNXG_20261102T100000Z_bbbb"), "SC03 QNX status is attributed to the QNX run that provides it")
	_ck(sp.detail.text.contains("FIXTURE / REPLAY") and sp.detail.text.contains("BLOCKED"), "scenario detail separates replay and BLOCKED hardware")
	sp.base_override = _base.path_join("only_host_nonexistent")
	sp.refresh()
	sp.tree.get_root().get_child(2).select(0)
	sp._on_select()
	_ck(sp.detail.text.contains("No QNX-guest evidence run exists"), "without any QNX run the page says so and shows BLOCKED")

	# ---- static safety scan -----------------------------------------------------------------
	var danger := ["send_command", "StreamPeerTCP", "HTTPRequest", "UDPServer", "PacketPeerUDP", "OS.shell_open", "OS.create_process"]
	var clean := true
	var exec_files := 0
	for f in ["evidence_index", "evidence_explorer", "scenarios_page", "scenario_catalog", "scenario_context"]:
		var src := FileAccess.get_file_as_string("res://evidence/%s.gd" % f)
		for d in danger:
			if src.contains(d): clean = false
		if src.contains("OS.execute("): exec_files += 1
	_ck(clean, "evidence UI has no control / network / shell-open primitives")
	_ck(exec_files == 1 and FileAccess.get_file_as_string("res://evidence/evidence_index.gd").contains("OS.execute("), "OS.execute exists only in EvidenceIndex.verify (fixed argv)")

	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	print("EVIDENCE_EXPLORER ", "PASS" if _fails == 0 else "FAIL")
	quit(1 if _fails > 0 else 0)
