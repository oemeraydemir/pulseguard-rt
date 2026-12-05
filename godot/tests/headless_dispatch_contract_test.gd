extends SceneTree

## Targeted regression for the four-robot Dispatch/Cockpit contract.
## Run:
##   Godot_v4.7.2... --headless --path godot \
##     --script res://tests/headless_dispatch_contract_test.gd --quit-after 600 -- RESULT_FILE
## Checks only in-scope facts:
##  - active fixture is pipeline-3 and contains the full robot step set
##  - Dispatch summary is a read-back of the SAME applied fixture row
##  - Cockpit Overview summary is the same signal payload (not a second model)
##  - LIVE cockpit mode does not relabel fixture packages as live
##  - BridgeSnapshot pipeline3 capability states are distinct and never invented

const FIXTURE := "res://fixtures/pipeline_fixture.jsonl"
const ZONE_NAMES := ["ZONE_R", "ZONE_B", "ZONE_G", "ZONE_Y"]
const ZONE_COLORS := ["RED", "BLUE", "GREEN", "YELLOW"]

var _shell: Control
var _rows: Array = []
var _frames := 0
var _done := false
var _result := ""
var _fails := 0
var _checks := 0

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_result = args[0]
	var f := FileAccess.open(FIXTURE, FileAccess.READ)
	if f == null:
		_ck(false, "active pipeline fixture opens")
		_finish()
		return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if not line.is_empty():
			_rows.append(JSON.parse_string(line))
	f.close()
	var ps = load("res://cockpit/cockpit_shell.tscn")
	if ps == null:
		_ck(false, "cockpit shell scene loads")
		_finish()
		return
	_shell = ps.instantiate()
	root.add_child(_shell)

func _ck(ok: bool, name: String) -> void:
	_checks += 1
	if ok:
		print("PASS  ", name)
	else:
		_fails += 1
		print("FAIL  ", name)

func _is_num(value) -> bool:
	return value is int or value is float

func _write(s: String) -> void:
	print("DISPATCH_CONTRACT " + s)
	if _result != "":
		var out := FileAccess.open(_result, FileAccess.WRITE)
		if out != null:
			out.store_string(s + "\n")
			out.close()

func _base_snapshot() -> Dictionary:
	return {
		"timestamp": 1, "stale": false, "protective_state": "NORMAL",
		"fault_active": false, "active_fault_seq": 0, "highest_fault_seq": 0,
		"condition_cleared": true, "actuator_result": "UNKNOWN",
		"pending_cmd": "NONE", "pending_cmd_seq": 0, "version": "1.1",
	}

func _parse(d: Dictionary):
	return BridgeSnapshot.parse_line(JSON.stringify(d))

func _check_bridge() -> void:
	var d := _base_snapshot()
	d["capabilities"] = {"pipeline3": "NOT_CONFIGURED"}
	var s = _parse(d)
	_ck(s != null and str(s["capabilities"]["pipeline3"]) == "NOT_CONFIGURED", "bridge declares pipeline3 NOT_CONFIGURED")
	_ck(s != null and not bool(s["pipeline3"]["available"]) and str(s["pipeline3"]["status"]) == "NOT_AVAILABLE",
		"NOT_CONFIGURED produces no live pipeline3 data")

	d = _base_snapshot()
	d["capabilities"] = {"pipeline3": 7}
	s = _parse(d)
	_ck(s != null and not bool(s["pipeline3"]["available"]), "malformed capability never becomes live")

	d = _base_snapshot()
	d["capabilities"] = {"pipeline3": "LIVE"}
	s = _parse(d)
	_ck(s != null and not bool(s["pipeline3"]["available"]) and str(s["pipeline3"]["status"]) == "NOT_AVAILABLE",
		"LIVE declaration without a block stays NOT_AVAILABLE")

	d = _base_snapshot()
	d["capabilities"] = {"pipeline3": "LIVE"}
	d["pipeline3"] = {"schema": "wrong", "source": "QNX", "stale": false}
	s = _parse(d)
	_ck(s != null and str(s["pipeline3"]["status"]) == "UNSUPPORTED", "unsupported pipeline3 schema is distinct")

	d = _base_snapshot()
	d["capabilities"] = {"pipeline3": "LIVE"}
	d["pipeline3"] = {"schema": "pipeline-3-live", "source": "QNX_SIMULATED", "stale": false, "t_ms": 77}
	s = _parse(d)
	_ck(s != null and bool(s["pipeline3"]["available"]) and int(s["pipeline3"]["t_ms"]) == 77,
		"valid declared producer block is copied without serial-model mapping")

	d = _base_snapshot()
	d["stale"] = true
	d["capabilities"] = {"pipeline3": "LIVE"}
	d["pipeline3"] = {"schema": "pipeline-3-live", "source": "QNX_SIMULATED", "stale": false, "t_ms": 77}
	s = _parse(d)
	_ck(s != null and not bool(s["pipeline3"]["available"]) and str(s["pipeline3"]["status"]) == "STALE",
		"stale bridge snapshot is not live pipeline data")

	_ck(BridgeSnapshot.parse_line("{not json") == null, "malformed bridge line rejected")

func _check_fixture() -> void:
	_ck(not _rows.is_empty(), "active fixture has rows")
	if _rows.is_empty():
		return
	_ck(str(_rows[0].get("schema", "")) == "pipeline-3", "active fixture schema is pipeline-3")
	_check_fixture_decisions()
	var seen := {}
	for r in _rows:
		var steps: Array = r.get("zones", {}).get("rstep", [])
		for st in steps:
			seen[str(st)] = true
	# RELEASE and RETURN are sorting_plc.h serial-model states not present in
	# sorting_pipeline.h (pipeline model robot cycle ends at DESTINATION_VERIFY
	# -> IDLE; ownership passes directly to AMR cargo). Their absence is correct.
	for required in ["ROBOT_APPROACH", "ROBOT_GRIP", "ROBOT_LIFT", "ROBOT_TRANSFER",
			"ROBOT_PLACE", "DESTINATION_VERIFY"]:
		_ck(seen.has(required), "fixture exercises robot step " + required)
	_ck(not seen.has("RELEASE"), "fixture correctly has no RELEASE step (pipeline model)")
	_ck(not seen.has("RETURN"), "fixture correctly has no RETURN step (pipeline model)")

func _check_fixture_decisions() -> void:
	var saw_quality := false
	var saw_id_quarantine := false
	var saw_inspection_hold := false
	var saw_manifest_colour_mismatch := false
	var fixture_source_ok := true
	var counters_ok := true
	var simulated_evidence_ok := true
	var sensor_records_ok := true
	var routing_ok := true
	var reason_ok := true
	var reject_occupancy_ok := true
	for r in _rows:
		fixture_source_ok = fixture_source_ok and str(r.get("source", "")) == "FIXTURE"
		counters_ok = counters_ok and (
			int(r.get("reject", -1)) == int(r.get("quality_reject", -2))
			+ int(r.get("id_quarantine", -2)) + int(r.get("inspection_hold", -2))
			+ int(r.get("sensor_fault", -2)) + int(r.get("stale_data", -2))
			+ int(r.get("resume_reject", -2)))
		var reject_packages := 0
		var quality_entries := 0
		var id_entries := 0
		var hold_entries := 0
		var fault_entries := 0
		var stale_entries := 0
		var resume_entries := 0
		for p in r.get("packages", []):
			simulated_evidence_ok = simulated_evidence_ok and str(p.get("evidence", "")) == "SIMULATED"
			sensor_records_ok = sensor_records_ok and str(p.get("sensor_source", "")) == "SIMULATED"
			var sensor_results = p.get("sensors", {})
			sensor_records_ok = sensor_records_ok and (
				sensor_results is Dictionary
				and sensor_results.has("id") and sensor_results.has("weight")
				and sensor_results.has("deformation"))
			if sensor_results is Dictionary:
				for sensor_name in ["id", "weight", "deformation"]:
					var sample = sensor_results.get(sensor_name, {})
					sensor_records_ok = sensor_records_ok and (
						sample is Dictionary
						and int(sample.get("package_id", -1)) == int(p.get("id", -2))
						and int(sample.get("sequence", 0)) > 0
						and _is_num(sample.get("timestamp_ms", null))
						and _is_num(sample.get("valid_until_ms", null))
						and str(sample.get("source", "")) == "SIMULATED")
			var loc := str(p.get("loc", ""))
			var reason := str(p.get("reason", ""))
			if loc == "REJECT":
				reject_packages += 1
				reason_ok = reason_ok and str(p.get("decision", "")) == "REJECT"
				if reason == "QUALITY_REJECT":
					saw_quality = true
					quality_entries += 1
					reason_ok = reason_ok and (
						str(p.get("id_check", "")) == "PASS"
						and (str(p.get("weight_check", "")) == "FAIL"
						or str(p.get("deformation_check", "")) == "FAIL"))
				elif reason == "ID_TRACEABILITY_QUARANTINE":
					saw_id_quarantine = true
					id_entries += 1
					reason_ok = reason_ok and str(p.get("id_check", "")) != "PASS"
				elif reason == "INSPECTION_HOLD":
					saw_inspection_hold = true
					hold_entries += 1
					reason_ok = reason_ok and (
						str(p.get("id_check", "")) == "PASS"
						and (str(p.get("weight_check", "")) in ["MISSING", "INVALID"]
						or str(p.get("deformation_check", "")) in ["MISSING", "INVALID"]))
				elif reason == "SENSOR_FAULT_HOLD":
					fault_entries += 1
					reason_ok = reason_ok and sensor_results is Dictionary
				elif reason == "STALE_DATA_HOLD":
					stale_entries += 1
					reason_ok = reason_ok and sensor_results is Dictionary
				else:
					resume_entries += 1
					reason_ok = reason_ok and reason == "RESUME_FALLBACK"
			elif loc in ["LANE", "HAND", "CARGO"]:
				var zone := int(p.get("zone", -1))
				var valid_zone := zone >= 0 and zone < ZONE_NAMES.size()
				routing_ok = routing_ok and valid_zone
				if not valid_zone:
					continue
				routing_ok = routing_ok and (
					str(p.get("dest", "")) == ZONE_NAMES[zone]
					and str(p.get("decision", "")) == ZONE_NAMES[zone]
					and str(p.get("id_check", "")) == "PASS"
					and str(p.get("weight_check", "")) == "PASS"
					and str(p.get("deformation_check", "")) == "PASS"
					and reason == "NONE")
				routing_ok = routing_ok and int(p.get("decision_t_ms", -1)) >= 0
				if str(p.get("color", "")) != ZONE_COLORS[zone]:
					saw_manifest_colour_mismatch = true
		reject_occupancy_ok = reject_occupancy_ok and reject_packages == int(r.get("reject", -1))
		reject_occupancy_ok = reject_occupancy_ok and (
			quality_entries == int(r.get("quality_reject", -1))
			and id_entries == int(r.get("id_quarantine", -1))
			and hold_entries == int(r.get("inspection_hold", -1))
			and fault_entries == int(r.get("sensor_fault", -1))
			and stale_entries == int(r.get("stale_data", -1))
			and resume_entries == int(r.get("resume_reject", -1)))
	_ck(fixture_source_ok, "every active fixture row is explicitly FIXTURE")
	_ck(counters_ok, "reject reason counters sum to the shared reject count")
	_ck(simulated_evidence_ok, "fixture packages are explicitly SIMULATED")
	_ck(sensor_records_ok, "each package carries correlated ID, weight and deformation samples with source/sequence/freshness")
	_ck(routing_ok, "shipments require PASS checks and follow manifest targets")
	_ck(reason_ok, "shared reject entries retain valid decision reasons")
	_ck(reject_occupancy_ok, "shared reject-buffer contents match the reject counter")
	_ck(saw_quality, "fixture covers QUALITY_REJECT")
	_ck(saw_id_quarantine, "fixture covers ID/TRACEABILITY quarantine")
	_ck(saw_inspection_hold, "fixture covers INSPECTION_HOLD")
	_ck(saw_manifest_colour_mismatch, "all-PASS colour mismatch still follows manifest zone")

func _check_dispatch_contract() -> void:
	var row: Dictionary = {}
	for candidate in _rows:
		if bool(candidate.get("stopped", false)):
			row = candidate
			break
	if row.is_empty():
		_ck(false, "fixture has representative stopped row")
		return
	var dc = _shell._dispatch
	if dc == null or not is_instance_valid(dc) or not dc.has_method("apply_row"):
		_ck(false, "DispatchCell instance present")
		return
	_ck(true, "DispatchCell instance present")
	# Four-arm default: the 3D cell is the four-arm Digital Twin (live/replay only);
	# fixture playback is an explicit opt-in, so a legacy fixture row must NOT be
	# silently applied while four-arm mode is active.
	_ck(dc.four_arm_mode() != "FIXTURE", "dispatch cell defaults to four-arm mode (not FIXTURE)")
	var pre_sum: Dictionary = dc.summary()
	dc.apply_row(row)
	_ck(int(dc.summary().get("t_ms", -1)) == int(pre_sum.get("t_ms", -1)),
		"four-arm mode does not silently apply legacy fixture rows")
	# Supported legacy path: leave four-arm (the FIXTURE opt-in / leave_four_arm_mode).
	dc.leave_four_arm_mode()
	_ck(dc.four_arm_mode() == "FIXTURE", "legacy path: leaving four-arm yields FIXTURE mode")
	dc.autoplay = false
	dc.apply_row(row)
	dc._refresh_ui()   # drives state_updated -> cockpit _dispatch_summary in a valid tree
	var sm: Dictionary = dc.summary()
	_ck(str(sm.get("source", "")) == "FIXTURE", "Dispatch summary source is FIXTURE")
	_ck(int(sm.get("t_ms", -1)) == int(row.get("t_ms", -2)), "summary uses the applied fixture row t_ms")
	_ck(int(sm.get("completed", -1)) == int(row.get("completed", -2)), "summary uses the applied fixture completed count")
	_ck(str(sm.get("dws_step", "")) == str(row.get("dws_step", "")), "summary uses the applied fixture DWS step")
	_ck(bool(sm.get("stopped", false)) == bool(row.get("stopped", false)), "SAFE_STOP row stays frozen in summary")
	_ck("SIMULATED SAFE_STOP" in dc._prot.text,
		"stopped fixture is identified as a simulated SAFE_STOP")
	var row_packages: Array = row.get("packages", [])
	var summary_packages: Array = sm.get("packages", [])
	var package_transfer_ok := false
	if not row_packages.is_empty():
		var source_pkg: Dictionary = row_packages[0]
		for summary_pkg in summary_packages:
			if int(summary_pkg.get("id", -1)) == int(source_pkg.get("id", -2)):
				package_transfer_ok = (
					str(summary_pkg.get("loc", "")) == str(source_pkg.get("loc", ""))
					and str(summary_pkg.get("reason", "")) == str(source_pkg.get("reason", ""))
					and str(summary_pkg.get("sensor_source", "")) == "SIMULATED"
					and summary_pkg.get("sensors", {}) == source_pkg.get("sensors", {}))
				break
	_ck(package_transfer_ok, "Dispatch summary preserves package ID, location, reason and sensor provenance")
	var cs: Dictionary = _shell._dispatch_summary
	_ck(not cs.is_empty() and int(cs.get("t_ms", -1)) == int(row.get("t_ms", -2)),
		"Cockpit summary is the same Dispatch signal payload")
	_shell._set_mode("LIVE")
	_ck(str(dc.summary().get("source", "")) == "FIXTURE", "LIVE cockpit mode does not relabel fixture packages")
	_ck("NOT_AVAILABLE" in str(dc._ctx.text), "Dispatch states that live pipeline data is NOT_AVAILABLE")
	_ck("pipeline3: NOT_CONFIGURED" in dc._iot.text
		and "QNX Hypervisor: NOT_CONFIGURED" in dc._iot.text,
		"Dispatch status panel distinguishes unconfigured live data and Hypervisor")
	_shell._set_mode("FIXTURE")
	_check_shared_reject_buffer(dc)
	_check_visual_layout(dc)
	_check_manual_buffer(dc)
	_ck(dc.VIEWS.has("REJECT") and dc.VIEWS.has("FLEET")
		and dc.VIEWS.has("ZONE_RED") and dc.VIEWS.has("ZONE_BLUE")
		and dc.VIEWS.has("ZONE_GREEN") and dc.VIEWS.has("ZONE_YELLOW"),
		"shared reject, AMR fleet and four individual zone camera views are available")
	_ck(dc.STORE_XYZ.size() == 4 and dc.AMR_XYZ.size() == 4
		and dc.STORE_XYZ[0].x - 0.9 - dc.AMR_XYZ[0].x >= 3.5,
		"four-zone AMR transfer aisle provides at least 3.5 m of painted route")

func _check_shared_reject_buffer(dc: Control) -> void:
	var row := {
		"schema": "pipeline-3", "t_ms": 2000, "stopped": false,
		"completed": 2, "ids": 2, "manual": 0, "reject": 2, "interrupted": 0,
		"dws_step": "IDLE",
		"packages": [
			{"id": 910001, "loc": "REJECT", "zone": 0, "color": "RED", "dest": "REJECT"},
			{"id": 910002, "loc": "REJECT", "zone": 3, "color": "YELLOW", "dest": "REJECT"},
		],
		"zones": {
			"cnt": [0, 0, 0, 0],
			"amr": ["DOCKED", "DOCKED", "DOCKED", "DOCKED"],
			"rstep": ["IDLE", "IDLE", "IDLE", "IDLE"],
			"delivered": [0, 0, 0, 0],
		},
	}
	dc.apply_row(row)
	var red: Node3D = dc._pkg_nodes[910001]
	var yellow: Node3D = dc._pkg_nodes[910002]
	_ck(red.get_parent() == dc._reject_buffer and yellow.get_parent() == dc._reject_buffer,
		"REJECT packages from different zones share the model's global reject buffer")
	_ck(not red.position.is_equal_approx(yellow.position),
		"shared reject-buffer packages occupy distinct stable slots")

func _check_manual_buffer(dc: Control) -> void:
	var package := {
		"id": 910003, "loc": "MANUAL", "zone": -1, "color": "YELLOW",
		"dest": "MANUAL", "reason": "INSPECTION_HOLD",
	}
	var row := {
		"schema": "pipeline-3", "t_ms": 3000, "stopped": false,
		"completed": 1, "ids": 1, "manual": 1, "reject": 0, "interrupted": 0,
		"dws_step": "IDLE", "packages": [package],
		"zones": {
			"cnt": [0, 0, 0, 0],
			"amr": ["DOCKED", "DOCKED", "DOCKED", "DOCKED"],
			"rstep": ["IDLE", "IDLE", "IDLE", "IDLE"],
			"delivered": [0, 0, 0, 0],
		},
	}
	dc.apply_row(row)
	var carton: Node3D = dc._pkg_nodes[910003]
	var expected: Vector3 = dc._manual_slot_position(0, dc._package_visual_size(package))
	_ck(carton.get_parent() == dc._manual_buffer,
		"explicit MANUAL fixture locations parent to the separate inspection table")
	_ck(carton.position.is_equal_approx(expected),
		"explicit MANUAL fixture locations use a measured inspection-table slot")
	_ck("FIXTURE LOCATIONS" in dc._manual_label.text,
		"manual station never claims positions are unavailable when the row supplies them")

func _check_visual_layout(dc: Control) -> void:
	_ck(is_equal_approx(dc._belt_z_from_x_mm(0.0), dc.MAIN_Z1)
		and is_equal_approx(dc._belt_z_from_x_mm(dc.BELT_X_MM_MAX), dc.DWS_Z)
		and is_equal_approx(dc._belt_z_from_x_mm(dc.BELT_X_MM_MAX * 0.5),
			(dc.MAIN_Z1 + dc.DWS_Z) * 0.5),
		"2 m DWS feed maps model x_mm to the full visible infeed belt")

	var package_size: Vector3 = dc._package_visual_size({
		"l_cm": 46, "w_cm": 42, "h_cm": 36,
	})
	_ck(package_size.is_equal_approx(Vector3(0.42, 0.36, 0.46)),
		"carton dimensions follow fixture measurements instead of a fixed cube")
	var smallest_package: Vector3 = dc._package_visual_size({
		"l_cm": 12, "w_cm": 10, "h_cm": 8,
	})
	_ck(smallest_package.is_equal_approx(Vector3(0.10, 0.08, 0.12)),
		"smallest fixture carton retains its measured dimensions")

	var lane_positions: Array[Vector3] = []
	var lane_center: Vector3 = dc.LANE_XYZ[0]
	var lane_no_overlap := true
	for slot in range(dc.ZONE_CAP):
		var position: Vector3 = dc._lane_slot_position(slot, lane_center, package_size)
		for other in lane_positions:
			lane_no_overlap = lane_no_overlap and (
				absf(position.x - other.x) >= package_size.z
				or absf(position.z - other.z) >= package_size.x)
		lane_positions.append(position)
	_ck(lane_positions.size() == dc.ZONE_CAP and lane_no_overlap,
		"lane layout provides eight measured, non-overlapping slots")

	var reject_positions: Array[Vector3] = []
	var reject_no_overlap := true
	for slot in range(10):
		var position: Vector3 = dc._reject_slot_position(slot, package_size)
		for other in reject_positions:
			reject_no_overlap = reject_no_overlap and (
				absf(position.x - other.x) >= package_size.x
				or absf(position.z - other.z) >= package_size.z)
		reject_positions.append(position)
	_ck(dc._reject_buffer.position.is_equal_approx(dc.REJ_XYZ)
		and reject_positions.size() == 10 and reject_no_overlap,
		"one shared reject station is placed at the model's ten-package capacity")

	var cargo_positions: Array[Vector3] = []
	var cargo_no_overlap := true
	for slot in range(dc.AMR_CAP):
		var position: Vector3 = dc._cargo_slot_position(slot, package_size)
		for other in cargo_positions:
			cargo_no_overlap = cargo_no_overlap and (
				absf(position.x - other.x) >= package_size.x
				or absf(position.y - other.y) >= package_size.y)
		cargo_positions.append(position)
	_ck(cargo_positions.size() == dc.AMR_CAP and cargo_no_overlap,
		"AMR deck slots do not overlap cartons")
	var manual_positions: Array[Vector3] = []
	var manual_no_overlap := true
	var manual_on_table := true
	for slot in range(dc.MANUAL_CAP):
		var position: Vector3 = dc._manual_slot_position(slot, package_size)
		manual_on_table = manual_on_table and (
			absf(position.x) + package_size.x * 0.5 <= 1.20
			and absf(position.z) + package_size.z * 0.5 <= 0.65)
		for other in manual_positions:
			manual_no_overlap = manual_no_overlap and (
				absf(position.x - other.x) >= package_size.x
				or absf(position.z - other.z) >= package_size.z)
		manual_positions.append(position)
	_ck(manual_positions.size() == dc.MANUAL_CAP and manual_no_overlap and manual_on_table,
		"manual inspection slots fit the ten-package capacity on the table without overlap")

	var roller := MeshInstance3D.new()
	roller.mesh = CylinderMesh.new()
	dc._world.add_child(roller)
	dc._conveyor_rollers.append(roller)
	var old_row: Dictionary = dc._row
	var old_autoplay: bool = dc.autoplay
	var old_stopped: bool = dc._stopped
	var old_replay_done: bool = dc._replay_done
	dc._row = {"packages": [{"loc": "BELT"}]}
	dc.autoplay = true
	dc._stopped = false
	dc._replay_done = false
	dc._tick_conveyors(0.25)
	var animated_rotation: Vector3 = roller.rotation
	_ck(not animated_rotation.is_equal_approx(Vector3.ZERO),
		"active fixture belt load animates conveyor rollers")
	dc._stopped = true
	var stopped_rotation: Vector3 = roller.rotation
	dc._tick_conveyors(0.25)
	_ck(roller.rotation.is_equal_approx(stopped_rotation),
		"protective stop freezes conveyor roller animation")
	dc._conveyor_rollers.erase(roller)
	dc._row = old_row
	dc.autoplay = old_autoplay
	dc._stopped = old_stopped
	dc._replay_done = old_replay_done
	roller.queue_free()

func _process(_dt: float) -> bool:
	if _done:
		return false
	_frames += 1
	if _frames < 6:
		return false
	_shell.goto_page("dispatch")
	_check_fixture()
	_check_dispatch_contract()
	_check_bridge()
	_finish()
	return true

func _finish() -> void:
	_done = true
	if _fails == 0:
		_write("PASS checks=%d" % _checks)
		quit(0)
	else:
		_write("FAIL checks=%d fails=%d" % [_checks, _fails])
		quit(1)
