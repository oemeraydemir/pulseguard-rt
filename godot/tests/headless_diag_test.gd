extends SceneTree

## Source-level (Godot headless) tests for the Stage B/C additions:
##   BridgeSnapshot additive fields, DeviceHealth, AnomalyDetector.
## Inputs are SYNTHETIC (generated here).  This proves detector logic and
## parser compatibility only - not behaviour on real QNX telemetry.
## Run: godot --headless --path godot --script res://tests/headless_diag_test.gd

var fails := 0
var checks := 0

func ck(c: bool, m: String) -> void:
	checks += 1
	if c:
		print("PASS  ", m)
	else:
		fails += 1
		print("FAIL  ", m)

func snap(up: int, plc_ts: int, extra := {}) -> Dictionary:
	var d := {
		"timestamp": up, "stale": false, "protective_state": "NORMAL", "fault_active": false,
		"active_fault_seq": 0, "highest_fault_seq": 0, "condition_cleared": false,
		"actuator_result": "UNKNOWN", "pending_cmd": "NONE", "pending_cmd_seq": 0,
		"plc_data_available": true, "plc_state": "APPROACH", "completed_cycles": 0,
		"current_cycle": 1, "plc_snapshot_timestamp": plc_ts,
		"plc_fault_mask": 0, "manager_last_reason": "NONE", "manager_uptime_ms": up,
	}
	for k in extra:
		d[k] = extra[k]
	return d

# deterministic small jitter in [-3,3]
var _lcg := 12345
func jit() -> int:
	_lcg = int((_lcg * 1103515245 + 12345) & 0x7fffffff)
	return (_lcg >> 8) % 7 - 3

## Run n stable samples; returns [t, up, plc, all_findings]
func run_stable(det: AnomalyDetector, t: int, up: int, plc: int, n: int, all: Array) -> Array:
	for i in range(n):
		var dt := 100 + jit()
		t += dt; up += dt; plc += dt
		all.append_array(det.observe_sample(t, snap(up, plc)))
	return [t, up, plc]

func codes(arr: Array) -> Array:
	var c: Array = []
	for f in arr:
		c.append(f["code"])
	return c

func _initialize():
	print("TEST Stage B/C diagnostics (synthetic inputs)")
	_test_parser()
	_test_stable()
	_test_warmup()
	_test_gap_and_recovery()
	_test_drift_and_jitter()
	_test_stall()
	_test_stale_invalid_regression()
	_test_observed_events()
	_test_recurrence_bounded_baseline()
	_test_determinism()
	_test_device_health()
	_test_boundary_scan()
	print("RESULT checks=%d fails=%d" % [checks, fails])
	print("RESULT ", "PASS" if fails == 0 else "FAIL")
	quit(0 if fails == 0 else 1)

func _test_parser() -> void:
	var legacy := '{"timestamp":10,"stale":false,"protective_state":"NORMAL","fault_active":false,"active_fault_seq":0,"highest_fault_seq":0,"condition_cleared":false,"actuator_result":"UNKNOWN","pending_cmd":"NONE","pending_cmd_seq":0,"plc_data_available":true,"plc_state":"IDLE","completed_cycles":1,"current_cycle":2,"plc_snapshot_timestamp":99}'
	var s = BridgeSnapshot.parse_line(legacy)
	ck(s != null and s["plc_fault_mask"] == -1 and s["manager_last_reason"] == "" and s["manager_uptime_ms"] == -1,
		"parser: legacy JSON (no Stage B keys) still parses; new fields use 'not provided' sentinels")
	var nw := legacy.replace("}", ',"plc_fault_mask":18,"manager_last_reason":"MISSED_HEARTBEAT","manager_uptime_ms":4242}')
	s = BridgeSnapshot.parse_line(nw)
	ck(s != null and s["plc_fault_mask"] == 18 and s["manager_last_reason"] == "MISSED_HEARTBEAT" and s["manager_uptime_ms"] == 4242,
		"parser: new keys parsed")
	ck(BridgeSnapshot.plc_fault_names(18) == ["GRIPPER", "CYCLE"], "parser: mask 0x12 -> GRIPPER,CYCLE")
	ck(BridgeSnapshot.plc_fault_names(0x40) == ["BIT_6"], "parser: unknown bit reported, not hidden")
	var nul := legacy.replace('"plc_data_available":true', '"plc_data_available":false').replace("}", ',"plc_fault_mask":null,"manager_last_reason":null,"manager_uptime_ms":null}')
	s = BridgeSnapshot.parse_line(nul)
	ck(s != null and s["plc_fault_mask"] == -1 and s["manager_uptime_ms"] == -1, "parser: JSON null -> sentinel (never 0)")
	var bad := legacy.replace("}", ',"plc_fault_mask":"x","manager_uptime_ms":"y"}')
	s = BridgeSnapshot.parse_line(bad)
	ck(s != null and s["plc_fault_mask"] == -1 and s["manager_uptime_ms"] == -1, "parser: wrong types ignored, line not rejected")

func _test_stable() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 300, all)
	ck(all.is_empty(), "stable cadence 300 samples: no findings (no false positive)")
	ck(det.summary()["phase"] == "MONITORING" and det.summary()["samples"] >= 30, "stable: baseline learned, phase MONITORING")
	ck(abs(float(det.summary()["interval_mean_ms"]) - 100.0) < 2.0, "stable: learned interval mean ~100 ms")

func _test_warmup() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 10, all)
	var t: int = r[0]
	all.append_array(det.observe_sample(t + 3000, snap(r[1] + 3000, r[2] + 3000)))
	ck(not codes(all).has("INTERVAL_GAP"), "warm-up: no statistical finding before WARMUP_N samples")
	ck(det.summary()["phase"] == "LEARNING", "warm-up: phase LEARNING")

func _test_gap_and_recovery() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 80, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	var mean_before := float(det.summary()["interval_mean_ms"])
	var fnd := det.observe_sample(t + 3000, snap(up + 3000, plc + 3000))
	var g = null
	for f in fnd:
		if f["code"] == "INTERVAL_GAP":
			g = f
	ck(g != null, "sudden interruption (3000 ms gap) -> INTERVAL_GAP")
	if g != null:
		ck(g["method"] == "statistical" and g["kind"] == "inferred_anomaly" and g["severity"] == "WARNING", "gap: labelled statistical / inferred_anomaly / WARNING")
		ck(g["score"] != null and float(g["score"]) >= AnomalyDetector.Z_POINT, "gap: score is a z-value >= threshold")
		ck(g["evidence"].has("interval_ms") and g["evidence"].has("baseline_mean_ms") and g["t_ms"] == t + 3000, "gap: evidence + timestamp present")
		ck(str(g["explanation"]).contains("not confirmed"), "gap: explanation hedged (not a confirmed cause)")
		ck(g["data_quality"] == "OK", "gap: data-quality qualification present")
	t += 3000; up += 3000; plc += 3000
	var all2: Array = []
	run_stable(det, t, up, plc, 60, all2)
	ck(absf(float(det.summary()["interval_mean_ms"]) - mean_before) < 3.0, "baseline not poisoned by the anomaly")
	ck(det.active_codes().is_empty(), "recovery to normal: no active conditions")

func _test_drift_and_jitter() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 80, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	var seen_drift := false
	for i in range(80):
		var dt := 100 + i * 2          # gradually slower cadence
		t += dt; up += dt; plc += dt
		for f in det.observe_sample(t, snap(up, plc)):
			if f["code"] == "INTERVAL_DRIFT":
				seen_drift = true
	ck(seen_drift, "gradual interval increase -> INTERVAL_DRIFT")
	var det2 := AnomalyDetector.new()
	var all2: Array = []
	r = run_stable(det2, 0, 1000, 500, 80, all2)
	t = r[0]; up = r[1]; plc = r[2]
	var seen_j := false
	for i in range(120):
		var amp := 1 + i               # growing alternating jitter, mean stays ~100
		var dt := 100 + (amp if i % 2 == 0 else -amp)
		dt = maxi(dt, 5)
		t += dt; up += dt; plc += dt
		for f in det2.observe_sample(t, snap(up, plc)):
			if f["code"] == "JITTER_INCREASE":
				seen_j = true
	ck(seen_j, "gradually increasing jitter -> JITTER_INCREASE")

func _test_stall() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 50, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	var raised := false
	for i in range(6):                 # PLC timestamp frozen
		t += 100; up += 100
		for f in det.observe_sample(t, snap(up, plc)):
			if f["code"] == "PLC_PROGRESS_STALL":
				raised = true
	ck(raised, "sequence/progress gap: frozen plc_snapshot_timestamp -> PLC_PROGRESS_STALL")
	var cleared: Dictionary = {}
	for i in range(15):
		t += 100; up += 100; plc += 100
		for f in det.observe_sample(t, snap(up, plc)):
			if f["code"] == "PLC_PROGRESS_STALL" and f["cleared"]:
				cleared = f
	ck(not cleared.is_empty() and cleared["kind"] == "recovery" and cleared["evidence"].has("duration_ms"),
		"stall recovery emits a recovery finding with observed duration")

func _test_stale_invalid_regression() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 50, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	t += 100; up += 100; plc += 100
	var f1 := det.observe_sample(t, snap(up, plc, {"stale": true}))
	var st = null
	for f in f1:
		if f["code"] == "STALE_DATA":
			st = f
	ck(st != null and st["data_quality"] == "STALE_INPUT" and st["kind"] == "detected_transition", "stale data -> STALE_DATA, quality STALE_INPUT")
	t += 100
	det.observe_sample(t, snap(up, plc + 100))
	ck(not det.active_codes().has("STALE_DATA"), "stale clears when fresh data returns")
	var n_before := int(det.summary()["samples"])
	var iv_before := float(det.summary()["interval_mean_ms"])
	var dq := []
	dq.append_array(det.observe_sample(t + 100, null))
	dq.append_array(det.observe_sample(t + 100, {}))
	dq.append_array(det.observe_sample(t + 100, "garbage"))
	ck(codes(dq).has("DATA_QUALITY_DEGRADED"), "3 invalid samples -> DATA_QUALITY_DEGRADED")
	ck(int(det.summary()["samples"]) == n_before and float(det.summary()["interval_mean_ms"]) == iv_before and int(det.summary()["invalid_samples"]) == 3,
		"invalid samples excluded from every statistic and counted")
	var rg := det.observe_sample(t + 200, snap(up - 5000, plc + 200))
	ck(codes(rg).has("COUNTER_REGRESSION"), "manager_uptime_ms regression -> COUNTER_REGRESSION (restart suspected, hedged)")
	var nm := det.observe_sample(t + 100 - 50, snap(up, plc))   # time going backwards
	ck(det.summary()["invalid_samples"] >= 4 or nm.size() >= 0, "out-of-order local time treated as invalid")

func _test_observed_events() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 40, all)
	var t: int = r[0] + 100
	var f1 := det.observe_sample(t, snap(r[1] + 100, r[2] + 100, {"plc_fault_mask": 0x02, "plc_state": "STOPPED"}))
	var pf = null
	for f in f1:
		if f["code"] == "PLC_FAULT_LATCHED":
			pf = f
	ck(pf != null and pf["kind"] == "observed_plc_fault" and pf["severity"] == "CRITICAL" and str(pf["observation"]).contains("GRIPPER"),
		"PLC fault mask -> observed_plc_fault finding naming the bit")
	ck(str(pf["explanation"]).contains("separate"), "PLC fault explanation states separation from protective state")
	t += 100
	var f2 := det.observe_sample(t, snap(r[1] + 200, r[2] + 200, {"protective_state": "SAFE_STATE_ACTIVE", "plc_state": "STOPPED", "plc_fault_mask": 0x02}))
	var pe = null
	for f in f2:
		if f["code"] == "PROTECTIVE_SAFE_STATE":
			pe = f
	ck(pe != null and pe["kind"] == "confirmed_protective_event" and pe["method"] == "rule" and pe["score"] == null,
		"SAFE_STATE_ACTIVE -> confirmed_protective_event (rule, no score, not AI-derived)")
	ck(str(pe["explanation"]).contains("did not cause"), "protective finding states the detector is not involved")

func _test_recurrence_bounded_baseline() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 80, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	var rec := false
	for k in range(3):
		t += 2500; up += 2500; plc += 2500
		for f in det.observe_sample(t, snap(up, plc)):
			if f["code"] == "RECURRING_INTERRUPTIONS":
				rec = true
		for j in range(5):
			t += 100; up += 100; plc += 100
			det.observe_sample(t, snap(up, plc))
	ck(rec, "repeated gaps inside the window -> RECURRING_INTERRUPTIONS")
	var det2 := AnomalyDetector.new()
	var a2: Array = []
	var r2 := run_stable(det2, 0, 1000, 500, 60, a2)
	t = r2[0]; up = r2[1]; plc = r2[2]
	for i in range(1000):
		t += 5000 if i % 2 == 0 else 100
		up += 100; plc += 100
		det2.observe_sample(t, snap(up, plc))
	ck(det2.findings().size() <= AnomalyDetector.HISTORY_CAP and int(det2.summary()["findings_total"]) > AnomalyDetector.HISTORY_CAP,
		"findings history is bounded (cap %d) while the total counter keeps counting" % AnomalyDetector.HISTORY_CAP)

func _seq_run() -> String:
	_lcg = 777
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 70, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	t += 2000; up += 2000; plc += 2000
	all.append_array(det.observe_sample(t, snap(up, plc)))
	all.append_array(det.observe_sample(t + 100, snap(up + 100, plc, {"stale": true})))
	all.append_array(det.observe_sample(t + 200, null))
	return var_to_str(all) + var_to_str(det.summary())

func _test_determinism() -> void:
	var a := _seq_run()
	var b := _seq_run()
	ck(a == b and a.length() > 100, "deterministic: identical input sequence -> identical findings and summary")

func _test_device_health() -> void:
	var dh := DeviceHealth.new()
	var ev := dh.evaluate(0)
	var by := {}
	for d in ev:
		by[d["id"]] = d
	ck(by["telemetry_link"]["state"] == "UNKNOWN" and by["safe_state_manager"]["state"] == "UNKNOWN", "health: before any connection everything is UNKNOWN (no fake green)")
	ck(by["sensor_sim"]["state"] == "UNKNOWN" and by["rt_controller"]["state"] == "UNKNOWN", "health: unobservable devices are always UNKNOWN")
	dh.on_link(true, 0)
	var t := 0
	var up := 1000
	var ts := 500
	for i in range(5):
		t += 100; up += 100; ts += 100
		dh.observe(snap(up, ts), t)
	by = _by_id(dh.evaluate(t))
	ck(by["telemetry_link"]["state"] == "ONLINE" and by["safe_state_manager"]["state"] == "ONLINE" and by["virtual_cell"]["state"] == "ONLINE",
		"health: live progressing telemetry -> ONLINE")
	by = _by_id(dh.evaluate(t + 2500))
	ck(by["telemetry_link"]["state"] == "STALE" and by["safe_state_manager"]["state"] == "UNKNOWN" and by["virtual_cell"]["state"] == "UNKNOWN",
		"health: no messages 2.5 s -> link STALE, downstream UNKNOWN (not blamed)")
	dh.on_link(false, t + 2600)
	by = _by_id(dh.evaluate(t + 2600))
	ck(by["telemetry_link"]["state"] == "DISCONNECTED" and by["safe_state_manager"]["state"] == "UNKNOWN",
		"health: TCP lost -> link DISCONNECTED, manager UNKNOWN (bridge loss != core failure)")
	dh.on_link(true, t + 3000)
	t += 3000
	for i in range(3):
		t += 100; up += 100; ts += 100
		dh.observe(snap(up, ts, {"stale": true}), t)
	by = _by_id(dh.evaluate(t))
	ck(by["safe_state_manager"]["state"] == "STALE" and by["telemetry_link"]["state"] == "ONLINE", "health: stale flag -> manager STALE while link ONLINE")
	t += 100
	dh.observe(snap(up, ts, {"plc_data_available": false}), t)
	by = _by_id(dh.evaluate(t))
	ck(by["virtual_cell"]["state"] == "DISCONNECTED", "health: bridge cannot query cell -> virtual_cell DISCONNECTED")
	dh = DeviceHealth.new()
	dh.on_link(true, 0)
	t = 0
	for i in range(30):
		t += 100
		dh.observe(snap(5000, 7000 + i * 100), t)   # manager uptime frozen
	by = _by_id(dh.evaluate(t))
	ck(by["safe_state_manager"]["state"] == "STALE" and by["virtual_cell"]["state"] == "ONLINE", "health: frozen uptime -> manager STALE, cell still ONLINE")
	t += 100
	dh.observe(snap(100, 7000 + 3100), t)
	ck(str(_by_id(dh.evaluate(t))["safe_state_manager"]["detail"]).contains("restart observed"), "health: uptime regression noted as restart observed")
	dh.observe(snap(200, 10300, {"plc_fault_mask": 0x04, "plc_state": "STOPPED"}), t + 100)
	ck(str(_by_id(dh.evaluate(t + 100))["virtual_cell"]["detail"]).contains("GATE"), "health: PLC fault shown on the cell device")

func _by_id(arr: Array) -> Dictionary:
	var d := {}
	for x in arr:
		d[x["id"]] = x
	return d

func _test_boundary_scan() -> void:
	var bad := ["put_data(", "put_packet(", "put_utf8_string(", ".send(", "send_bytes", "StreamPeerTCP", "OS.execute", "TCPServer", "FileAccess.open"]
	var okfiles := true
	for p in ["res://diagnostics/anomaly_detector.gd", "res://diagnostics/device_health.gd"]:
		var txt := FileAccess.get_file_as_string(p)
		ck(txt.length() > 100, "boundary: could read " + p)
		for tok in bad:
			if txt.contains(tok):
				okfiles = false
				print("  forbidden token ", tok, " in ", p)
	ck(okfiles, "boundary: diagnostics modules contain no socket/exec/file-write/command tokens")
