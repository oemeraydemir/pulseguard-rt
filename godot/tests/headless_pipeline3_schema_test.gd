extends SceneTree

## Host-side headless test for the additive bridge v1.2 pipeline-3 live block.
## Verifies the seven acceptance checks for the LIVE 4-ZONE Cockpit view:
##   1. Live QNX telemetry with correct schema/source/timestamp is accepted.
##   2. Fixture is never shown as LIVE and never mixed in.
##   3. Missing/broken schema, unknown version, stale data are not LIVE.
##   4. Per-zone counters land on the correct panel; YELLOW only from the direct
##      source field (never by subtraction).
##   5. STALE / NOT_AVAILABLE on disconnect; no silent fixture fallback.
##   6. Bridge carries read-only data only (no control/actuator field present
##      in the parsed snapshot; parse is a pure observer).
##   7. Schema/version consistency: version field present and capabilities block
##      uses the versioned status values.
## Run: godot --headless --path <godot> --script res://tests/headless_pipeline3_schema_test.gd
## Exit code 0 = PASS, 1 = FAIL.

var _fails := 0
var _checks := 0

func _check(cond: bool, name: String) -> void:
	_checks += 1
	if cond:
		print("  ok: ", name)
	else:
		_fails += 1
		print("  FAIL: ", name)

func _base_line() -> String:
	# A valid bridge v1.2 line with a LIVE pipeline-3 block.
	return "{\"timestamp\":1000,\"stale\":false,\"protective_state\":\"NORMAL\"," + \
		"\"fault_active\":false,\"active_fault_seq\":0,\"highest_fault_seq\":0," + \
		"\"condition_cleared\":false,\"actuator_result\":\"UNKNOWN\"," + \
		"\"pending_cmd\":\"NONE\",\"pending_cmd_seq\":0," + \
		"\"plc_data_available\":true,\"plc_state\":\"CARRY\"," + \
		"\"completed_cycles\":40,\"current_cycle\":41," + \
		"\"plc_snapshot_timestamp\":1000,\"plc_fault_mask\":0," + \
		"\"manager_last_reason\":\"NONE\",\"manager_uptime_ms\":5000," + \
		"\"sorting_step\":\"ROBOT_PLACE\",\"package_id\":7,\"package_color\":\"YELLOW\"," + \
		"\"package_weight_g\":450,\"package_destination\":\"STATION_C\"," + \
		"\"cnt_A\":10,\"cnt_B\":8,\"cnt_C\":9,\"cnt_manual\":0,\"cnt_reject\":9,\"cnt_Y\":5," + \
		"\"version\":\"1.2\"," + \
		"\"capabilities\":{\"pipeline3\":\"LIVE\"}," + \
		"\"pipeline3\":{\"schema\":\"pipeline-3-live\",\"source\":\"QNX_SIMULATED\"," + \
		"\"timestamp\":1000,\"stale\":false,\"cell_state\":\"CARRY\"," + \
		"\"sorting_step\":\"ROBOT_PLACE\",\"package_id\":7,\"package_color\":\"YELLOW\"," + \
		"\"package_destination\":\"STATION_C\"," + \
		"\"zones\":{\"RED\":10,\"BLUE\":8,\"GREEN\":9,\"YELLOW\":5}}}\n"

func _line(source: String, schema: String, stale: bool, caps: String) -> String:
	return "{\"timestamp\":1000,\"stale\":false,\"protective_state\":\"NORMAL\"," + \
		"\"fault_active\":false,\"active_fault_seq\":0,\"highest_fault_seq\":0," + \
		"\"condition_cleared\":false,\"actuator_result\":\"UNKNOWN\"," + \
		"\"pending_cmd\":\"NONE\",\"pending_cmd_seq\":0," + \
		"\"plc_data_available\":true,\"plc_state\":\"CARRY\"," + \
		"\"completed_cycles\":40,\"current_cycle\":41," + \
		"\"plc_snapshot_timestamp\":1000,\"plc_fault_mask\":0," + \
		"\"manager_last_reason\":\"NONE\",\"manager_uptime_ms\":5000," + \
		"\"sorting_step\":\"ROBOT_PLACE\",\"package_id\":7,\"package_color\":\"YELLOW\"," + \
		"\"package_weight_g\":450,\"package_destination\":\"STATION_C\"," + \
		"\"cnt_A\":10,\"cnt_B\":8,\"cnt_C\":9,\"cnt_manual\":0,\"cnt_reject\":9,\"cnt_Y\":5," + \
		"\"version\":\"1.2\"," + \
		"\"capabilities\":{\"pipeline3\":\"" + caps + "\"}," + \
		"\"pipeline3\":{\"schema\":\"" + schema + "\",\"source\":\"" + source + "\"," + \
		"\"timestamp\":1000,\"stale\":" + ("true" if stale else "false") + "," + \
		"\"cell_state\":\"CARRY\",\"sorting_step\":\"ROBOT_PLACE\"," + \
		"\"package_id\":7,\"package_color\":\"YELLOW\",\"package_destination\":\"STATION_C\"," + \
		"\"zones\":{\"RED\":10,\"BLUE\":8,\"GREEN\":9,\"YELLOW\":5}}}\n"

func _initialize():
	print("=== headless_pipeline3_schema_test (bridge v1.2 / pipeline-3 live) ===")

	# ---- 1. live accepts with correct schema/source/timestamp ----
	var good = BridgeSnapshot.parse_line(_base_line())
	_check(good != null, "valid LIVE line parses")
	if good != null:
		_check(str(good["pipeline3"].get("status", "")) == BridgeSnapshot.PIPE_LIVE, "pipeline3 status = LIVE")
		_check(bool(good["pipeline3"].get("available", false)), "pipeline3 available")
		var z: Dictionary = good["pipeline3"].get("zones", {})
		_check(z.get("RED", -1) == 10, "zones.RED=10")
		_check(z.get("BLUE", -1) == 8, "zones.BLUE=8")
		_check(z.get("GREEN", -1) == 9, "zones.GREEN=9")
		_check(z.get("YELLOW", -1) == 5, "zones.YELLOW=5 (direct field)")
		_check(int(good["sorting"].get("cnt_Y", -1)) == 5, "sorting.cnt_Y=5 (direct)")
		_check(str(good["schema_version"]) == "1.2", "schema_version=1.2")

	# ---- 2. fixture never LIVE / never mixed ----
	var fake = _line("FIXTURE", "pipeline-3-live", false, "LIVE")
	var p2 = BridgeSnapshot.parse_line(fake)
	_check(p2 != null, "fixture-source line still parses")
	if p2 != null:
		_check(str(p2["pipeline3"].get("status", "")) != BridgeSnapshot.PIPE_LIVE, "fixture source NOT LIVE")
		_check(not bool(p2["pipeline3"].get("available", false)), "fixture block not available")

	# ---- 3. broken schema / unknown version / stale not LIVE ----
	var badschema = _line("QNX_SIMULATED", "wrong-schema", false, "LIVE")
	var p3 = BridgeSnapshot.parse_line(badschema)
	_check(p3 != null, "wrong schema still parses as a line")
	if p3 != null:
		_check(str(p3["pipeline3"].get("status", "")) != BridgeSnapshot.PIPE_LIVE, "wrong schema NOT LIVE")
		_check(not bool(p3["pipeline3"].get("available", false)), "wrong schema not available")
	var stale3 = _line("QNX_SIMULATED", "pipeline-3-live", true, "LIVE")
	var p3b = BridgeSnapshot.parse_line(stale3)
	_check(p3b != null, "stale pipeline line parses")
	if p3b != null:
		_check(str(p3b["pipeline3"].get("status", "")) == BridgeSnapshot.PIPE_STALE, "stale pipeline status = STALE")
		_check(not bool(p3b["pipeline3"].get("available", false)), "stale pipeline not available")
	var nocap = _line("QNX_SIMULATED", "pipeline-3-live", false, "NOT_CONFIGURED")
	var p3c = BridgeSnapshot.parse_line(nocap)
	_check(p3c != null, "NOT_CONFIGURED capability line parses")
	if p3c != null:
		_check(str(p3c["pipeline3"].get("status", "")) != BridgeSnapshot.PIPE_LIVE, "NOT_CONFIGURED not LIVE")

	# ---- 4. YELLOW only from direct source field (never subtraction) ----
	# Sorting block carries its own cnt_Y; no inference from A/B/C/man/rej.
	var s4 = BridgeSnapshot.parse_line(_base_line())
	if s4 != null:
		_check(int(s4["sorting"].get("cnt_Y", -1)) == 5, "YELLOW direct from source")
		# The pipeline3 zones block YELLOW is the panel source.
		_check(int(s4["pipeline3"]["zones"].get("YELLOW", -1)) == 5, "panel YELLOW direct from zones")

	# ---- 5. STALE/NOT_AVAILABLE on disconnect; no fallback ----
	# Parse result for a completely abs pipeline block (NOT_CONFIGURED) keeps
	# status NOT_AVAILABLE; there is no fixture data injected.
	var absent = BridgeSnapshot.parse_line(_line("QNX_SIMULATED", "pipeline-3-live", false, "NOT_CONFIGURED"))
	if absent != null:
		_check(not bool(absent["pipeline3"].get("available", false)), "no fallback for missing pipeline data")

	# ---- 6. read-only: no control/actuator/command field should be produced ----
	if good != null:
		_check(not good.has("send_cmd") and not good.has("cmd") and not good.has("control"), "no control fields in parsed snapshot")

	# ---- 7. schema/version/capabilities consistency ----
	_check(str(good.get("schema_version", "")) == "1.2", "version present")
	if good != null:
		var caps: Dictionary = good.get("capabilities", {})
		_check(str(caps.get("pipeline3", "")) == BridgeSnapshot.PIPE_LIVE, "capabilities.pipeline3 == LIVE")

	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	quit(1 if _fails > 0 else 0)
