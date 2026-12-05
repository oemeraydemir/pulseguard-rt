extends SceneTree

## Source-level (Godot headless) tests for AnomalyDetector + DeviceHealth,
## ported to the Stage B/C diagnostics API (DeviceHealth.observe/observe,
## AnomalyDetector.observe_sample/summary/findings - no legacy static refs).
## Inputs are SYNTHETIC (generated here) - proves logic, not live QNX data.
## Run: godot --headless --path godot --script res://tests/headless_ai_test.gd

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

var _lcg := 12345
func jit() -> int:
	_lcg = int((_lcg * 1103515245 + 12345) & 0x7fffffff)
	return (_lcg >> 8) % 7 - 3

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
	print("TEST AnomalyDetector + DeviceHealth (Stage B/C API)")
	_test_stable_and_warmup()
	_test_gap_recovery()
	_test_observed_events()
	_test_bounded_determinism()
	_test_device_health()
	_test_boundary()
	print("RESULT checks=%d fails=%d" % [checks, fails])
	print("RESULT ", "PASS" if fails == 0 else "FAIL")
	quit(0 if fails == 0 else 1)

func _test_stable_and_warmup() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 300, all)
	ck(all.is_empty(), "stable cadence 300 samples: no findings (no false positive)")
	ck(det.summary()["phase"] == "MONITORING" and int(det.summary()["samples"]) >= 30, "stable: baseline learned, phase MONITORING")
	var det2 := AnomalyDetector.new()
	var a2: Array = []
	var r2 := run_stable(det2, 0, 1000, 500, 10, a2)
	a2.append_array(det2.observe_sample(r2[0] + 3000, snap(r2[1] + 3000, r2[2] + 3000)))
	ck(not codes(a2).has("INTERVAL_GAP") and det2.summary()["phase"] == "LEARNING", "warm-up: no statistical finding before WARMUP_N, phase LEARNING")

func _test_gap_recovery() -> void:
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
		ck(g["severity"] == "WARNING" and g["method"] == "statistical", "gap: statistical WARNING finding")
		ck(g["score"] != null and float(g["score"]) >= AnomalyDetector.Z_POINT, "gap: score is a z-value >= threshold")
		ck(g["evidence"].has("interval_ms") and str(g["explanation"]).contains("not confirmed"), "gap: evidence + hedged explanation")
	t += 3000; up += 3000; plc += 3000
	var all2: Array = []
	run_stable(det, t, up, plc, 60, all2)
	ck(absf(float(det.summary()["interval_mean_ms"]) - mean_before) < 3.0, "baseline not poisoned by the anomaly")
	ck(det.active_codes().is_empty(), "recovery to normal: no active conditions")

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
		"PLC fault mask -> observed_plc_fault naming the bit (CRITICAL)")
	t += 100
	var f2 := det.observe_sample(t, snap(r[1] + 200, r[2] + 200, {"protective_state": "SAFE_STATE_ACTIVE", "plc_state": "STOPPED", "plc_fault_mask": 0x02}))
	var pe = null
	for f in f2:
		if f["code"] == "PROTECTIVE_SAFE_STATE":
			pe = f
	ck(pe != null and pe["kind"] == "confirmed_protective_event" and pe["method"] == "rule" and pe["score"] == null,
		"SAFE_STATE_ACTIVE -> confirmed_protective_event (rule, no score, not AI-derived)")

func _test_bounded_determinism() -> void:
	var det := AnomalyDetector.new()
	var all: Array = []
	var r := run_stable(det, 0, 1000, 500, 60, all)
	var t: int = r[0]; var up: int = r[1]; var plc: int = r[2]
	for i in range(1000):
		t += 5000 if i % 2 == 0 else 100
		up += 100; plc += 100
		det.observe_sample(t, snap(up, plc))
	ck(det.findings().size() <= AnomalyDetector.HISTORY_CAP and int(det.summary()["findings_total"]) > AnomalyDetector.HISTORY_CAP,
		"findings history bounded (cap %d), total counter keeps counting" % AnomalyDetector.HISTORY_CAP)
	var a := _seq_run()
	var b := _seq_run()
	ck(a == b and a.length() > 100, "deterministic: identical input sequence -> identical findings and summary")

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

func _by_id(arr: Array) -> Dictionary:
	var d := {}
	for x in arr:
		d[x["id"]] = x
	return d

func _test_device_health() -> void:
	var dh := DeviceHealth.new()
	var by := _by_id(dh.evaluate(0))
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
	ck(by["telemetry_link"]["state"] == "STALE" and by["safe_state_manager"]["state"] == "UNKNOWN", "health: no messages 2.5 s -> link STALE, downstream UNKNOWN")
	dh.on_link(false, t + 2600)
	by = _by_id(dh.evaluate(t + 2600))
	ck(by["telemetry_link"]["state"] == "DISCONNECTED" and by["safe_state_manager"]["state"] == "UNKNOWN", "health: TCP lost -> link DISCONNECTED, manager UNKNOWN (not blamed)")
	var dh2 := DeviceHealth.new()
	dh2.on_link(true, 0)
	t = 0
	for i in range(30):
		t += 100
		dh2.observe(snap(5000, 7000 + i * 100), t)   # manager uptime frozen
	by = _by_id(dh2.evaluate(t))
	ck(by["safe_state_manager"]["state"] == "STALE" and by["virtual_cell"]["state"] == "ONLINE", "health: frozen uptime -> manager STALE, cell still ONLINE")

func _test_boundary() -> void:
	var bad := ["put_data(", "put_packet(", "StreamPeerTCP", "OS.execute", "TCPServer", "FileAccess.open"]
	var ok := true
	for p in ["res://diagnostics/anomaly_detector.gd", "res://diagnostics/device_health.gd"]:
		var txt := FileAccess.get_file_as_string(p)
		ck(txt.length() > 100, "boundary: could read " + p)
		for tok in bad:
			if txt.contains(tok):
				ok = false
	ck(ok, "boundary: diagnostics modules contain no socket/exec/file-write/command tokens")
