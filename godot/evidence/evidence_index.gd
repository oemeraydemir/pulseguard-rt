class_name EvidenceIndex
extends RefCounted

## READ-ONLY index over the PulseGuard evidence folders (artifacts/test_evidence/PGEV_*).
## Lists runs, loads summaries / event timelines / file inventories, and can call the
## fixed verify command.  It never writes, never runs a test, never contacts a target and
## never invents a run, a measurement, an ACK or a hardware link: whatever a folder does not
## contain is reported as NOT AVAILABLE / NOT MEASURED / NOT OBSERVED / BLOCKED.

const RUN_RE := "^(PGEV_|run_)[A-Za-z0-9_-]+$"  # legacy PGEV_* AND pgrt run_* v2 folders (host-model/qnx-qemu) listed/verified
const TIERS := {
	"T0_HOST_MODEL": "HOST MODEL",
	"T1_FIXTURE_REPLAY": "FIXTURE / REPLAY",
	"T2_QNX_TARGET": "QNX TARGET",
	"T3_PHYSICAL": "PHYSICAL HARDWARE",
}
## A pgrt v2 bundle whose tier is BLOCKED (e.g. qnx-qemu with authorized_isolated=false) executed nothing.
## It is NOT one of the four evidence tiers above (so it never counts as T0/T2 availability) but it must
## still be listed with an explicit label instead of a blank tier column.
const BLOCKED_TIER := "BLOCKED"
const BLOCKED_TIER_LABEL := "BLOCKED — NOT EXECUTED"
const MAX_EVENTS := 5000

static func tier_label(tier: String) -> String:
	if tier == BLOCKED_TIER:
		return BLOCKED_TIER_LABEL
	return str(TIERS.get(tier, "?"))

static func base_dir() -> String:
	return EvidenceReader.default_dir()

## JSON numbers arrive as floats; show whole numbers as integers (exit_code=0, not 0.0).
static func fmt(v: Variant) -> String:
	if v is float and is_equal_approx(v, round(v)):
		return str(int(v))
	return str(v)

static func _is_run_dir_name(n: String) -> bool:
	var re := RegEx.new()
	re.compile(RUN_RE)
	return re.search(n) != null

static func _json(path: String) -> Variant:
	if not FileAccess.file_exists(path):
		return null
	var j := JSON.new()
	if j.parse(FileAccess.get_file_as_string(path)) != OK:
		return null
	return j.data

## Sortable timestamp key "YYYYMMDDTHHMMSS" (so PGEV_QNXG_* and PGEV_* runs interleave by time, not by name).
static func stamp_of(run_id: String) -> String:
	var re := RegEx.new()
	re.compile("(\\d{8}T\\d{6})Z")
	var m := re.search(run_id)
	return m.get_string(1) if m != null else ""

## "PGEV_20261119T211335Z_dbd035" / "PGEV_QNXG_20261119T..." -> "2026-11-19 21:13 UTC"
static func date_of(run_id: String) -> String:
	var re := RegEx.new()
	re.compile("(\\d{4})(\\d{2})(\\d{2})T(\\d{2})(\\d{2})(\\d{2})Z")
	var m := re.search(run_id)
	if m == null:
		return "unknown"
	return "%s-%s-%s %s:%s UTC" % [m.get_string(1), m.get_string(2), m.get_string(3), m.get_string(4), m.get_string(5)]

static func tier_of(summary: Dictionary) -> String:
	var t: Variant = summary.get("target", null)
	if t is Dictionary and TIERS.has(str((t as Dictionary).get("tier", ""))):
		return str((t as Dictionary)["tier"])
	match str(summary.get("source_kind", "")):
		"HOST_MODEL_TEST", "HOST_MODEL": return "T0_HOST_MODEL"
		"QNX_GUEST_TEST", "QNX_TARGET": return "T2_QNX_TARGET"
		"REPLAY": return "T1_FIXTURE_REPLAY"
		"BLOCKED": return BLOCKED_TIER
	return ""

static func result_text(counts: Dictionary) -> String:
	var f := int(counts.get("FAIL", 0))
	var b := int(counts.get("BLOCKED", 0))
	var n := int(counts.get("NOT RUN", 0))
	var p := int(counts.get("PASS", 0))
	var base := "FAIL" if f > 0 else "PASS"
	if f == 0 and p == 0 and (b > 0 or n > 0):
		base = "BLOCKED" if b > 0 else "NOT RUN"   # nothing passed: never show PASS for a run that executed nothing
	var parts: PackedStringArray = []
	if b > 0: parts.append("%d BLOCKED" % b)
	if n > 0: parts.append("%d NOT RUN" % n)
	if f > 0: parts.append("%d FAIL" % f)
	return base if parts.is_empty() else "%s · %s" % [base, ", ".join(parts)]

static func hash_short(summary: Dictionary) -> String:
	var tests: Dictionary = summary.get("tests", {}) if summary.get("tests", null) is Dictionary else {}
	var first := ""
	var n := 0
	for tid in tests.keys():
		var h := str((tests[tid] as Dictionary).get("binary_sha256", ""))
		if h.length() == 64:
			n += 1
			if first.is_empty():
				first = "%s…" % h.substr(0, 10)
	if n == 0:
		return "none recorded"
	return first if n == 1 else "%s (+%d)" % [first, n - 1]

## Rows for every run folder. Invalid / unknown folders are listed as INVALID with the reason (not hidden).
static func list_runs(base: String = "") -> Array:
	var b := base if not base.is_empty() else base_dir()
	var rows: Array = []
	var da := DirAccess.open(b)
	if da == null:
		return rows
	for n in da.get_directories():
		if not _is_run_dir_name(n):
			continue
		var dir := b.path_join(n)
		var row := {"run_id": n, "dir": dir, "date": date_of(n), "state": "OK", "reason": "", "tier": "", "tier_label": "?",
			"source_kind": "?", "result": "?", "counts": {}, "scenario_count": 0, "hash": "?", "has_manifest": FileAccess.file_exists(dir.path_join("SHA256SUMS.txt"))}
		var s: Variant = _json(dir.path_join("summary.json"))
		if not (s is Dictionary):
			row["state"] = "INVALID"; row["reason"] = "summary.json missing or unreadable"
		else:
			var sd: Dictionary = s
			if int(sd.get("schema_version", 0)) == EvidenceReader.SCHEMA_V2:
				var nv := EvidenceReader.normalize_v2(sd)
				row["state"] = "OK"
				row["source_kind"] = str(nv["source_kind"])
				var tier := tier_of(nv)
				row["tier"] = tier
				row["tier_label"] = tier_label(tier)
				row["counts"] = nv["counts"]
				row["result"] = result_text(row["counts"])
				row["scenario_count"] = (nv["scenarios"] as Array).size()
				var hs: Array = nv["hash_short"]
				row["hash"] = str(hs[0]) if hs.size() > 0 else "none recorded"
			else:
				var kind := str(sd.get("source_kind", ""))
				if str(sd.get("schema", "")) != EvidenceReader.SCHEMA:
					row["state"] = "INVALID"; row["reason"] = "unknown schema"
				elif not EvidenceReader.KNOWN_KINDS.has(kind):
					row["state"] = "INVALID"; row["reason"] = "kind %s is not accepted evidence (e.g. mock / self-test)" % kind
				row["source_kind"] = kind
				var tier := tier_of(sd)
				row["tier"] = tier
				row["tier_label"] = tier_label(tier)
				row["counts"] = sd.get("counts", {}) if sd.get("counts", null) is Dictionary else {}
				row["result"] = result_text(row["counts"]) if row["state"] == "OK" else "INVALID"
				var sc: Variant = sd.get("scenarios", [])
				row["scenario_count"] = int(sd.get("scenario_count", (sc as Array).size() if sc is Array else 0))
				row["hash"] = hash_short(sd)
		rows.append(row)
	rows.sort_custom(func(a: Dictionary, c: Dictionary) -> bool:
		var ka := stamp_of(str(a["run_id"]))
		var kc := stamp_of(str(c["run_id"]))
		return ka > kc if ka != kc else str(a["run_id"]) > str(c["run_id"]))
	return rows

static func load_summary(run_dir: String) -> Dictionary:
	var s: Variant = _json(run_dir.path_join("summary.json"))
	if not (s is Dictionary):
		return {}
	var sd: Dictionary = s
	if int(sd.get("schema_version", 0)) == EvidenceReader.SCHEMA_V2:
		sd["_folder"] = run_dir
		return EvidenceReader.normalize_v2(sd)
	return sd

## Per-tier availability. Only what the folders prove: no run -> NO RUN; T3 is never available here.
static func tier_overview(rows: Array) -> Dictionary:
	var out := {
		"T0_HOST_MODEL": {"state": "NO RUN", "detail": "no host evidence run found"},
		"T1_FIXTURE_REPLAY": {"state": "REPLAY DATA ONLY", "detail": "labelled FIXTURE / REPLAY in the UI; never an evidence run, never LIVE"},
		"T2_QNX_TARGET": {"state": "BLOCKED", "detail": "no QNX-guest evidence run exists (target UNAVAILABLE from this data)"},
		"T3_PHYSICAL": {"state": "BLOCKED", "detail": "no hardware, protocol or I/O map: physical integration is not configured"},
	}
	if not FileAccess.file_exists("res://fixtures/pipeline_fixture.jsonl"):
		out["T1_FIXTURE_REPLAY"] = {"state": "NOT AVAILABLE", "detail": "fixture file not present"}
	for r in rows:
		if str(r["state"]) != "OK":
			continue
		var t := str(r["tier"])
		if (t == "T0_HOST_MODEL" or t == "T2_QNX_TARGET") and str((out[t] as Dictionary)["state"]) in ["NO RUN", "BLOCKED"]:
			out[t] = {"state": str(r["result"]), "detail": "latest: %s (%s)" % [str(r["run_id"]), str(r["date"])]}
	return out

## Event timeline (events.jsonl): rows {seq, rel_ms, event, source, detail}. rel_ms = (mono_ns - first mono_ns) in ms.
static func load_events(run_dir: String, max_rows: int = MAX_EVENTS) -> Dictionary:
	var p := run_dir.path_join("events/events.jsonl")   # pgrt schema v2 bundles keep events in events/
	if not FileAccess.file_exists(p):
		p = run_dir.path_join("events.jsonl")           # legacy pg-evidence-1 at bundle root
	if not FileAccess.file_exists(p):
		return {"state": "NOT AVAILABLE", "rows": [], "total": 0, "truncated": false}
	var rows: Array = []
	var firsts := {}          # first timestamp PER clock domain: host/target/hv_host/guest clocks are never mixed
	var total := 0
	for line in FileAccess.get_file_as_string(p).split("\n", false):
		var j := JSON.new()
		if j.parse(line) != OK or not (j.data is Dictionary):
			continue
		total += 1
		if rows.size() >= max_rows:
			continue
		var e: Dictionary = j.data
		var is_v2 := e.has("event_type")
		var raw_t: Variant = e.get("t_mono_ns", e.get("mono_ns", 0))
		var has_t := raw_t != null            # null = target clock helper failed; never coerced to 0 or a host time
		var mono := int(raw_t) if has_t else -1
		var dkey := "legacy"
		var clk_v: Variant = e.get("clock", null)
		if clk_v is Dictionary:
			dkey = str((clk_v as Dictionary).get("domain", "?"))
			if (clk_v as Dictionary).has("vm_id"):
				dkey += "/" + str((clk_v as Dictionary)["vm_id"])
		if has_t and not firsts.has(dkey):
			firsts[dkey] = mono
		var name := str(e.get("event_type", e.get("event", "?")))
		var src := ""
		var srcobj: Variant = e.get("source", null)
		if srcobj is Dictionary:
			src = str((srcobj as Dictionary).get("component", str(srcobj.get("tier", "?"))))
		else:
			src = str(e.get("source", "?"))
		var detail := ""
		var payload: Variant = e.get("payload", null)
		var scan: Dictionary = payload if payload is Dictionary else e
		for k in ["what", "status", "exit_code", "result", "text", "command", "reason", "counts", "classification", "compiler", "rc", "sources", "output", "platform", "grade", "files_checked", "process", "pid", "guest_seq", "state", "vm_id", "layer", "complete", "origin", "rule_id", "kind", "confidence", "title", "observation", "sorting_step", "package_id", "package_destination", "simulated"]:
			if scan.has(k):
				detail += "%s=%s " % [k, fmt(scan[k]).substr(0, 90)]
		rows.append({"seq": int(e.get("seq", 0)),
			"rel_ms": (float(mono - int(firsts[dkey])) / 1.0e6) if has_t else -1.0,
			"clock_available": has_t, "clock_domain": dkey, "event": name.to_lower(),
			"source": src, "detail": detail.strip_edges()})
	return {"state": "OK", "rows": rows, "total": total, "truncated": total > rows.size()}

## Raw schema-v2 events of one run (no row formatting): {"state": "OK"|"MISSING", "events": Array[Dictionary],
## "malformed": int}.  Lines that are not JSON objects are COUNTED, never repaired or guessed.
static func load_raw_events(run_dir: String) -> Dictionary:
	var p := run_dir.path_join("events").path_join("events.jsonl")
	if not FileAccess.file_exists(p):
		return {"state": "MISSING", "events": [], "malformed": 0}
	var f := FileAccess.open(p, FileAccess.READ)
	if f == null:
		return {"state": "MISSING", "events": [], "malformed": 0}
	var evs: Array = []
	var bad := 0
	while not f.eof_reached():
		var ln := f.get_line()
		if ln.strip_edges().is_empty():
			continue
		var d = JSON.parse_string(ln)
		if typeof(d) == TYPE_DICTIONARY:
			evs.append(d)
		else:
			bad += 1
	return {"state": "OK", "events": evs, "malformed": bad}

## Recorded SIMULATED plant/sorting state of a bundle (SIM_OBSERVATION events).  Strict: only events of THIS run that
## declare simulated=true and physical=false are used; others are counted as rejected.  Returns "" when the bundle
## has none.  Everything here is reported by the telemetry bridge and recorded: not live, not physical, not verified.
static func sim_state_text(run_dir: String, run_id: String) -> String:
	var raw := load_raw_events(run_dir)
	var last: Dictionary = {}
	var n := 0
	var bad := 0
	var regress := 0
	for e in (raw["events"] as Array):
		if typeof(e) != TYPE_DICTIONARY or str((e as Dictionary).get("event_type", "")) != "SIM_OBSERVATION":
			continue
		var pl = e.get("payload", {})
		if str(e.get("run_id", "")) != run_id or typeof(pl) != TYPE_DICTIONARY or pl.get("simulated", false) != true or pl.get("physical", true) != false:
			bad += 1
			continue
		n += 1
		last = e
		if pl.has("counter_regression"):
			regress += 1
	if n == 0 and bad == 0:
		return ""
	var L: PackedStringArray = []
	L.append("SIMULATED PLANT STATE (recorded; reported by telemetry_bridge; NOT physical, NOT verified, not live): %d observation(s)" % n)
	if not last.is_empty():
		var p: Dictionary = last["payload"]
		L.append("  last (event seq %s): step %s · package %s (%s, %s g) → %s · PLC state %s · cycles %s" % [str(last.get("seq", "?")), str(p.get("sorting_step")), str(p.get("package_id")), str(p.get("package_color")), str(p.get("package_weight_g")), str(p.get("package_destination")), str(p.get("plc_state")), str(p.get("completed_cycles"))])
		var cn = p.get("counters", {})
		if typeof(cn) == TYPE_DICTIONARY and not (cn as Dictionary).is_empty():
			var parts: Array = []
			for k in (cn as Dictionary).keys():
				parts.append("%s=%s" % [str(k), str(cn[k])])
			L.append("  counters: " + ", ".join(PackedStringArray(parts)))
		L.append("  telemetry source label: %s · stale reported: %s" % [str(p.get("source_label")), str(p.get("stale_reported"))])
	if regress > 0:
		L.append("  %d observation(s) flagged counter_regression (reported anomaly; values NOT corrected)" % regress)
	if bad > 0:
		L.append("  %d SIM_OBSERVATION event(s) REJECTED (other run, or not declared simulated/non-physical)" % bad)
	L.append("  Physical hardware feedback: NOT_CONNECTED; no physical-fidelity score exists.")
	return "\n".join(L)

## pgrt's own incident JSON as a Dictionary ({} when it cannot be produced).  Used by the four-arm replay and views; all
## interpretation stays in tool/pgrt/incident.py (this only runs it and parses the result).
static func incident_dict(run_dir: String) -> Dictionary:
	var script := ProjectSettings.globalize_path("res://").path_join("../tool/pulseguard.py").simplify_path()
	if not FileAccess.file_exists(script):
		return {}
	for c in [["python3"], ["python"], ["py", "-3"]]:
		var args: PackedStringArray = []
		for i in range(1, (c as Array).size()):
			args.append(str(c[i]))
		args.append(script); args.append("incident"); args.append(run_dir); args.append("--json")
		var out: Array = []
		if OS.execute(str(c[0]), args, out, true) == -1:
			continue
		var txt := str(out[0]) if out.size() > 0 else ""
		var i0 := txt.find("{")
		var j := JSON.new()
		if i0 >= 0 and j.parse(txt.substr(i0)) == OK and j.data is Dictionary:
			return j.data
		return {}
	return {}

## True when the bundle's events.jsonl holds at least one event of this type (cheap presence check for view gating).
static func has_event_type(run_dir: String, event_type: String) -> bool:
	var raw := load_raw_events(run_dir)
	for e in (raw.get("events", []) as Array):
		if typeof(e) == TYPE_DICTIONARY and str((e as Dictionary).get("event_type", "")) == event_type:
			return true
	return false

## Command-confirmation ledger of a bundle.  The INTERPRETATION lives only in tool/pgrt/incident.py (one authoritative
## implementation, run via `pulseguard.py incident --json`); this function merely PRESENTS its result.  Returns "" if it cannot
## be produced (no Python / not found), never a guessed ledger.
static func incident_text(run_dir: String) -> String:
	var script := ProjectSettings.globalize_path("res://").path_join("../tool/pulseguard.py").simplify_path()
	if not FileAccess.file_exists(script):
		return ""
	for c in [["python3"], ["python"], ["py", "-3"]]:
		var args: PackedStringArray = []
		for i in range(1, (c as Array).size()):
			args.append(str(c[i]))
		args.append(script); args.append("incident"); args.append(run_dir); args.append("--json")
		var out: Array = []
		var code := OS.execute(str(c[0]), args, out, true)
		if code == -1:
			continue
		var txt := str(out[0]) if out.size() > 0 else ""
		var i0 := txt.find("{")
		var j := JSON.new()
		if i0 < 0 or j.parse(txt.substr(i0)) != OK or not (j.data is Dictionary):
			return "COMMAND CONFIRMATION LEDGER: unavailable (incident view produced no readable result)"
		var d: Dictionary = j.data
		var L: PackedStringArray = []
		L.append("INCIDENT VIEW (recorded by the processes about themselves; interpreted by pgrt, not by this view) — requested / observed / unknown")
		var segs: Dictionary = d.get("segments", {})
		for kind in ["manager", "controller"]:
			for g in segs.get(kind, []):
				L.append("  %s session %s: %s events, event seq %s..%s · clock %s (times are only compared inside one session/clock)" % [kind, str(g.get("session")), str(g.get("events")), str(g.get("first_event_seq")), str(g.get("last_event_seq")), str(g.get("clock"))])
		for r in d.get("ledger", []):
			var refs: Array = []
			for x in r.get("refs", []):
				refs.append(str((x as Dictionary).get("seq", "?")))
			var el := ""
			if r.get("elapsed_ms", null) != null:
				el = " · %s ms (same clock)" % str(r["elapsed_ms"])
			L.append("  %s seq %s [%s]%s (event refs %s)" % [str(r.get("command", "?")), str(r.get("cmd_seq", "?")), str(r.get("level", "?")), el, ", ".join(PackedStringArray(refs))])
			var rq = r.get("requested", null)
			if rq is Dictionary:
				L.append("      requested: %s by %s (ack timeout %s ms)" % [str(rq.get("command")), str(rq.get("manager_session")), str(rq.get("ack_timeout_ms"))])
			for k in ["notes", "rejected_acks", "adapter_events", "unknown"]:
				var items: Array = r.get(k, [])
				if not items.is_empty():
					var strs: Array = []
					for it in items:
						strs.append(str(it))
					L.append("      %s: %s" % [k.replace("_", " "), "; ".join(PackedStringArray(strs))])
			L.append("      independent confirmation: " + str(r.get("independent_confirmation", "NOT AVAILABLE")))
		var prot: Array = d.get("protection", [])
		if not prot.is_empty():
			var ps: Array = []
			for f in prot:
				ps.append("%s%s" % [str(f.get("what")), (" #" + str(f["fault_seq"])) if f.get("fault_seq", null) != null else ""])
			L.append("  protection events (manager): " + ", ".join(PackedStringArray(ps)))
		var cev: Array = d.get("controller", [])
		if not cev.is_empty():
			var cs: Array = []
			for f in cev:
				cs.append("%s%s" % [str(f.get("what")), (" #" + str(f["fault_seq"])) if f.get("fault_seq", null) != null else ""])
			L.append("  controller events (local latch/heartbeat; NOT assumed in sync with the manager): " + ", ".join(PackedStringArray(cs)))
		var ad: Dictionary = d.get("adapter", {})
		if int(ad.get("health_records", 0)) > 0 or not (ad.get("events", []) as Array).is_empty():
			L.append("  PLC adapter: provenance %s · %s health record(s) · %s fail-closed event(s) — %s" % [str(ad.get("provenance")), str(ad.get("health_records")), str((ad.get("events", []) as Array).size()), str(ad.get("meaning"))])
		var tel: Dictionary = d.get("telemetry", {})
		if int(tel.get("receipts", 0)) > 0 or not (tel.get("link_state_counts", {}) as Dictionary).is_empty():
			L.append("  telemetry: %s receipt(s) · bridge sessions %s · link states %s · poll gaps %s · anomalies %s · capture dropped %s" % [str(tel.get("receipts")), str(tel.get("bridge_sessions")), str(tel.get("link_state_counts")), str(tel.get("poll_seq_gaps_reported")), str(tel.get("poll_seq_anomalies")), str(tel.get("capture_dropped"))])
		var so: Dictionary = d.get("sorting", {})
		if int(so.get("observations", 0)) > 0:
			var seq_names: Array = []
			for st in so.get("distinct_step_sequence_observed", []):
				seq_names.append(str((st as Dictionary).get("step")))
			L.append("  sorting (SIMULATED, reported): %s observation(s); step sequence %s" % [str(so.get("observations")), " > ".join(PackedStringArray(seq_names.slice(0, 24)))])
		# --- four_arm_cell (d13-four-arm/2): each arm/zone independently, exactly as pgrt returned it ---
		var fc: Dictionary = d.get("four_arm_cell", {})
		if not fc.is_empty():
			var ec: Dictionary = fc.get("evidence_class", {})
			L.append("  FOUR-ARM CELL state=%s · %s record(s) · SIMULATED plant (not physical) · %s · integrity %s · grade %s" % [str(fc.get("state")), str(fc.get("records")), str(ec.get("currency", "")), str(ec.get("integrity")), str(ec.get("grade"))])
			for a in fc.get("arms", []):
				var ad4: Dictionary = a
				var lo4: Dictionary = ad4.get("last_observed", {}) if ad4.get("last_observed", null) is Dictionary else {}
				L.append("      %-6s arm %s · %-22s step %s · AMR %s · lane %s · cargo %s · hand %s · delivered %s · %s transition(s)%s" % [str(ad4.get("zone")), str(ad4.get("arm")), str(ad4.get("state")), str(lo4.get("step", "NOT_RECORDED")), str(lo4.get("amr_state", "NOT_RECORDED")), str(lo4.get("lane_len", "-")), str(lo4.get("amr_cargo", "-")), str(lo4.get("hand_package_id", "-")), str(lo4.get("delivered", "-")), str((ad4.get("transitions", []) as Array).size()), " · last-known only (superseded by a later non-observed record)" if ad4.has("superseded_by_latest_record") else ""])
			for dc in fc.get("discontinuities", []):
				L.append("      DISCONTINUITY (%s): %s — %s" % [str((dc as Dictionary).get("layer")), str((dc as Dictionary).get("kind")), str((dc as Dictionary).get("meaning", (dc as Dictionary).get("detail", "")))])
			var cr: Array = fc.get("correlation", [])
			if not cr.is_empty():
				L.append("      correlation with manager/controller/adapter events (same-clock ordering only; correlation is not causation): %d row(s)" % cr.size())
				for row in cr.slice(0, 8):
					var rd: Dictionary = row
					L.append("        %s %s%s · %s" % [str(rd.get("event")), str(rd.get("what")), (" seq " + str(rd["cmd_seq"])) if rd.get("cmd_seq", null) != null else "", str(rd.get("basis"))])
			var lcc: Dictionary = (fc.get("latest", {}) as Dictionary).get("legacy_consistency", {}) if fc.get("latest", null) is Dictionary else {}
			if not lcc.is_empty():
				L.append("      scalar-vs-arm check (inside ONE snapshot revision only; different revisions are never compared): %s — %s · counts %s" % [str(lcc.get("status")), str(lcc.get("reason")), str(fc.get("legacy_consistency_counts", {}))])
			var rpl4: Dictionary = d.get("replay", {}) if d.get("replay", null) is Dictionary else {}
			if not rpl4.is_empty():
				L.append("      replay: %s frame(s) · %s segment(s) · %s incident anchor(s) (open the Four-arm replay tab / 3D twin; the affected arm is NOT asserted)" % [str((rpl4.get("frames", []) as Array).size()), str(rpl4.get("segments", "?")), str((rpl4.get("incident_anchors", []) as Array).size())])
			var inv: Dictionary = (d.get("investigation", {}) as Dictionary).get("9_four_arm", {})
			if not inv.is_empty():
				L.append("      investigation: moved first → %s · continuity → %s" % [str(inv.get("q_which_arm_moved_first")), str(inv.get("q_continuity"))])
		# --- recovery / PLC interface / replay: rendered exactly as pgrt returned them (no re-interpretation here) ---
		var pl4: Dictionary = d.get("plant", {})
		if not pl4.is_empty():
			L.append("  FOUR-ARM CELL (SIMULATED plant): %s observation(s) · steps %s · destinations %s · per-zone state %s · arm position %s · arm motion %s" % [str(pl4.get("observations")), str(pl4.get("distinct_steps_reported")), str(pl4.get("destinations_reported")), str(pl4.get("per_zone_state")), str(pl4.get("per_arm_position")), str(pl4.get("arm_motion"))])
			L.append("      " + str(pl4.get("plant_state_at_fault", "")))
		var rec4: Dictionary = d.get("recovery", {})
		if not rec4.is_empty():
			L.append("  RECOVERY (separate recorded facts; not a statement that the machine is safe to run):")
			for st in rec4.get("stages", []):
				L.append("      %-30s %s (%s)" % [str((st as Dictionary).get("stage")), str((st as Dictionary).get("status")), str((st as Dictionary).get("count", 0))])
			var miss4: Array = rec4.get("missing_for_end_to_end_chain", [])
			if not miss4.is_empty():
				var ms4: Array = []
				for m in miss4:
					ms4.append(str(m))
				L.append("      chain NOT fully recorded; missing: " + ", ".join(PackedStringArray(ms4)))
		var pif: Dictionary = d.get("plc_interface", {})
		if not pif.is_empty():
			L.append("  PLC INTERFACE stages (provenance %s):" % str(pif.get("adapter_provenance_recorded")))
			for st in pif.get("stages", []):
				L.append("      %-38s %s" % [str((st as Dictionary).get("stage")), str((st as Dictionary).get("status"))])
			L.append("      physical adapter: " + str(pif.get("physical_adapter")))
			L.append("      physical hardware evidence: " + str(pif.get("physical_hardware_evidence")))
		var rpl: Dictionary = d.get("replay", {})
		if not rpl.is_empty():
			L.append("  REPLAY: %s frame(s)%s · %s · %s" % [str((rpl.get("frames", []) as Array).size()), " (TRUNCATED)" if bool(rpl.get("truncated", false)) else "", str(rpl.get("order_basis")), str(rpl.get("meaning"))])
		var advy: Dictionary = d.get("advisory", {})
		for f in advy.get("findings", []):
			L.append("  advisory [%s · confidence %s · NOT VERIFIED · authority NONE] %s" % [str(f.get("kind")), str(f.get("confidence")), str(f.get("title"))])
		L.append("  UNKNOWN / MISSING:")
		for n in d.get("unknown_missing", []):
			L.append("   - " + str(n))
		if (d.get("unknown_missing", []) as Array).is_empty():
			L.append("   - (nothing flagged — absence of flags is not proof of completeness)")
		L.append("  CONFIRMED_SIM = the SIMULATED actuator reported stopped; RECEIVED/RECEIPT_ONLY are receipts; UNKNOWN stays UNKNOWN even if a late ACK arrived.")
		L.append("  NOT ESTABLISHED:")
		for n in d.get("not_established", []):
			L.append("   - " + str(n))
		return "\n".join(L)
	return ""

## PLC adapter health of a bundle (PLC_ADAPTER_HEALTH / PLC_ADAPTER_EVENT).  Strict: only events of THIS run with a valid
## provenance (SIMULATED or PHYSICAL).  A SIMULATED adapter is displayed as simulated: never physical PLC communication, never
## physical zero-motion verification.  Returns "" when the bundle has none.
static func plc_adapter_text(run_dir: String, run_id: String) -> String:
	var raw := load_raw_events(run_dir)
	var last: Dictionary = {}
	var nh := 0
	var whats := {}
	var bad := 0
	var provs := {}
	for e in (raw["events"] as Array):
		if typeof(e) != TYPE_DICTIONARY:
			continue
		var et := str((e as Dictionary).get("event_type", ""))
		if et != "PLC_ADAPTER_HEALTH" and et != "PLC_ADAPTER_EVENT":
			continue
		var pl = e.get("payload", {})
		if str(e.get("run_id", "")) != run_id or typeof(pl) != TYPE_DICTIONARY or not (str(pl.get("provenance", "")) in ["SIMULATED", "PHYSICAL"]):
			bad += 1
			continue
		provs[str(pl["provenance"])] = true
		if et == "PLC_ADAPTER_HEALTH":
			nh += 1
			last = e
		else:
			var w := str(pl.get("what", "?"))
			whats[w] = int(whats.get(w, 0)) + 1
	if nh == 0 and whats.is_empty() and bad == 0:
		return ""
	var L: PackedStringArray = []
	var pv := ", ".join(PackedStringArray(provs.keys()))
	L.append("PLC ADAPTER (recorded by virtual_cell about itself; provenance: %s) — %d health record(s)" % [pv if not pv.is_empty() else "NONE", nh])
	if not last.is_empty():
		var p: Dictionary = last["payload"]
		L.append("  last health (event seq %s): adapter %s · link %s · comm supervision %s · failed %s · refused %s · timeouts %s · mismatched %s · malformed %s · disconnects %s · connect failures %s" % [str(last.get("seq", "?")), str(p.get("adapter")), str(p.get("link")), str(p.get("comm_supervision")), str(p.get("failed")), str(p.get("refused")), str(p.get("timeouts")), str(p.get("mismatched")), str(p.get("malformed")), str(p.get("disconnects")), str(p.get("connect_failures"))])
	else:
		L.append("  no health record: adapter health is UNKNOWN for this run")
	if not whats.is_empty():
		var parts: Array = []
		for k in whats.keys():
			parts.append("%s ×%d" % [str(k), int(whats[k])])
		parts.sort()
		L.append("  fail-closed events: " + ", ".join(PackedStringArray(parts)))
	if provs.has("SIMULATED"):
		L.append("  SIMULATED adapter: NOT physical PLC communication; a simulated STOPPED confirmation is NOT physical zero-motion verification.")
	if bad > 0:
		L.append("  %d adapter record(s) REJECTED (other run or invalid provenance)" % bad)
	return "\n".join(L)

static func _file_kind(rel: String) -> String:
	if rel.begins_with("bin/"): return "BINARY (hash recorded)"
	if rel.begins_with("build/"): return "BUILD LOG"
	if rel.begins_with("raw/"):
		if rel.contains("rt_bench"): return "MEASUREMENT (raw rt_bench output)"
		return "RAW LOG (stderr)" if rel.contains(".stderr.") else "RAW LOG"
	if rel.begins_with("logs/"): return "LOG"
	match rel:
		"events.jsonl": return "EVENT LOG"
		"summary.json": return "SUMMARY"
		"environment.json": return "ENVIRONMENT"
		"safe_stop_resume_chain.json": return "SAFE_STOP/RESUME CHAIN"
		"binary_sha256.txt", "source_sha256.txt": return "HASH LIST"
		"SCRUB_NOTE.md": return "SCRUB NOTE (paths rewritten)"
	if rel.begins_with("events/"): return "EVENT LOG"
	if rel.begins_with("SHA256SUMS"): return "MANIFEST"
	if rel.begins_with("git_"): return "SOURCE IDENTITY"
	return "OTHER"

static func list_files(run_dir: String) -> Array:
	var manifest := {}
	var mp := run_dir.path_join("SHA256SUMS.txt")
	if FileAccess.file_exists(mp):
		for line in FileAccess.get_file_as_string(mp).split("\n", false):
			var parts := line.strip_edges().split(" ", false)
			if parts.size() >= 2:
				manifest[parts[parts.size() - 1].trim_prefix("*")] = parts[0]
	var out: Array = []
	_walk(run_dir, "", out, manifest)
	out.sort_custom(func(a: Dictionary, c: Dictionary) -> bool: return str(a["rel"]) < str(c["rel"]))
	return out

static func _walk(root: String, sub: String, out: Array, manifest: Dictionary) -> void:
	var d := root.path_join(sub) if not sub.is_empty() else root
	var da := DirAccess.open(d)
	if da == null:
		return
	for f in da.get_files():
		var rel := (sub + "/" + f) if not sub.is_empty() else f
		var full := d.path_join(f)
		var h := FileAccess.get_sha256(full)
		var f_in := manifest.has(rel)
		out.append({"rel": rel, "size": FileAccess.open(full, FileAccess.READ).get_length() if FileAccess.file_exists(full) else 0,
			"kind": _file_kind(rel), "sha": h.substr(0, 12) + "…", "in_manifest": f_in,
			"manifest_match": (str(manifest.get(rel, "")) == h) if f_in else false})
	for sd in da.get_directories():
		_walk(root, (sub + "/" + sd) if not sub.is_empty() else sd, out, manifest)

## Measurement lines. Only what the summary actually contains; everything else is NOT MEASURED.
static func measurement_lines(summary: Dictionary) -> PackedStringArray:
	var L: PackedStringArray = []
	if bool(summary.get("_v2", false)):
		var m2: Variant = summary.get("measurements", null)
		if not (m2 is Array) or (m2 as Array).is_empty():
			L.append("measurements: none recorded in this run (nothing invented)")
		for m in m2:
			var md: Dictionary = m
			var name := str(md.get("name", "?")).replace("host_", "").replace("qnx_", "")
			var on := str(md.get("measured_on", "?"))
			var unit := str(md.get("unit", ""))
			var stats: Dictionary = md.get("stats", {}) if md.get("stats", null) is Dictionary else {}
			var w: Dictionary = stats.get("latency_us", {}) if stats.get("latency_us", null) is Dictionary else {}
			if not w.is_empty():
				L.append("%s (%s): wake-up latency p99 %s %s, max %s %s · n=%s · raw %s — %s clock, no real-time claim" % [
					name, on, str(w.get("p99", "NOT MEASURED")), unit, str(w.get("max", "NOT MEASURED")), unit,
					fmt(stats.get("samples", "?")), str(md.get("raw_file", "?")), on])
			else:
				var kv: PackedStringArray = []
				for k in stats.keys():
					var v: Variant = stats[k]
					kv.append("%s=%s" % [str(k), str(v) if v is String else fmt(v)])
				L.append("%s (%s): %s%s · raw %s · %s" % [name, on, ", ".join(kv), (" " + unit) if not unit.is_empty() else "", str(md.get("raw_file", "?")), str(md.get("caveat", ""))])
		return L
	var any_bench := false
	var tests: Dictionary = summary.get("tests", {}) if summary.get("tests", null) is Dictionary else {}
	for tid in tests.keys():
		var t: Dictionary = tests[tid]
		var m: Variant = t.get("measured", null)
		if m is Dictionary:
			any_bench = true
			var md: Dictionary = m
			var w: Dictionary = md.get("wakeup_latency_us", {}) if md.get("wakeup_latency_us", null) is Dictionary else {}
			var r: Dictionary = md.get("ipc_rtt_us", {}) if md.get("ipc_rtt_us", null) is Dictionary else {}
			L.append("%s: wake-up latency p99 %s µs, max %s µs · MsgSend RTT p99 %s µs · n=%s, %s Hz, load %s, platform %s — guest clock, from rt_bench" % [
				str(tid), str(w.get("p99", "NOT MEASURED")), str(w.get("max", "NOT MEASURED")), str(r.get("p99", "NOT MEASURED")),
				fmt(md.get("samples", "?")), fmt(md.get("rate_hz", "?")), fmt(md.get("busy_threads", "?")), str(md.get("platform", "?"))])
		var d: Variant = t.get("process_wall_duration", null)
		if d is Dictionary and (d as Dictionary).has("n"):
			var dd: Dictionary = d
			L.append("%s: HOST process wall time n=%s min %.1f ms max %.1f ms (NOT control latency, no real-time claim)" % [
				str(tid), fmt(dd["n"]), float(dd["min_ns"]) / 1.0e6, float(dd["max_ns"]) / 1.0e6])
	if not any_bench:
		L.append("QNX timer wake-up latency / MsgSend round-trip: NOT MEASURED (no rt_bench result in this run)")
	L.append("command -> ACK latency: %s" % str(summary.get("command_ack_latency", "NOT MEASURED")))
	L.append("heartbeat jitter: %s" % str(summary.get("heartbeat_jitter", "NOT MEASURED")))
	return L

## Fixed-argument verify. The run must be a listed PGEV_* folder under the evidence base; the command is
## `<python> tool/pg_evidence_verify.py verify <run_dir> --json` and nothing else. Never free text.
static func verify(run_id: String, base: String = "") -> Dictionary:
	var b := base if not base.is_empty() else base_dir()
	if not _is_run_dir_name(run_id) or not DirAccess.dir_exists_absolute(b.path_join(run_id)):
		return {"state": "NOT AVAILABLE", "reason": "run id not accepted"}
	var run := b.path_join(run_id)
	var s: Variant = _json(run.path_join("summary.json"))
	# ONE interpretation of evidence: tool/pulseguard.py (pgrt.verify_report) handles BOTH pgrt v2 and legacy
	# pg-evidence-1 bundles (legacy through its compatibility adapter).  The direct legacy script below remains only as
	# a fallback when pulseguard.py is not next to the project.
	var canon := ProjectSettings.globalize_path("res://").path_join("../tool/pulseguard.py").simplify_path()
	if FileAccess.file_exists(canon) or ((s is Dictionary) and int((s as Dictionary).get("schema_version", 0)) == EvidenceReader.SCHEMA_V2):
		return _verify_v2(run_id, b, run)
	var script := ProjectSettings.globalize_path("res://").path_join("../tool/pg_evidence_verify.py").simplify_path()
	if not FileAccess.file_exists(script):
		return {"state": "NOT AVAILABLE", "reason": "tool/pg_evidence_verify.py not found next to the project"}
	var candidates: Array = [["python3"], ["python"], ["py", "-3"]]
	for c in candidates:
		var args: PackedStringArray = []
		for i in range(1, (c as Array).size()):
			args.append(str(c[i]))
		args.append(script); args.append("verify"); args.append(run); args.append("--json")
		var out: Array = []
		var code := OS.execute(str(c[0]), args, out, true)
		if code == -1:
			continue                                         # interpreter not runnable: try the next fixed candidate
		var txt := str(out[0]) if out.size() > 0 else ""
		var i0 := txt.find("{")
		if i0 < 0:
			return {"state": "NOT AVAILABLE", "reason": "verify produced no readable result (exit %d)" % code}
		var j := JSON.new()
		if j.parse(txt.substr(i0)) != OK or not (j.data is Dictionary) or not (j.data as Dictionary).has("result"):
			return {"state": "NOT AVAILABLE", "reason": "verify output unreadable"}
		var res: Dictionary = j.data
		if not (str(res["result"]) in ["VERIFIED", "VERIFIED_PARTIAL", "FAILED"]):
			return {"state": "NOT AVAILABLE", "reason": "unexpected verify result"}
		res["state"] = "DONE"
		return res
	return {"state": "NOT AVAILABLE", "reason": "no Python interpreter (python3 / python / py -3) could be started"}

## Verify a pgrt schema-v2 bundle with the fixed command `tool/pulseguard.py verify <run> --json`.
## Maps pgrt statuses to the cockpit's result tokens; the checks list is built from the reported problems.
static func _verify_v2(run_id: String, base: String, run: String) -> Dictionary:
	var script := ProjectSettings.globalize_path("res://").path_join("../tool/pulseguard.py").simplify_path()
	if not FileAccess.file_exists(script):
		return {"state": "NOT AVAILABLE", "reason": "tool/pulseguard.py not found next to the project"}
	var candidates: Array = [["python3"], ["python"], ["py", "-3"]]
	for c in candidates:
		var args: PackedStringArray = []
		for i in range(1, (c as Array).size()):
			args.append(str(c[i]))
		args.append(script); args.append("verify"); args.append(run); args.append("--json")
		var out: Array = []
		var code := OS.execute(str(c[0]), args, out, true)
		if code == -1:
			continue
		var txt := str(out[0]) if out.size() > 0 else ""
		var i0 := txt.find("{")
		if i0 < 0:
			return {"state": "NOT AVAILABLE", "reason": "verify produced no readable result (exit %d)" % code}
		var j := JSON.new()
		if j.parse(txt.substr(i0)) != OK or not (j.data is Dictionary):
			return {"state": "NOT AVAILABLE", "reason": "verify output unreadable"}
		var res: Dictionary = j.data
		var st := str(res.get("status", ""))
		match st:
			"VERIFIED":
				res["result"] = "VERIFIED"
			"PARTIAL", "NO_MANIFEST":
				res["result"] = "VERIFIED_PARTIAL"
			"HASH_MISMATCH", "INVALID":
				res["result"] = "FAILED"
			_:
				return {"state": "NOT AVAILABLE", "reason": "unexpected verify result: " + st}
		res["state"] = "DONE"
		res["checks"] = []
		var problems: Array = res.get("problems", []) if res.get("problems", null) is Array else []
		for pr in problems:
			res["checks"].append({"status": "FAIL" if st in ["HASH_MISMATCH", "INVALID"] else "PASS",
				"name": "integrity", "detail": str(pr)})
		# Target provenance is separate from integrity: a QNX_TARGET claim whose probe is not authenticated for THIS
		# run has verified_tier == null and is shown as an unverified claim, never as a verified target.
		if str(res.get("tier_claim", "")) == "QNX_TARGET":
			var tb: Variant = res.get("target_binding", {})
			var bstate := str((tb as Dictionary).get("state", "UNKNOWN")) if tb is Dictionary else "UNKNOWN"
			var ok_t := res.get("verified_tier", null) != null
			res["checks"].append({"status": "PASS" if ok_t else "FAIL", "name": "target provenance (probe-to-run binding)",
				"detail": ("QNX target identity authenticated for this run (identity only; not execution correctness or safety)" if ok_t
					else "QNX_TARGET is an UNVERIFIED CLAIM here (binding: %s)" % bstate)})
		if bool(res.get("legacy", false)):
			res["scope"] = "tool/pulseguard.py verify via the legacy compatibility adapter (pg-evidence-1); integrity only; provenance conservative (clock domain UNSTATED, no synthetic marker, QNX claim unauthenticated)"
		else:
			res["scope"] = "tool/pulseguard.py verify (pgrt schema v2 bundle); integrity + internal consistency only"
		return res
	return {"state": "NOT AVAILABLE", "reason": "no Python interpreter (python3 / python / py -3) could be started"}
