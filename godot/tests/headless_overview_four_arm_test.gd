extends SceneTree

## Headless test: Cockpit page 1 four-arm Overview.
## Checks the pure display model (source kinds never mixed, direct fields only,
## no subtraction, no silent fixture fallback) and shell integration (legacy
## single-cell page / component library still reachable, no control path).
## Run: godot --headless --path godot --script res://tests/headless_overview_four_arm_test.gd
## Headless PASS is NOT visual acceptance.

var _fails := 0
var _checks := 0
var _shell: Control
var _frames := 0

func _ck(cond: bool, msg: String) -> void:
	_checks += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails += 1
		print("FAIL  ", msg)

func _live_snap(zones: Dictionary, status: String = "LIVE", avail: bool = true) -> Dictionary:
	return {"pipeline3": {"status": status, "available": avail, "zones": zones}}


func _fa_zone(i: int, step: String = "IDLE", hand = null, amr: String = "DOCKED", lane: int = 0, cargo: int = 0, delivered: int = 0) -> Dictionary:
	var lid: Array = []
	for j in range(lane):
		lid.append(1000 + i * 100 + j)
	var cid: Array = []
	for j in range(cargo):
		cid.append(2000 + i * 100 + j)
	return {"zone": BridgeSnapshot.FA_ZONES[i], "arm": i, "validity": "OBSERVED", "step": step, "hand_package_id": hand, "amr_state": amr,
		"amr_cargo": cargo, "lane_len": lane, "delivered": delivered, "amr_total_loaded": 0, "amr_docks": 0, "step_ms": 0, "amr_ms": 0,
		"lane_ids": lid, "cargo_ids": cid}

func _fa_block(rev: int = 5, steps: Array = ["IDLE", "ROBOT_GRIP", "IDLE", "IDLE"], legacy_step: String = "ROBOT_GRIP") -> Dictionary:
	var zs: Array = []
	for i in range(4):
		zs.append(_fa_zone(i, steps[i], 77 if i == 1 else null, "DOCKED", 2 if i == 0 else 0, 1 if i == 3 else 0, 3 if i == 2 else 0))
	return {"schema": BridgeSnapshot.FA_SCHEMA, "status": "OBSERVED", "detail": null, "stale": false, "cell_session_changes": 0, "revision_anomalies": 0,
		"provenance": BridgeSnapshot.FA_PROVENANCE, "cell_session": 9, "snapshot_rev": rev, "observed_ms": 1000, "plant_clock_ms": 500, "age_ms": 10,
		"complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": zs,
		"legacy_scalar": {"binding": "SAME_SNAPSHOT", "cell_session": 9, "snapshot_rev": rev, "plc_state": 2, "completed_cycles": 0, "plc_fault_mask": 0,
			"legacy_step": legacy_step, "package_id": null, "cnt_zone": [0, 0, 3, 0], "cnt_manual": 0, "cnt_reject": 0}}

func _twin_logic_checks() -> void:
	# --- BridgeSnapshot d13-four-arm/2: same-snapshot scalar view, revision-based consistency ---
	var fa: Dictionary = BridgeSnapshot.parse_four_arm({"four_arm": _fa_block()})
	_ck(fa["status"] == "OBSERVED" and fa["legacy_scalar"]["binding"] == "SAME_SNAPSHOT" and fa["toplevel_legacy_binding"] == "NOT_ESTABLISHED", "bridge parse: schema 2 block observed; top-level legacy scalars NOT_ESTABLISHED")
	_ck(BridgeSnapshot.four_arm_consistency(fa)["status"] == "CONSISTENT", "scalar vs arms CONSISTENT inside one revision")
	var bad: Dictionary = BridgeSnapshot.parse_four_arm({"four_arm": _fa_block(5, ["IDLE", "ROBOT_GRIP", "IDLE", "IDLE"], "IDLE")})
	_ck(BridgeSnapshot.four_arm_consistency(bad)["status"] == "CONTRADICTION", "scalar vs arms contradiction is detected inside ONE snapshot only")
	var blk_other_rev: Dictionary = _fa_block()
	blk_other_rev["legacy_scalar"]["snapshot_rev"] = 4
	_ck(BridgeSnapshot.parse_four_arm({"four_arm": blk_other_rev})["status"] == "INVALID", "scalar view bound to another revision -> INVALID (never compared as simultaneous)")
	var blk_v1: Dictionary = _fa_block()
	blk_v1["schema"] = "d13-four-arm/1"
	_ck(BridgeSnapshot.parse_four_arm({"four_arm": blk_v1})["status"] == "INVALID" and BridgeSnapshot.parse_four_arm({"four_arm": blk_v1})["zones"].is_empty(), "schema 1 block -> INVALID with no values")
	# --- canonical twin state (live) ---
	var live: Dictionary = FourArmTwinState.from_live(fa, true)
	_ck(live["mode"] == "LIVE" and live["provenance"] == "SIMULATED" and live["physical"] == false and live["authority"] == "NONE", "twin state: LIVE, SIMULATED, physical=false, authority NONE")
	_ck(live["arms"].size() == 4 and live["arms"][1]["zone"] == "BLUE" and live["arms"][1]["step"] == "ROBOT_GRIP" and live["arms"][1]["hand_package_id"] == 77, "twin state: four independent arms with their own step/hand package")
	_ck(live["arms"][0]["lane_len"] == 2 and live["arms"][3]["amr_cargo"] == 1 and live["arms"][2]["delivered"] == 3, "twin state: lane / cargo / delivered carried per arm")
	_ck(live["position"] == "NOT_AVAILABLE" and live["motion"] == "NOT_AVAILABLE" and live["arms"][0]["position"] == "NOT_AVAILABLE", "twin state: position and motion NOT_AVAILABLE (not in the plant model)")
	var dead: Dictionary = FourArmTwinState.from_live(fa, false)
	_ck(not FourArmTwinState.has_any_values(dead) and dead["arms"][0]["state_class"] == "UNAVAILABLE", "dead link -> NO values, not idle")
	for st in ["INVALID", "UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "QUERY_FAILED", "NOT_POLLED", "NOT_RECORDED"]:
		var ns: Dictionary = FourArmTwinState.from_live({"status": st, "detail": "x", "zones": []}, true)
		_ck(not FourArmTwinState.has_any_values(ns), "status %s -> no arm values" % st)
	var stale_fa: Dictionary = fa.duplicate(true)
	stale_fa["status"] = "STALE"; stale_fa["stale"] = true
	_ck(FourArmTwinState.from_live(stale_fa, true)["arms"][1]["state_class"] == "STALE", "stale last-known values are flagged STALE, never OBSERVED")
	# --- replay: one contract, exact prefix, explicit boundaries, no live mixing ---
	var f1: Dictionary = {"kind": "EVENT", "event_type": "FOUR_ARM_SNAPSHOT", "layer": "plc_adapter_cell", "clock": "c", "session": "fa-9", "frame_id": 0, "ref": {"run_id": "r", "seq": 1},
		"four_arm": {"status": "OBSERVED", "layer": "plc_adapter_cell", "cell_session": "fa-9", "snapshot_rev": 1, "complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": _fa_block(1)["zones"]}}
	var f_ev: Dictionary = {"kind": "EVENT", "event_type": "MANAGER_PROTECTION_EVENT", "what": "protect_accepted_safe_state_active", "clock": "m", "session": "m1", "frame_id": 2, "ref": {"run_id": "r", "seq": 2}}
	var f2: Dictionary = {"kind": "EVENT", "event_type": "FOUR_ARM_SNAPSHOT", "layer": "plc_adapter_cell", "clock": "c", "session": "fa-10", "frame_id": 4, "ref": {"run_id": "r", "seq": 3},
		"four_arm": {"status": "OBSERVED", "layer": "plc_adapter_cell", "cell_session": "fa-10", "snapshot_rev": 1, "complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": _fa_block(2, ["IDLE", "IDLE", "ROBOT_LIFT", "IDLE"])["zones"]}}
	var other_layer: Dictionary = {"kind": "EVENT", "event_type": "FOUR_ARM_SNAPSHOT", "layer": "telemetry_bridge_reported", "clock": "h", "session": "x", "frame_id": 5, "ref": {"run_id": "r", "seq": 4},
		"four_arm": {"status": "INVALID", "layer": "telemetry_bridge_reported", "detail": "x", "zones": null}}
	var bnd1: Dictionary = {"kind": "BOUNDARY", "reason": "session changed", "frame_id": 1, "segment": 1, "meaning": "m"}
	var bnd2: Dictionary = {"kind": "BOUNDARY", "reason": "session changed", "frame_id": 3, "segment": 2, "meaning": "m"}
	var rp := FourArmReplay.new()
	rp.load_frames({"frames": [f1, bnd1, f_ev, bnd2, f2, other_layer], "incident_anchors": [{"frame_id": 2, "event_type": "MANAGER_PROTECTION_EVENT", "what": "protect_accepted_safe_state_active",
		"ref": {"run_id": "r", "seq": 2}, "four_arm_before_frame": 0, "four_arm_after_frame": null, "four_arm_basis": "b", "affected_arm": "NOT_ASSERTED"}]})
	_ck(rp.primary_layer == "plc_adapter_cell" and rp.twin_frame_count() == 2, "replay: ONE primary layer drives the twin (other layer never interleaved)")
	var ts: Dictionary = rp.twin_state()
	_ck(ts["mode"] == "REPLAY" and not FourArmTwinState.has_any_values(ts) and ts["arms"][0]["state_class"] == "NOT_RECORDED", "replay before the first frame: NOT_RECORDED, no values")
	rp.seek_frame(0)
	ts = rp.twin_state()
	_ck(ts["arms"][1]["state_class"] == "RECORDED" and ts["arms"][1]["step"] == "ROBOT_GRIP" and ts["snapshot_rev"] == 1, "replay frame 0: recorded four-arm state applied as-is")
	rp.seek_frame(2)
	ts = rp.twin_state()
	_ck(ts["arms"][1]["state_class"] == "HELD_BOUNDARY", "replay across a boundary: values are HELD_BOUNDARY, flagged, not presented as continuous")
	_ck(rp.step_state(1) and rp.pos == 4 and rp.twin_state()["arms"][2]["step"] == "ROBOT_LIFT" and rp.twin_state()["cell_session"] == "fa-10", "replay: next snapshot is a NEW source session; only its own values are shown")
	_ck(rp.step_state(-1) and rp.pos == 0 and rp.twin_state()["arms"][1]["step"] == "ROBOT_GRIP" and rp.twin_state()["cell_session"] == "fa-9", "step-back restores the exact previous recorded state")
	_ck(rp.goto_anchor(0) and rp.pos == 2 and rp.anchor_four_arm_frames(0)["before"] == 0 and rp.anchor_four_arm_frames(0)["after"] == -1 and rp.anchor_four_arm_frames(0)["affected_arm"] == "NOT_ASSERTED", "incident anchor: frame navigation, nearest recorded frames, affected arm NOT_ASSERTED")
	_ck(rp.frame_for_ref({"run_id": "r", "seq": 3}) == 4, "frame lookup by recorded event reference")
	rp.seek_start()
	_ck(rp.pos == -1 and not FourArmTwinState.has_any_values(rp.twin_state()), "seek start: before the first recorded frame")

func _initialize() -> void:
	var M := OverviewFourArm
	# 1 LIVE with all four direct counters
	var m: Dictionary = M.build_model("LIVE_QNX_TELEMETRY", _live_snap({"RED": 3, "BLUE": 2, "GREEN": 5, "YELLOW": 4}), {}, "NORMAL")
	_ck(m["badge"] == "LIVE · QNX SIMULATION" and m["kind"] == "LIVE", "live source labelled LIVE · QNX SIMULATION")
	_ck(m["zones"]["RED"] == "3" and m["zones"]["BLUE"] == "2" and m["zones"]["GREEN"] == "5" and m["zones"]["YELLOW"] == "4", "live: four direct terminal counters shown per zone")
	_ck(m["reject"] == "NOT EXPOSED", "live: reject count NOT EXPOSED (no direct field), not 0")
	_ck(m["device_io"] == "DEVICE I/O: NOT CONFIGURED", "device I/O NOT CONFIGURED")
	_ck(str(m["note"]).contains("not a real PLC/IoT"), "live note: QNX simulation is not a real PLC/IoT link")
	# 2 missing YELLOW is never 0 and never derived
	m = M.build_model("LIVE_QNX_TELEMETRY", _live_snap({"RED": 3, "BLUE": 2, "GREEN": 5}), {"zone_cnt": [9, 9, 9, 9]}, "NORMAL")
	_ck(m["zones"]["YELLOW"] == "NOT EXPOSED", "live: missing YELLOW field -> NOT EXPOSED (no zero, no subtraction)")
	_ck(m["zones"]["RED"] == "3", "live: fixture dispatch data never mixed into LIVE view")
	# 3 live pipeline not available / stale / unsupported
	for st in ["NOT_AVAILABLE", "STALE", "UNSUPPORTED"]:
		m = M.build_model("LIVE_QNX_TELEMETRY", _live_snap({"RED": 1}, st, false), {}, "NORMAL")
		_ck(m["zones"]["RED"] == "NOT AVAILABLE", "live pipeline3 %s -> NOT AVAILABLE" % st)
	# 4 fixture
	m = M.build_model("FIXTURE", {}, {"zone_cnt": [1, 2, 3, 4], "reject": 2}, "NORMAL (FIXTURE)")
	_ck(m["badge"] == "FIXTURE / REPLAY" and m["kind"] == "FIXTURE", "fixture labelled FIXTURE / REPLAY, not LIVE")
	_ck(m["zones"]["YELLOW"] == "4" and m["zones"]["RED"] == "1" and m["reject"] == "2", "fixture: direct trace fields shown")
	_ck(str(m["note"]).contains("NOT LIVE QNX"), "fixture note: NOT LIVE QNX")
	m = M.build_model("FIXTURE", {}, {}, "UNKNOWN")
	_ck(m["zones"]["RED"] == "NOT AVAILABLE", "fixture without trace data -> NOT AVAILABLE")
	# 5 stale / disconnected: no numbers, no silent fixture fallback
	for lab in ["STALE", "DISCONNECTED"]:
		m = M.build_model(lab, _live_snap({"RED": 7, "BLUE": 7, "GREEN": 7, "YELLOW": 7}), {"zone_cnt": [1, 1, 1, 1], "reject": 1}, "NORMAL")
		_ck(m["badge"] == "STALE" and m["kind"] == "STALE", lab + " -> STALE badge")
		_ck(m["zones"]["RED"] == "STALE" and m["zones"]["YELLOW"] == "STALE" and m["reject"] == "STALE", lab + ": old counters hidden, shown STALE")
		_ck(str(m["safety"]).begins_with("UNKNOWN"), lab + ": safety UNKNOWN, not green NORMAL")
	# 6 unknown
	m = M.build_model("UNKNOWN", {}, {"zone_cnt": [1, 1, 1, 1]}, "NORMAL")
	_ck(m["badge"] == "UNKNOWN" and m["zones"]["BLUE"] == "NOT AVAILABLE", "unknown source -> UNKNOWN / NOT AVAILABLE")
	_twin_logic_checks()
	# 7 shell integration
	var ps: PackedScene = load("res://cockpit/cockpit_shell.tscn")
	_ck(ps != null, "cockpit shell scene loads")
	if ps != null:
		_shell = ps.instantiate()
		root.add_child(_shell)

func _process(_dt: float) -> bool:
	_frames += 1
	if _shell == null:
		_finish()
		return true
	if _frames < 15:
		return false
	_ck(_shell._ov4 != null and _shell._pages.has("overview"), "overview page built with four-arm control")
	_ck(_shell._pages["overview"].visible, "overview (page 1) is the visible start page")
	_ck(_shell._pages.has("sorting") and _shell._pages.has("dispatch") and _shell._pages.has("pipeline") and _shell._pages.has("evidence"), "sorting (legacy single cell), dispatch, pipeline and evidence pages exist")
	var dc = _shell._dispatch
	_ck(dc != null and dc.has_method("apply_four_arm_state"), "dispatch page hosts the 3D four-arm twin (apply_four_arm_state)")
	if dc != null and dc.has_method("apply_four_arm_state"):
		_ck(dc.four_arm_mode() != "FIXTURE", "3D twin is in four-arm mode (fixture is an explicit opt-in)")
		var live_fa: Dictionary = BridgeSnapshot.parse_four_arm({"four_arm": _fa_block()})
		_ck(dc.apply_four_arm_state(FourArmTwinState.from_live(live_fa, true)) and dc.four_arm_applied()["mode"] == "LIVE", "live state drives the 3D twin; readback is the applied canonical state")
		_ck(dc.four_arm_applied()["arms"][1]["step"] == "ROBOT_GRIP" and dc.four_arm_applied()["arms"][1]["hand_package_id"] == 77, "3D twin readback: BLUE arm step and hand package")
		var rpl := FourArmReplay.new()
		rpl.load_frames({"frames": [{"kind": "EVENT", "event_type": "FOUR_ARM_SNAPSHOT", "layer": "plc_adapter_cell", "clock": "c", "session": "fa-9", "frame_id": 0, "ref": {"run_id": "r", "seq": 1}, "four_arm": {"status": "OBSERVED", "layer": "plc_adapter_cell", "cell_session": "fa-9", "snapshot_rev": 1, "complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": _fa_block(1)["zones"]}}]})
		rpl.seek_frame(0)
		_ck(not dc.apply_four_arm_state(rpl.twin_state()), "a replay state is refused before replay owns the twin")
		_shell.twin_replay_changed(rpl.twin_state())
		_ck(dc.four_arm_mode() == "REPLAY" and dc.four_arm_applied()["mode"] == "REPLAY", "replay REPLACES live explicitly in the same 3D twin")
		_ck(not dc.apply_four_arm_state(FourArmTwinState.from_live(live_fa, true)) and dc.four_arm_rejected_live_updates() >= 1 and dc.four_arm_applied()["mode"] == "REPLAY", "live updates are refused while replay owns the twin")
		_shell.twin_replay_ended()
		_ck(dc.four_arm_mode() != "REPLAY", "replay released: the twin returns to live-only")
	_shell.goto_page("sorting")
	_frames = 100
	var slot: Control = _shell._slots.get("sorting", null)
	_ck(slot != null and _shell._svc.get_parent() == slot, "legacy single-cell 3D view still attaches on page 2")
	_shell.goto_page("overview")
	_ck(_shell._pages["overview"].visible, "can navigate back to overview")
	var src := FileAccess.get_file_as_string("res://cockpit/cockpit_shell.gd")
	_ck(not src.contains("send_command") and not src.contains("SAFE_STOP_CMD"), "shell has no command-send path")
	var cat_src := FileAccess.get_file_as_string("res://library/component_catalog.gd")
	_ck(cat_src.contains("\"LEGACY\"") and cat_src.contains("\"REFERENCE\""), "component library keeps LEGACY / REFERENCE entries")
	_finish()
	return true

func _finish() -> void:
	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	print("OVERVIEW_FOUR_ARM ", "PASS" if _fails == 0 else "FAIL")
	quit(1 if _fails > 0 else 0)
