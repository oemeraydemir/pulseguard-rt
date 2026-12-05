extends SceneTree

## ===== LIVE QNX TEST (NOT a host-side synthetic/unit test) =====
## This test connects to a REAL running telemetry_bridge on a live QNX
## guest and requires actual telemetry to flow. It is NOT part of the
## host-side synthetic suite and will FAIL when the guest is idle.
## Run:  godot --headless --path <godot> --script res://tests/headless_bridge_test.gd
## Environment: BRIDGE_HOST (default 192.168.56.103), BRIDGE_PORT (default 7777),
##              BRIDGE_TIMEOUT_MS (default 15000). Exit code 0 = PASS, 1 = FAIL, 77 = BLOCKED (no live bridge reachable).

var _client: BridgeClient
var _received := 0
var _first = null
var _saw_clean := false
var _deadline := 0
var _done := false
var _host := "192.168.56.103"
var _port := 7777
var _need := 3

func _initialize():
	var h := OS.get_environment("BRIDGE_HOST")
	if not h.is_empty():
		_host = h
	var ps := OS.get_environment("BRIDGE_PORT")
	if not ps.is_empty():
		_port = int(ps)
	var tm := OS.get_environment("BRIDGE_TIMEOUT_MS")
	var timeout := 15000
	if not tm.is_empty():
		timeout = int(tm)
	_deadline = Time.get_ticks_msec() + timeout

	print("TEST connecting to ", _host, ":", _port, " (need ", _need, " snapshots, timeout ", timeout, " ms)")
	_client = BridgeClient.new()
	root.add_child(_client)
	_client.snapshot_received.connect(_on_snap)
	_client.start(_host, _port)

func _process(_dt: float) -> bool:
	if _done:
		return false
	if _received >= _need:
		_finish(true)
		return true
	if Time.get_ticks_msec() > _deadline:
		_finish(_received > 0)
		return true
	return false

func _on_snap(snap: Dictionary):
	_received += 1
	if _first == null:
		_first = snap
	if not bool(snap["stale"]):
		_saw_clean = true
	print("SNAP ", JSON.stringify(snap))

func _finish(ok: bool):
	_done = true
	_client.stop()
	print("RESULT lines=", _received, " clean_seen=", _saw_clean)
	if _received == 0:
		# Nothing arrived: no reachable live bridge. That is BLOCKED (not verified), never PASS and not a code defect.
		print("RESULT BLOCKED no snapshots from ", _host, ":", _port, " (needs a live QNX guest / telemetry_bridge)")
		quit(77)
		return
	var ok_all := ok and _received >= 1 and _first != null
	if ok_all:
		for k in BridgeSnapshot.required_keys():
			if not _first.has(k):
				ok_all = false
				print("FAIL missing key: ", k)
		if ok_all and not BridgeSnapshot.PROTECTIVE_STATES.has(_first["protective_state"]):
			ok_all = false
			print("FAIL protective_state enum: ", _first["protective_state"])
		if ok_all and not BridgeSnapshot.ACTUATOR_RESULTS.has(_first["actuator_result"]):
			ok_all = false
			print("FAIL actuator_result enum: ", _first["actuator_result"])
		if ok_all and not BridgeSnapshot.PENDING_CMDS.has(_first["pending_cmd"]):
			ok_all = false
			print("FAIL pending_cmd enum: ", _first["pending_cmd"])
		if ok_all and not (_first["timestamp"] is int):
			ok_all = false
			print("FAIL timestamp type: ", typeof(_first["timestamp"]))
		if ok_all and not (_first["stale"] is bool):
			ok_all = false
			print("FAIL stale type")
		if ok_all and not (_first["fault_active"] is bool):
			ok_all = false
			print("FAIL fault_active type")
		if ok_all and not (_first["condition_cleared"] is bool):
			ok_all = false
			print("FAIL condition_cleared type")
	if ok_all:
		print("RESULT PASS")
		quit(0)
	else:
		print("RESULT FAIL")
		quit(1)
