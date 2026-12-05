extends SceneTree
## Screenshot harness (TEST ONLY): feeds SYNTHETIC snapshots to the cockpit to
## render the live-state UI offline.  Not telemetry; never used at runtime.
var m
var step := 0
var ts := 100000
func _initialize():
	m = load("res://main.tscn").instantiate()
	root.add_child(m)
func _snap(over := {}) -> Dictionary:
	var states := ["IDLE","APPROACH","GRIP","LIFT","CARRY","PLACE","RELEASE","RETURN"]
	var d := {"timestamp": ts, "stale": false, "protective_state": "NORMAL", "fault_active": false,
		"active_fault_seq": 0, "highest_fault_seq": 0, "condition_cleared": true, "actuator_result": "UNKNOWN",
		"pending_cmd": "NONE", "pending_cmd_seq": 0, "plc_data_available": true,
		"plc_state": states[(ts / 500) % 8], "completed_cycles": 3, "current_cycle": 4, "plc_snapshot_timestamp": ts - 20}
	for k in over.keys(): d[k] = over[k]
	return d
func _process(_dt: float) -> bool:
	step += 1
	if step == 3:
		m._on_status_changed(BridgeClient.Status.CONNECTED, "")
	if step >= 4 and step < 64:
		ts += 100
		m._on_snapshot(_snap())
	if step == 64:
		ts += 2600
		m._on_snapshot(_snap())
		ts += 100
		m._on_snapshot(_snap({"stale": true}))
	if step == 70:
		var img := root.get_viewport().get_texture().get_image()
		img.save_png("/home/claude/cockpit_live.png")
		print("SHOT saved")
		quit(0)
		return true
	return false
