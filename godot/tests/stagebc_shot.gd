extends SceneTree
## Renders the full cockpit with SYNTHETIC snapshots to PNG for HUMAN visual review.
## The data is test-generated (no QNX); the picture proves layout only.
## Usage: xvfb-run -a godot --rendering-driver opengl3 --path godot --script res://tests/stagebc_shot.gd -- OUT_DIR
var _ui = null
var _out := "/tmp/stagebc_shots"
var _frame := 0
var _ts := 8000
var _scenario := 0
const SCENARIOS := ["live_normal", "plc_fault", "protective_stop", "stale", "disconnected"]

func _snap(extra := {}) -> Dictionary:
	_ts += 100
	var d := {
		"timestamp": _ts, "stale": false, "protective_state": "NORMAL", "fault_active": false,
		"active_fault_seq": 0, "highest_fault_seq": 0, "condition_cleared": false,
		"actuator_result": "UNKNOWN", "pending_cmd": "NONE", "pending_cmd_seq": 0,
		"plc_data_available": true, "plc_state": "CARRY", "completed_cycles": 3, "current_cycle": 4,
		"plc_snapshot_timestamp": _ts, "plc_fault_mask": 0, "manager_last_reason": "NONE",
		"manager_uptime_ms": _ts,
	}
	for k in extra:
		d[k] = extra[k]
	return d

func _initialize():
	var a := OS.get_cmdline_user_args()
	if a.size() > 0:
		_out = a[0]
	DirAccess.make_dir_recursive_absolute(_out)
	_ui = load("res://main.tscn").instantiate()
	root.add_child(_ui)
	root.size = Vector2i(1600, 900)

func _prime() -> void:
	# Re-seed health/detector with synthetic samples spaced 100 ms apart that END
	# at the current local time, so ages/baseline in the picture are realistic.
	var now := Time.get_ticks_msec()
	_ui._on_status_changed(BridgeClient.Status.CONNECTED, "synthetic")
	_ui._health = DeviceHealth.new()
	_ui._detector = AnomalyDetector.new()
	_ui._health.on_link(true, now)
	for i in range(45):
		var t := now - (45 - i) * 100
		var s := _snap()
		_ui._health.observe(s, t)
		_ui._detector.observe_sample(t, s)

func _feed_for(n: String) -> void:
	_ui._detector.reset_continuity()   # harness frames are slow: spacing here is not a measurement
	match n:
		"plc_fault":
			_ui._on_snapshot(_snap({"plc_state": "STOPPED", "plc_fault_mask": 0x02}))
		"protective_stop":
			_ui._on_snapshot(_snap({"protective_state": "SAFE_STATE_ACTIVE", "fault_active": true, "active_fault_seq": 1, "highest_fault_seq": 1, "plc_state": "STOPPED", "actuator_result": "UNKNOWN", "pending_cmd": "SAFE_STOP", "pending_cmd_seq": 1}))
		"stale":
			_ui._on_snapshot(_snap({"stale": true}))
		"disconnected":
			_ui._on_snapshot(_snap())
			_ui._on_status_changed(BridgeClient.Status.DISCONNECTED, "synthetic loss")
		_:
			_ui._on_snapshot(_snap())

func _process(_dt: float) -> bool:
	_frame += 1
	if _frame == 1:
		_prime()
		_feed_for(SCENARIOS[_scenario])
	elif _frame == 38:
		if SCENARIOS[_scenario] != "disconnected":
			_feed_for(SCENARIOS[_scenario])    # keep the link fresh right before the capture
		_ui._refresh_diag_views()
	elif _frame == 42:
		var img := root.get_texture().get_image()
		var p := "%s/cockpit_%s.png" % [_out, SCENARIOS[_scenario]]
		img.save_png(p)
		print("SHOT ", p, " ", img.get_size())
		_scenario += 1
		_frame = 0
		if _scenario >= SCENARIOS.size():
			quit(0)
		else:
			_ui.queue_free()
			_ui = load("res://main.tscn").instantiate()
			root.add_child(_ui)
	return false
