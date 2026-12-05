class_name EvidenceReader
extends RefCounted

## READ-ONLY reader for the PulseGuard test-evidence summary written by
## tool/pg_evidence_run.py (schema "pg-evidence-1").  The UI summary is NOT the
## evidence: the raw logs / events.jsonl in the evidence folder are.  This class
## only validates and condenses summary.json; it never writes, never runs
## anything and never contacts a device.

const SCHEMA := "pg-evidence-1"
const SCHEMA_V2 := 2
const STATUSES := ["PASS", "FAIL", "BLOCKED", "NOT RUN"]
const KNOWN_KINDS := {
	"HOST_MODEL_TEST": "HOST MODEL TEST (gcc + Godot headless) — not QNX, not physical PLC",
	"QNX_GUEST_TEST": "QNX GUEST TEST (isolated simulation) — not physical PLC",
	# pgrt schema v2 tiers (tool/pulseguard.py). The cockpit accepts these as first-class evidence runs.
	"HOST_MODEL": "HOST MODEL — simulation on the developer host; NOT QNX",
	"QNX_TARGET": "QNX TARGET — verified QNX 8.0 guest (isolated)",
	"REPLAY": "REPLAY — nothing was executed; re-reads an earlier bundle",
	"BLOCKED": "BLOCKED — nothing was executed (unauthorised/unreachable or toolchain issue)",
}

static func default_dir() -> String:
	var env := OS.get_environment("PG_EVIDENCE_DIR")
	if not env.is_empty():
		return env
	var root := ProjectSettings.globalize_path("res://")
	var cands := [root.path_join("../artifacts/test_evidence").simplify_path(), root.path_join("../evidence").simplify_path()]
	for c in cands:                                   # first location that really holds an evidence pointer
		if FileAccess.file_exists(str(c).path_join("LATEST.json")) or FileAccess.file_exists(str(c).path_join("LATEST_QNX_GUEST.json")):
			return str(c)
	return str(cands[0])

## Returns {state: AVAILABLE|NOT AVAILABLE|INVALID, reason, ...condensed fields}
static func load_latest(base_dir: String = "") -> Dictionary:
	var base := base_dir if not base_dir.is_empty() else default_dir()
	var ptr_path := base.path_join("LATEST.json")
	if not FileAccess.file_exists(ptr_path):
		return {"state": "NOT AVAILABLE", "reason": "no evidence run found (%s)" % ptr_path}
	var ptr: Variant = _parse(FileAccess.get_file_as_string(ptr_path))
	if not (ptr is Dictionary) or not (ptr as Dictionary).has("summary"):
		return {"state": "INVALID", "reason": "LATEST.json malformed"}
	var sum_rel := str((ptr as Dictionary)["summary"])
	if sum_rel.contains("..") or sum_rel.is_absolute_path():
		return {"state": "INVALID", "reason": "LATEST.json path not allowed"}
	return parse_summary(FileAccess.get_file_as_string(base.path_join(sum_rel)), base.path_join(sum_rel.get_base_dir()))

## Quiet JSON parse (no engine error spam on malformed input); null on failure.
static func _parse(text: String) -> Variant:
	var j := JSON.new()
	if j.parse(text) != OK:
		return null
	return j.data

## Latest QNX-guest evidence (written only by tool/pg_guest_evidence.py against an authorised isolated guest).
static func load_latest_guest(base_dir: String = "") -> Dictionary:
	var base := base_dir if not base_dir.is_empty() else default_dir()
	var ptr_path := base.path_join("LATEST_QNX_GUEST.json")
	if not FileAccess.file_exists(ptr_path):
		return {"state": "NOT AVAILABLE", "reason": "no QNX guest evidence run yet (run tool/pg_guest_evidence.py on the host)"}
	var ptr: Variant = _parse(FileAccess.get_file_as_string(ptr_path))
	if not (ptr is Dictionary) or not (ptr as Dictionary).has("summary"):
		return {"state": "INVALID", "reason": "LATEST_QNX_GUEST.json malformed"}
	var rel := str((ptr as Dictionary)["summary"])
	if rel.contains("..") or rel.is_absolute_path():
		return {"state": "INVALID", "reason": "path not allowed"}
	var e := parse_summary(FileAccess.get_file_as_string(base.path_join(rel)), base.path_join(rel.get_base_dir()))
	if str(e.get("state", "")) == "AVAILABLE" and str(e.get("source_kind", "")) != "QNX_GUEST_TEST":
		return {"state": "INVALID", "reason": "not a QNX guest summary"}
	return e

static func guest_line(e: Dictionary) -> String:
	if str(e.get("state", "")) != "AVAILABLE":
		return "QNX GUEST EVIDENCE: %s — %s" % [str(e.get("state", "NOT AVAILABLE")), str(e.get("reason", ""))]
	var c: Dictionary = e["counts"]
	return "QNX GUEST EVIDENCE %s · PASS %d / FAIL %d / BLOCKED %d · host==guest hash: %s" % [str(e["run_id"]), int(c.get("PASS", 0)), int(c.get("FAIL", 0)), int(c.get("BLOCKED", 0)), str(e.get("hash_match", "NOT VERIFIED"))]

## Bridge: normalise a pgrt schema-v2 summary (tool/pulseguard.py / pgrt) into the same
## pg-evidence-1 display shape the cockpit already presents, carrying the v2 detail through so
## the UI can show measurements and hashes. It never invents data: everything is read from the
## summary exactly as the runner wrote it.
static func normalize_v2(s: Dictionary) -> Dictionary:
	var tier := str(s.get("tier", ""))
	var label := str(KNOWN_KINDS.get(tier, "PULSEGUARD RT RUN"))
	var sc: Array = s.get("scenarios", []) if s.get("scenarios", null) is Array else []
	var out_scen: Array = []
	for m in sc:
		var md: Dictionary = m
		var cls := str(md.get("classification", "?"))
		var variant := str(md.get("variant", ""))
		out_scen.append({
			"id": str(md.get("id", "?")), "title": str(md.get("title", "")),
			"overall": cls,
			"host_model_status": cls if variant == "host-model" else "—",
			"qnx_guest_status": cls if variant == "qnx" else "—",
		})
	var tl: Dictionary = s.get("totals", {}) if s.get("totals", null) is Dictionary else {}
	var sel: Dictionary = tl.get("scenarios", {}) if tl.get("scenarios", null) is Dictionary else {}
	var counts := {"PASS": int(sel.get("PASS", 0)), "FAIL": int(sel.get("FAIL", 0)),
		"BLOCKED": int(sel.get("BLOCKED", 0)), "NOT RUN": int(sel.get("NOT RUN", 0))}
	var tmap := {}
	var tests: Array = s.get("tests", []) if s.get("tests", null) is Array else []
	for t in tests:
		if t is Dictionary:
			tmap[str((t as Dictionary).get("name", "?"))] = {"status": str((t as Dictionary).get("classification", "?"))}
	var bh: Dictionary = s.get("binary_hashes", {}) if s.get("binary_hashes", null) is Dictionary else {}
	var hashes: Array = []
	for k in bh.keys():
		var h := str(bh[k])
		if h.length() == 64:
			hashes.append("%s:%s…" % [str(k), h.substr(0, 12)])
	var git: Dictionary = s.get("git", {}) if s.get("git", null) is Dictionary else {}
	var lat: Dictionary = s.get("latency", {}) if s.get("latency", null) is Dictionary else {}
	var hm: Dictionary = s.get("host_guest_hash_match", {}) if s.get("host_guest_hash_match", null) is Dictionary else {}
	var hm_str := "NOT VERIFIED"
	if not hm.is_empty():
		var vals: Array = []
		for k in hm.keys():
			vals.append(str(hm[k]))
		hm_str = "MATCH" if vals.all(func(v: String) -> bool: return v == "MATCH") else ", ".join(vals)
	var jitter := str(lat.get("qnx_latency_jitter", "NOT MEASURED"))
	return {
		"state": "AVAILABLE", "run_id": str(s.get("run_id", "?")), "source_kind": tier, "source_text": label,
		"counts": counts, "scenarios": out_scen, "notes": [],
		"commit": str(git.get("commit", "?")).substr(0, 10), "dirty": int(git.get("dirty_entries", -1)),
		"hash_short": hashes, "latency": jitter, "jitter": jitter,
		"hash_match": hm_str, "tests": tmap, "folder": str(s.get("_folder", "")), "reason": "",
		"_v2": true, "measurements": s.get("measurements", []), "binary_hashes": bh,
		"git": git, "target": s.get("target", {}), "host_guest_binary_hash_match": hm_str,
		"command_ack_latency": str(lat.get("safe_stop_to_ack", "NOT MEASURED")),
		"heartbeat_jitter": jitter, "git_dirty_entries": int(git.get("dirty_entries", -1)),
	}

static func parse_summary(text: String, run_dir: String = "") -> Dictionary:
	var d: Variant = _parse(text)
	if not (d is Dictionary):
		return {"state": "INVALID", "reason": "summary.json unreadable"}
	var s: Dictionary = d
	if int(s.get("schema_version", 0)) == SCHEMA_V2:
		s["_folder"] = run_dir
		return normalize_v2(s)
	if str(s.get("schema", "")) != SCHEMA:
		return {"state": "INVALID", "reason": "unknown schema: " + str(s.get("schema", "<none>"))}
	var kind := str(s.get("source_kind", ""))
	if not KNOWN_KINDS.has(kind):
		return {"state": "INVALID", "reason": "unknown source_kind: " + kind}
	var tests: Dictionary = s.get("tests", {}) if s.get("tests", null) is Dictionary else {}
	for tid in tests.keys():
		if not STATUSES.has(str((tests[tid] as Dictionary).get("status", ""))):
			return {"state": "INVALID", "reason": "illegal status in test " + str(tid)}
	var scen: Array = s.get("scenarios", []) if s.get("scenarios", null) is Array else []
	var counts: Dictionary = s.get("counts", {}) if s.get("counts", null) is Dictionary else {}
	var hashes: Array = []
	for tid in tests.keys():
		var h := str((tests[tid] as Dictionary).get("binary_sha256", ""))
		if h.length() == 64:
			hashes.append("%s:%s…" % [tid, h.substr(0, 12)])
	var lat := str(s.get("command_ack_latency", "NOT MEASURED"))
	return {
		"state": "AVAILABLE", "run_id": str(s.get("run_id", "?")), "source_kind": kind,
		"source_text": KNOWN_KINDS[kind], "counts": counts, "scenarios": scen, "notes": s.get("scenario_notes", []) if s.get("scenario_notes", null) is Array else [],
		"commit": str((s.get("git", {}) as Dictionary).get("commit", "?")).substr(0, 10),
		"dirty": int(s.get("git_dirty_entries", -1)), "hash_short": hashes,
		"latency": lat if lat == "NOT MEASURED" else "see raw", "jitter": str(s.get("heartbeat_jitter", "NOT MEASURED")),
		"hash_match": str(s.get("host_guest_binary_hash_match", "NOT VERIFIED")), "tests": tests,
		"folder": run_dir, "reason": "",
	}

static func one_line(e: Dictionary) -> String:
	if str(e.get("state", "")) != "AVAILABLE":
		return "TEST EVIDENCE: %s — %s" % [str(e.get("state", "NOT AVAILABLE")), str(e.get("reason", ""))]
	var c: Dictionary = e["counts"]
	return "TEST EVIDENCE %s · %s · PASS %d / FAIL %d / BLOCKED %d / NOT RUN %d · latency %s" % [
		str(e["run_id"]), "HOST MODEL TEST", int(c.get("PASS", 0)), int(c.get("FAIL", 0)),
		int(c.get("BLOCKED", 0)), int(c.get("NOT RUN", 0)), str(e["latency"])]
