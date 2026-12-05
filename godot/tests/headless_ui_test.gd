extends SceneTree

## Task 5.2 headless structural validation. Instantiates the REAL main scene,
## feeds synthetic snapshots/status events and checks HMI behaviour.
## Run: godot --headless --path <godot> --script res://tests/headless_ui_test.gd
## Exit 0 = PASS, 1 = FAIL.

const GOOD := Color(0.240, 0.820, 0.520)
const WARN := Color(0.980, 0.720, 0.220)
const BAD := Color(0.940, 0.320, 0.300)
const NEUTRAL := Color(0.550, 0.600, 0.660)

var _ui = null
var _fails: PackedStringArray = PackedStringArray()
var _ts := 1000
var _done := false

func _ck(cond: bool, msg: String):
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _snap(state: String, stale: bool, fault: bool, act: String, pend: String, seq: int) -> Dictionary:
	_ts += 100
	return {
		"timestamp": _ts,
		"stale": stale,
		"protective_state": state,
		"fault_active": fault,
		"active_fault_seq": seq,
		"highest_fault_seq": seq,
		"condition_cleared": false,
		"actuator_result": act,
		"pending_cmd": pend,
		"pending_cmd_seq": 0,
	}

func _feed(d: Dictionary):
	_ui._on_snapshot(d)

func _status(s: int, detail: String):
	_ui._on_status_changed(s, detail)

func _label(name: String) -> Label:
	return _ui.get(name) as Label

func _initialize():
	_ui = load("res://main.tscn").instantiate()
	root.add_child(_ui)

func _process(_dt: float) -> bool:
	if _done:
		return true
	_done = true
	_run_checks()
	var n := _fails.size()
	print("RESULT fails=", n, " history=", _ui._history.size())
	if n == 0:
		print("RESULT PASS")
		quit(0)
	else:
		for f in _fails:
			print("  FAILED: ", f)
		print("RESULT FAIL")
		quit(1)
	return true

func _run_checks():
	_ck(_ui != null and _ui._conn_text != null, "main scene builds full HMI")
	_ck(_label("_conn_text").text == "DISCONNECTED", "initial TCP header is DISCONNECTED")

	# --- connection-state colour mapping (from TCP state machine only) ------
	_status(BridgeClient.Status.CONNECTING, "Connecting")
	_ck(_label("_conn_text").text == "CONNECTING", "status CONNECTING text")
	_ck(_ui._conn_col.is_equal_approx(WARN), "CONNECTING is amber")
	_status(BridgeClient.Status.RECONNECTING, "Reconnecting")
	_ck(_label("_conn_text").text == "RECONNECTING", "status RECONNECTING text")
	_ck(_ui._conn_col.is_equal_approx(WARN), "RECONNECTING is amber")
	_status(BridgeClient.Status.CONNECTED, "Connected")
	_ck(_label("_conn_text").text == "CONNECTED", "status CONNECTED text")
	_ck(_ui._conn_col.is_equal_approx(GOOD), "CONNECTED is green")

	# --- protective-state colours ------------------------------------------
	_ck(_ui._state_color("NORMAL").is_equal_approx(GOOD), "NORMAL maps to green")
	_ck(_ui._state_color("SAFE_STATE_ACTIVE").is_equal_approx(BAD), "SAFE_STATE_ACTIVE maps to red")
	_ck(_ui._state_color("RESET_REJECTED").is_equal_approx(WARN), "RESET_REJECTED maps to amber (real source field)")
	_ck(_ui._state_color("TOTALLY_INVALID").is_equal_approx(NEUTRAL), "unknown/invalid state maps to gray")

	# --- history: baseline, dedup, transitions, cap -------------------------
	_feed(_snap("NORMAL", false, false, "UNKNOWN", "NONE", 0))
	_ck(_ui._history.size() == 1, "first sample creates exactly one baseline entry")
	_ck(_label("_state_value_label").text == "NORMAL", "NORMAL badge text")
	_ck(_label("_state_value_label").get_theme_color("font_color").is_equal_approx(GOOD), "NORMAL badge is green")
	_ck(_ui._cell._state_col.is_equal_approx(GOOD), "cell safety colour follows NORMAL (green)")

	for i in range(0, 60):
		_feed(_snap("NORMAL", false, false, "UNKNOWN", "NONE", 0))
	_ck(_ui._history.size() == 1, "60 identical snapshots (differing timestamps) add NO history entries")

	_feed(_snap("SAFE_STATE_ACTIVE", false, true, "SAFE_STOPPED", "SAFE_STOP", 1))
	_ck(_ui._history.size() == 2, "meaningful state change creates one timeline entry")
	_ck(_label("_state_value_label").get_theme_color("font_color").is_equal_approx(BAD), "SAFE_STATE_ACTIVE badge is red")
	_ck(_ui._cell._state_col.is_equal_approx(BAD), "cell safety colour follows SAFE (red)")
	var txt: String = _ui._history[0]["text"]
	_ck(txt.contains("protective_state") and txt.contains("->"), "timeline describes field transition, not invented event")

	for i in range(0, 40):
		_feed(_snap("NORMAL", false, false, "UNKNOWN", "NONE", i + 10))
	_ck(_ui._history.size() == 20, "history is capped at 20 entries")

	# --- stale telemetry is separate from a lost TCP link ------------------
	_feed(_snap("NORMAL", true, false, "UNKNOWN", "NONE", 99))
	_ck((_ui._stale_banner as PanelContainer).visible == true, "stale snapshot shows stale warning")
	_ck(_label("_fresh_label").text.contains("STALE"), "right panel reports STALE freshness")
	_ck(_ui._connected == true, "stale snapshot does NOT change TCP connection state")

	_status(BridgeClient.Status.ERROR, "disconnected")
	_ck(_label("_conn_text").text == "DISCONNECTED", "link loss shows DISCONNECTED header")
	_ck((_ui._stale_banner as PanelContainer).visible == false, "stale warning suppressed on TCP disconnect")
	_ck((_ui._link_lost_note as PanelContainer).visible == true, "distinct TCP-link-lost indicator shown")
	_ck(_label("_state_value_label").text == "NO LIVE STATE", "state badge shows NO LIVE STATE (not a stale state)")
	_ck(_ui._cell._linked == false, "cell illustration drops live safety colouring")
	_ck(_label("_fresh_label").text == "NO LIVE DATA", "right panel reports NO LIVE DATA")
	_ck(_ui._history.size() == 20, "disconnect does NOT invent a timeline event")

	_status(BridgeClient.Status.CONNECTED, "Connected")
	_feed(_snap("NORMAL", false, false, "UNKNOWN", "NONE", 120))
	_ck(_label("_conn_text").text == "CONNECTED", "reconnect restores CONNECTED header")
	_ck(_label("_state_value_label").text == "NORMAL", "reconnect restores live state badge")

	# --- Task 5.6: PLC telemetry readout + timeline transitions --------------
	_ui._clear_history()
	var plc1 := _snap("NORMAL", false, false, "UNKNOWN", "NONE", 200)
	plc1["plc_data_available"] = true
	plc1["plc_state"] = "APPROACH"
	plc1["completed_cycles"] = 3
	plc1["current_cycle"] = 4
	plc1["plc_snapshot_timestamp"] = 5000
	_feed(plc1)
	_ck(_label("_plc_state_label").text.contains("APPROACH"), "HMI shows live PLC state APPROACH")
	_ck(_label("_plc_data_label").text.contains("AVAILABLE"), "HMI reports PLC data available")
	_ck(_ui._honesty_plc_label.text.contains("LIVE"), "PLC provenance badge flips to LIVE when data flows")
	_ck(_ui._history.size() == 1, "first PLC sample creates a baseline timeline entry")

	# Identical PLC snapshots differ ONLY in timestamp (not a history field).
	# The fault seq must stay constant so the PLC fields are the sole focus.
	for i in range(0, 20):
		var d := _snap("NORMAL", false, false, "UNKNOWN", "NONE", 200)
		d["plc_data_available"] = true
		d["plc_state"] = "APPROACH"
		d["completed_cycles"] = 3
		d["current_cycle"] = 4
		_feed(d)
	_ck(_ui._history.size() == 1, "identical PLC snapshots add NO history entries")

	var plc2 := _snap("NORMAL", false, false, "UNKNOWN", "NONE", 200)
	plc2["plc_data_available"] = true
	plc2["plc_state"] = "GRIP"
	plc2["completed_cycles"] = 3
	plc2["current_cycle"] = 4
	_feed(plc2)
	_ck(_ui._history.size() == 2, "PLC state change creates a timeline entry")
	var t2: String = _ui._history[0]["text"]
	_ck(t2.contains("plc_state") and t2.contains("->"), "timeline records the PLC state transition")

	var plc3 := _snap("NORMAL", false, false, "UNKNOWN", "NONE", 200)
	plc3["plc_data_available"] = true
	plc3["plc_state"] = "RELEASE"
	plc3["completed_cycles"] = 4
	plc3["current_cycle"] = 5
	_feed(plc3)
	_ck(_ui._history.size() == 3, "completed-cycle change creates a timeline entry")
	var t3: String = _ui._history[0]["text"]
	_ck(t3.contains("completed_cycles") and t3.contains("->"), "timeline records the completed-cycle transition")

	# --- read-only guarantee ------------------------------------------------
	var src := FileAccess.get_file_as_string("res://bridge_client.gd")
	var forbidden: PackedStringArray = PackedStringArray([
		"put_data(", "put_packet(", "put_utf8_string(", "send(", ".send", "send_bytes",
	])
	var clean := true
	for tok in forbidden:
		if src.contains(tok):
			clean = false
			print("  forbidden token: ", tok)
	_ck(clean, "bridge client contains NO socket writes")
	_ck(src.contains("StreamPeerTCP") and src.contains("poll()"), "main-thread StreamPeerTCP polling preserved")
	_ck(src.contains("_schedule_backoff"), "automatic reconnect preserved")

	# --- timeline label -----------------------------------------------------
	_ck(_find_label(_ui, "OBSERVED STATE CHANGES — sampled telemetry, not a complete event log"),
		"timeline panel carries the exact required label")

func _find_label(node: Node, needle: String) -> bool:
	if node is Label and (node as Label).text == needle:
		return true
	for c in node.get_children():
		if _find_label(c, needle):
			return true
	return false
