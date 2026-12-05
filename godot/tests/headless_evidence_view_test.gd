extends SceneTree

## Headless test: read-only evidence reader (schema pg-evidence-1).
## Missing / malformed / unknown-schema / illegal-status files are never shown as
## a valid result.  Run: godot --headless --path godot --script res://tests/headless_evidence_view_test.gd

var _fails := 0
var _checks := 0

func _ck(cond: bool, msg: String) -> void:
	_checks += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails += 1
		print("FAIL  ", msg)

func _good() -> Dictionary:
	return {"schema": "pg-evidence-1", "run_id": "PGEV_T", "source_kind": "HOST_MODEL_TEST",
		"counts": {"PASS": 3, "FAIL": 0, "BLOCKED": 1, "NOT RUN": 2},
		"tests": {"t_a": {"status": "PASS", "binary_sha256": "a".repeat(64)}, "t_b": {"status": "BLOCKED"}},
		"scenarios": [{"id": "SC01", "title": "x", "host_model_status": "PASS", "qnx_guest_status": "NOT REQUIRED"}],
		"git": {"commit": "0123456789abcdef"}, "git_dirty_entries": 4,
		"command_ack_latency": "NOT MEASURED", "heartbeat_jitter": "NOT MEASURED"}

func _initialize() -> void:
	var E := EvidenceReader
	var e: Dictionary = E.parse_summary(JSON.stringify(_good()), "/x/PGEV_T")
	_ck(e["state"] == "AVAILABLE" and e["run_id"] == "PGEV_T", "valid summary accepted")
	_ck(e["latency"] == "NOT MEASURED" and e["jitter"] == "NOT MEASURED", "unmeasured latency/jitter stay NOT MEASURED")
	_ck(str(e["hash_short"][0]).begins_with("t_a:aaaaaaaaaaaa"), "binary hash shown shortened")
	_ck(E.one_line(e).contains("HOST MODEL TEST") and not E.one_line(e).contains("LIVE"), "line says HOST MODEL TEST, never LIVE")
	var bad: Dictionary = _good()
	bad["schema"] = "other"
	_ck(E.parse_summary(JSON.stringify(bad))["state"] == "INVALID", "unknown schema -> INVALID")
	bad = _good()
	bad["source_kind"] = "LIVE_QNX"
	_ck(E.parse_summary(JSON.stringify(bad))["state"] == "INVALID", "unknown source kind -> INVALID (no LIVE spoofing)")
	bad = _good()
	bad["tests"]["t_b"]["status"] = "OK"
	_ck(E.parse_summary(JSON.stringify(bad))["state"] == "INVALID", "illegal status -> INVALID")
	_ck(E.parse_summary("{not json")["state"] == "INVALID", "garbage -> INVALID")
	var ne: Dictionary = E.load_latest("/nonexistent_pg_evidence_dir")
	_ck(ne["state"] == "NOT AVAILABLE" and E.one_line(ne).contains("NOT AVAILABLE"), "no evidence folder -> NOT AVAILABLE")
	# QNX guest evidence: only the guest tool's kind is accepted; a mock/self-test summary is never shown as QNX
	var g: Dictionary = _good()
	g["source_kind"] = "QNX_GUEST_TEST"
	g["host_guest_binary_hash_match"] = "MATCH"
	var ge: Dictionary = E.parse_summary(JSON.stringify(g), "/x/PGEV_QNXG_T")
	_ck(ge["state"] == "AVAILABLE" and E.guest_line(ge).contains("host==guest hash: MATCH"), "QNX guest summary accepted and hash result shown")
	g["source_kind"] = "MOCK_SELFTEST"
	_ck(E.parse_summary(JSON.stringify(g))["state"] == "INVALID", "MOCK_SELFTEST summary rejected (never shown as QNX)")
	_ck(E.guest_line(E.load_latest_guest("/nonexistent_pg_evidence_dir")).contains("NOT AVAILABLE"), "no guest run -> QNX GUEST EVIDENCE: NOT AVAILABLE")
	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	print("EVIDENCE_VIEW ", "PASS" if _fails == 0 else "FAIL")
	quit(1 if _fails > 0 else 0)
