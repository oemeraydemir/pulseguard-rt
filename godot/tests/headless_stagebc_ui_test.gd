extends SceneTree

## Headless structural test of the Stage B/C cockpit additions on the REAL main
## scene with SYNTHETIC snapshots.  Verifies wording/state separation only; it
## is NOT visual acceptance (no screenshot is judged here).
## Run: godot --headless --path godot --script res://tests/headless_stagebc_ui_test.gd

var _ui = null
var _fails := 0
var _done := false
var _ts := 5000

func _ck(c: bool, m: String) -> void:
	if c:
		print("PASS  ", m)
	else:
		_fails += 1
		print("FAIL  ", m)

func _snap(extra := {}) -> Dictionary:
	_ts += 100
	var d := {
		"timestamp": _ts, "stale": false, "protective_state": "NORMAL", "fault_active": false,
		"active_fault_seq": 0, "highest_fault_seq": 0, "condition_cleared": false,
		"actuator_result": "UNKNOWN", "pending_cmd": "NONE", "pending_cmd_seq": 0,
		"plc_data_available": true, "plc_state": "CARRY", "completed_cycles": 1, "current_cycle": 2,
		"plc_snapshot_timestamp": _ts, "plc_fault_mask": 0, "manager_last_reason": "NONE",
		"manager_uptime_ms": _ts,
	}
	for k in extra:
		d[k] = extra[k]
	return d

func _chip(k: String) -> String:
	return str(_ui._chips[k][1].text)

func _initialize():
	_ui = load("res://main.tscn").instantiate()
	root.add_child(_ui)

func _process(_dt: float) -> bool:
	if _done:
		return true
	_done = true
	_run()
	print("RESULT fails=", _fails)
	print("RESULT ", "PASS" if _fails == 0 else "FAIL")
	quit(0 if _fails == 0 else 1)
	return true

func _run() -> void:
	# --- before any data ---
	_ui._refresh_diag_views()
	_ck(_chip("protective").contains("NO LIVE DATA") and _chip("plc").contains("NO DATA") and _chip("telemetry").contains("DISCONNECTED"),
		"no connection: chips say NO LIVE DATA / DISCONNECTED (no fake green)")
	_ck(_chip("devices").contains("UNKNOWN"), "no connection: devices UNKNOWN")

	# --- connected, live ---
	_ui._on_status_changed(BridgeClient.Status.CONNECTED, "t")
	for i in range(3):
		_ui._on_snapshot(_snap())
	_ui._refresh_diag_views()
	_ck(_chip("protective") == "PROTECTIVE: NORMAL", "live: protective chip NORMAL")
	_ck(_chip("plc") == "PLC: CARRY", "live: PLC chip shows state without fault")
	_ck(_chip("telemetry") == "TELEMETRY: CONNECTED", "live: telemetry connected")
	_ck(_chip("ai").contains("LEARNING"), "live: AI chip LEARNING during warm-up (no findings invented)")
	_ck(str(_ui._plc_fault_label.text).contains("none") and not _ui._plc_fault_banner.visible, "live: PLC fault row 'none', banner hidden")

	# --- PLC fault is separate from protective state ---
	_ui._on_snapshot(_snap({"plc_state": "STOPPED", "plc_fault_mask": 0x02}))
	_ui._refresh_diag_views()
	_ck(_chip("plc").begins_with("PLC FAULT: GRIPPER"), "PLC fault: chip names GRIPPER")
	_ck(_chip("protective") == "PROTECTIVE: NORMAL", "PLC fault: protective chip stays NORMAL (separate latches)")
	_ck(_ui._plc_fault_banner.visible and str(_ui._plc_fault_banner_label.text).contains("independent of the manager"),
		"PLC fault: banner shown and states independence")

	# --- PLC STOPPED, no fault bit, no protective stop: cause not exposed ---
	_ui._on_snapshot(_snap({"plc_state": "STOPPED", "plc_fault_mask": 0}))
	_ui._refresh_diag_views()
	_ck(_chip("plc").contains("no fault bit"), "PLC STOPPED without fault bit/protective stop is labelled honestly")

	# --- protective stop, actuator unknown ---
	_ui._on_snapshot(_snap({"protective_state": "SAFE_STATE_ACTIVE", "fault_active": true, "plc_state": "STOPPED"}))
	_ui._refresh_diag_views()
	_ck(_chip("protective") == "PROTECTIVE: SAFE_STATE_ACTIVE", "protective chip SAFE_STATE_ACTIVE")
	_ck(_chip("actuator") == "ACTUATOR_STATE_UNKNOWN", "actuator UNKNOWN during protective stop -> ACTUATOR_STATE_UNKNOWN")
	_ck(_chip("plc").contains("protective stop") and not _chip("plc").contains("FAULT"), "PLC STOPPED during protective stop is not a PLC FAULT")

	# --- stale manager ---
	_ui._on_snapshot(_snap({"stale": true}))
	_ui._refresh_diag_views()
	_ck(_chip("protective").contains("STALE") and _chip("devices").contains("DEVICE STALE"), "stale snapshot -> PROTECTIVE STALE + DEVICE STALE chips")
	_ck(_chip("telemetry") == "TELEMETRY: CONNECTED", "stale snapshot does not claim a TCP disconnect")

	# --- bridge loss ---
	_ui._on_status_changed(BridgeClient.Status.DISCONNECTED, "lost")
	_ui._refresh_diag_views()
	_ck(_chip("telemetry").contains("DISCONNECTED") and _chip("telemetry").contains("link only"), "TCP loss -> TELEMETRY DISCONNECTED (link only)")
	_ck(_chip("protective").contains("NO LIVE DATA"), "TCP loss: protective not presented as current")
	_ck(_chip("ai").contains("NO LIVE DATA"), "TCP loss: AI chip NO LIVE DATA")
	_ck(str(_ui._ai_head_label.text).contains("history, not current"), "TCP loss: AI panel states findings are history")
	_ck(str(_ui._plc_state_label.text).contains("NO LIVE DATA") and str(_ui._plc_data_label.text).contains("NO LINK"),
		"TCP loss: PLC readout no longer claims live PLC data")
	_ck(str(_ui._plc_fault_label.text) == "no live data" and not _ui._plc_fault_banner.visible, "TCP loss: PLC fault row not shown as current")
	var states := {}
	for d in _ui._health.evaluate(Time.get_ticks_msec()):
		states[d["id"]] = d["state"]
	_ck(states["telemetry_link"] == "DISCONNECTED" and states["safe_state_manager"] == "UNKNOWN" and states["virtual_cell"] == "UNKNOWN",
		"TCP loss: link DISCONNECTED, manager/cell UNKNOWN (not blamed)")

	# --- older bridge without Stage B keys ---
	_ui._on_status_changed(BridgeClient.Status.CONNECTED, "t")
	var old := _snap()
	old["plc_fault_mask"] = -1
	old["manager_uptime_ms"] = -1
	old["manager_last_reason"] = ""
	_ui._on_snapshot(old)
	_ui._refresh_diag_views()
	_ck(str(_ui._plc_fault_label.text) == "not provided" and _chip("plc").contains("fault mask n/a"), "older bridge: fault mask 'not provided', never shown as none")
