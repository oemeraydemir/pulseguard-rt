extends SceneTree

## Headless test: pgrt schema-v2 bridge (Godot cockpit reading pulseguard.py bundles).
## Proves the cockpit now lists run_* v2 folders, loads them as first-class evidence, parses the
## v2 event timeline, renders v2 measurements, and routes verification to tool/pulseguard.py.
## The synthetic bundle is clearly synthetic (user://); the real pgrt host-model bundle in
## ../evidence is also listed/read to prove end-to-end recognition. Nothing is run or fabricated.
## Run: godot --headless --path godot --script res://tests/headless_evidence_bridge_v2_test.gd

var _fails := 0
var _checks := 0
var _base := ""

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

func _mk_blocked_run(id: String) -> void:
	var dir := _base.path_join(id)
	var s := {
		"schema_version": 2, "run_id": id, "tier": "BLOCKED",
		"source_kind": "BLOCKED — nothing was executed: target is not marked authorized_isolated=true; the tool does not connect", "synthetic": true,
		"target": {"name": "qnx-qemu", "kind": "qnx-qemu", "probe": {"tier": "BLOCKED", "reachable": false}},
		"scenarios": [
			{"id": "safe_stop_resume", "title": "SAFE_STOP -> RESUME", "variant": "qnx", "classification": "BLOCKED", "limits": [], "reason": "target not authorized"},
			{"id": "four_zone_sorting", "title": "Four-zone sorting", "variant": "qnx", "classification": "BLOCKED", "limits": [], "reason": "target not authorized"},
		],
		"tests": [], "measurements": [],
		"latency": {"qnx_latency_jitter": "NOT MEASURED — nothing was executed"},
		"totals": {"scenarios": {"PASS": 0, "FAIL": 0, "NOT RUN": 0, "BLOCKED": 2}, "tests": {"PASS": 0, "FAIL": 0}},
		"binary_hashes": {}, "host_guest_hash_match": {},
	}
	_w(dir.path_join("summary.json"), JSON.stringify(s, "  "))

func _mk_v2_run(id: String) -> String:
	var dir := _base.path_join(id)
	# pgrt schema v2 summary shape
	var s := {
		"schema_version": 2, "run_id": id, "tier": "HOST_MODEL",
		"source_kind": "HOST MODEL — simulation on the developer host; NOT QNX", "synthetic": true,
		"target": {"name": "host-model", "kind": "host-model",
			"probe": {"tier": "HOST_MODEL", "reachable": true, "uname": "Linux synthetic (developer host)"}},
		"git": {"commit": "22745786069951ac8f52c60589a51365ea4c2ff4", "branch": "main", "dirty_entries": 7},
		"scenarios": [
			{"id": "safe_stop_resume", "title": "SAFE_STOP -> RESUME (model harness)", "variant": "host-model", "classification": "PASS", "limits": ["ack_observed"], "reason": ""},
			{"id": "four_zone_sorting", "title": "Four-zone sorting", "variant": "host-model", "classification": "PASS", "limits": [], "reason": ""},
		],
		"tests": [
			{"name": "safe_stop_resume/build", "type": "build", "classification": "PASS", "exit_code": 0},
			{"name": "four_zone_sorting/run_sorting", "type": "exec", "classification": "PASS", "exit_code": 0},
		],
		"measurements": [
			{"name": "host_rt_wakeup_latency", "scenario": "rt_wakeup_latency", "raw_file": "raw/rt_wakeup_latency.json",
				"raw_sha256": "ab".repeat(32), "measured_on": "HOST_MODEL", "rt_claim": false, "unit": "us",
				"stats": {"rate_hz": 1000, "samples": 1000, "latency_us": {"p99": 264.3, "max": 2439.4}},
				"caveat": "Synthetic: host function-call time, NOT QNX."},
		],
		"latency": {"qnx_latency_jitter": "NOT MEASURED — host model run: no QNX target was involved",
			"safe_stop_to_ack": "NOT MEASURED — no shipped scenario measures it"},
		"totals": {"scenarios": {"PASS": 2, "FAIL": 0, "NOT RUN": 0, "BLOCKED": 0}, "tests": {"PASS": 2, "FAIL": 0}},
		"binary_hashes": {"rt_bench": "0e7020170fb49d2a8fa74400d3738e977dd3b549f763cbb3056a1ea991d8d2b2"},
		"host_guest_hash_match": {},
	}
	_w(dir.path_join("summary.json"), JSON.stringify(s, "  "))
	# v2 events live in events/ and use event_type/t_mono_ns/clock/source.component/payload
	var ev: PackedStringArray = []
	var rows := [
		["RUN_START", "runner", {"target": "host-model"}],
		["TARGET_PROBE", "runner", {"tier": "HOST_MODEL"}],
		["SCENARIO_START", "runner", {"title": "safe", "variant": "host-model"}],
		["BUILD_START", "runner", {"compiler": "gcc", "output": "t_evidence_events"}],
		["BUILD_END", "runner", {"rc": 0, "classification": "PASS"}],
		["STEP_END", "runner", {"classification": "PASS"}],
	]
	var n := 0
	for r in rows:
		n += 1
		var d := {"schema_version": 2, "run_id": id, "seq": n, "event_type": r[0],
			"source": {"component": r[1], "tier": "HOST_MODEL"},
			"t_mono_ns": 1_000_000 * n, "clock": {"source": "CLOCK_MONOTONIC", "domain": "host"},
			"scenario": {"id": "safe_stop_resume", "step": null}, "payload": r[2]}
		ev.append(JSON.stringify(d))
	_w(dir.path_join("events/events.jsonl"), "\n".join(ev) + "\n")
	_w(dir.path_join("raw/rt_wakeup_latency.json"), JSON.stringify({"platform": "linux", "samples": 1000}))
	# manifest covering the files
	var lines: PackedStringArray = []
	_collect(dir, "", lines)
	_w(dir.path_join("SHA256SUMS.txt"), "\n".join(lines) + "\n")
	return dir

func _collect(root: String, sub: String, out: PackedStringArray) -> void:
	var d := root.path_join(sub) if not sub.is_empty() else root
	var da := DirAccess.open(d)
	for f in da.get_files():
		if f == "SHA256SUMS.txt": continue
		var rel := (sub + "/" + f) if not sub.is_empty() else f
		out.append("%s  %s" % [FileAccess.get_sha256(d.path_join(f)), rel])
	for s in da.get_directories():
		_collect(root, (sub + "/" + s) if not sub.is_empty() else s, out)

func _initialize() -> void:
	_base = ProjectSettings.globalize_path("user://pg_v2_bridge_test_%d" % Time.get_ticks_usec())
	DirAccess.make_dir_recursive_absolute(_base)
	var id := "run_20261121T115948Z_2274578_host-model"
	_mk_v2_run(id)

	# ---- index lists v2 run_* folder ---------------------------------------------
	var rows := EvidenceIndex.list_runs(_base)
	_ck(rows.size() == 1 and str(rows[0]["run_id"]) == id, "pgrt run_* v2 folder is listed")
	_ck(str(rows[0]["state"]) == "OK", "v2 run state is OK (accepted evidence)")
	_ck(str(rows[0]["tier"]) == "T0_HOST_MODEL" and str(rows[0]["tier_label"]) == "HOST MODEL", "v2 tier derived from tier field")
	_ck(str(rows[0]["result"]) == "PASS", "v2 result from totals.scenarios")
	_ck(int(rows[0]["scenario_count"]) == 2, "v2 scenario count")
	_ck(str(rows[0]["hash"]).begins_with("rt_bench:0e7020170f"), "v2 binary hash shortened")
	_ck(str(rows[0]["date"]).begins_with("2026-11-21 11:59"), "v2 run date parsed from run id")

	# ---- load_summary normalises to the display shape ----------------------------
	var sum := EvidenceIndex.load_summary(str(rows[0]["dir"]))
	_ck(str(sum.get("state", "")) == "AVAILABLE", "v2 summary loadable")
	_ck(str(sum.get("source_kind", "")) == "HOST_MODEL", "v2 source_kind is the tier")
	_ck(int(sum.get("counts", {}).get("PASS", 0)) == 2, "v2 counts mapped from totals")
	_ck((sum.get("scenarios", []) as Array).size() == 2, "v2 scenarios mapped")
	_ck(str(sum.get("hash_match", "")) == "NOT VERIFIED", "empty host<guest hash -> NOT VERIFIED")
	_ck(str(sum.get("commit", "")).begins_with("2274578606"), "v2 commit shortened")

	# ---- scenario display fields ---------------------------------------------------
	var sc0: Dictionary = (sum.get("scenarios", []) as Array)[0]
	_ck(str(sc0.get("overall", "")) == "PASS" and str(sc0.get("host_model_status", "")) == "PASS", "v2 scenario overall/host status")

	# ---- event timeline (v2 events/events.jsonl) ----------------------------------
	var ev := EvidenceIndex.load_events(str(rows[0]["dir"]))
	_ck(int(ev["total"]) == 6 and (ev["rows"] as Array).size() == 6, "v2 timeline reads events/events.jsonl (6 events)")
	_ck(float((ev["rows"] as Array)[0]["rel_ms"]) == 0.0, "v2 timeline relative time from first event")
	_ck(str((ev["rows"] as Array)[1]["event"]) == "target_probe" and str((ev["rows"] as Array)[1]["source"]) == "runner", "v2 event name/source mapped")
	_ck(str((ev["rows"] as Array)[4]["detail"]).contains("classification=PASS"), "v2 event detail includes classification")

	# ---- measurements (v2 measurements array) -------------------------------------
	var ml := "\n".join(EvidenceIndex.measurement_lines(sum))
	_ck(ml.contains("wake-up latency p99 264.3 us") and ml.contains("no real-time claim") and ml.contains("HOST_MODEL clock"), "v2 measurement rendered with context")

	# ---- files classified ----------------------------------------------------------
	var kinds := {}
	for f in EvidenceIndex.list_files(str(rows[0]["dir"])): kinds[str(f["kind"])] = true
	_ck(kinds.has("EVENT LOG") and kinds.has("SUMMARY") and kinds.has("MANIFEST") and kinds.has("RAW LOG"), "v2 files classified")

	# ---- verify routes to the v2 verifier (never "run id not accepted") ------------
	var vr := EvidenceIndex.verify(id, _base)
	_ck(str(vr.get("state", "")) != "NOT AVAILABLE" or str(vr.get("reason", "")).contains("Python"), "v2 verify is attempted (routes past the id guard)")

	# ---- BLOCKED-tier v2 bundle: explicit tier label, never a PASS result ---------
	var bid := "run_20261121T115950Z_2274578_qnx-qemu"
	_mk_blocked_run(bid)
	var brow := {}
	for r in EvidenceIndex.list_runs(_base):
		if str(r["run_id"]) == bid:
			brow = r
	_ck(not brow.is_empty() and str(brow["state"]) == "OK", "BLOCKED v2 bundle is listed")
	_ck(str(brow.get("tier", "")) == "BLOCKED" and str(brow.get("tier_label", "")) == "BLOCKED — NOT EXECUTED", "BLOCKED v2 bundle has an explicit tier label (not blank)")
	_ck(str(brow.get("result", "")).begins_with("BLOCKED") and not str(brow.get("result", "")).begins_with("PASS"), "BLOCKED v2 bundle result never reads PASS")
	_ck(str(EvidenceIndex.tier_overview(EvidenceIndex.list_runs(_base))["T2_QNX_TARGET"]["state"]) == "BLOCKED", "BLOCKED bundle does not count as QNX tier availability")
	_ck(EvidenceIndex.result_text({"PASS": 3, "BLOCKED": 1}) == "PASS · 1 BLOCKED", "partially blocked run keeps PASS · n BLOCKED")
	_ck(EvidenceIndex.result_text({"NOT RUN": 2}) == "NOT RUN · 2 NOT RUN", "nothing passed + NOT RUN reads NOT RUN")

	# ---- real pgrt bundle (end-to-end recognition against repo evidence) ------------
	var repo_ev := ProjectSettings.globalize_path("res://").path_join("../evidence").simplify_path()
	var real_rows := EvidenceIndex.list_runs(repo_ev)
	var has_host_model := false
	for r in real_rows:
		if str(r["run_id"]).ends_with("_host-model") and str(r["state"]) == "OK":
			has_host_model = true
			var rs := EvidenceIndex.load_summary(str(r["dir"]))
			_ck(str(rs.get("state", "")) == "AVAILABLE" and (rs.get("scenarios", []) as Array).size() >= 4, "real pgrt host-model bundle listed + 4 scenarios")
			var ev2 := EvidenceIndex.load_events(str(r["dir"]))
			_ck(int(ev2["total"]) > 10, "real pgrt bundle event timeline parsed")
	for r in real_rows:
		if str(r["run_id"]).ends_with("_qnx-qemu") and str(r["state"]) == "OK":
			_ck(str(r["tier_label"]) != "" and str(r["tier_label"]) != "?", "real pgrt qnx-qemu bundle shows a tier label")
			# The rule is "never read PASS unless something actually ran", NOT "must be BLOCKED".
			# A BLOCKED bundle executed nothing and must not read PASS; a QNX_TARGET bundle that
			# really ran on a verified guest MAY read PASS. Asserting the BLOCKED-ness of every
			# qnx-qemu folder was a stale assumption that broke as soon as a genuine verified run
			# existed (evidence/run_20261129T115738Z_nogit_qnx-qemu, 5/5 PASS on the guest).
			var is_blocked := str(r.get("tier", "")) == "BLOCKED"
			var reads_pass := str(r["result"]).begins_with("PASS")
			var c: Dictionary = r.get("counts", {})
			_ck(not (is_blocked and reads_pass),
				"real pgrt qnx-qemu bundle: a BLOCKED bundle (nothing executed) never reads PASS")
			# A run reads PASS only if nothing failed AND something actually passed.
			# (A run with 1 PASS and 4 FAIL must read FAIL - having PASS counts is not enough.)
			_ck(not reads_pass or (int(c.get("FAIL", 0)) == 0 and int(c.get("PASS", 0)) > 0),
				"real pgrt qnx-qemu bundle: PASS only when no FAIL and at least one PASS")
	if not has_host_model:
		_ck(false, "real pgrt host-model bundle present under ../evidence")

	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	print("EVIDENCE_BRIDGE_V2 ", "PASS" if _fails == 0 else "FAIL")
	quit(1 if _fails > 0 else 0)
