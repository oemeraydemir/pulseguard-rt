extends SceneTree

## Headless test: package ids in the 2D four-arm overview (live path), the replay overview model (which the Evidence Explorer renders),
## and agreement with the 3D scene's interpretation (both use FourArmTwinState.identity_plan()).
## Run: godot --headless --path godot --script res://tests/headless_overview_package_id_test.gd
## Headless PASS is NOT visual acceptance (pixel layout is not asserted) and NOT physical-equipment evidence.

var _fails := 0
var _checks := 0

func _ck(cond: bool, msg: String) -> void:
	_checks += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails += 1
		print("FAIL  ", msg)

func _zone(i: int, lane_ids: Array, cargo_ids: Array, hand = null) -> Dictionary:
	return {"zone": BridgeSnapshot.FA_ZONES[i], "arm": i, "validity": "OBSERVED", "step": "IDLE", "hand_package_id": hand, "amr_state": "DOCKED",
		"amr_cargo": cargo_ids.size(), "lane_len": lane_ids.size(), "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0, "step_ms": 0, "amr_ms": 0,
		"lane_ids": lane_ids, "cargo_ids": cargo_ids}

func _block(zones: Array, rev: int = 5) -> Dictionary:
	return {"schema": BridgeSnapshot.FA_SCHEMA, "status": "OBSERVED", "detail": null, "stale": false, "cell_session_changes": 0, "revision_anomalies": 0,
		"provenance": BridgeSnapshot.FA_PROVENANCE, "cell_session": 9, "snapshot_rev": rev, "observed_ms": 1000, "plant_clock_ms": 500, "age_ms": 10,
		"complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": zones,
		"legacy_scalar": {"binding": "SAME_SNAPSHOT", "cell_session": 9, "snapshot_rev": rev, "plc_state": 2, "completed_cycles": 0, "plc_fault_mask": 0,
			"legacy_step": "IDLE", "package_id": null, "cnt_zone": [0, 0, 0, 0], "cnt_manual": 0, "cnt_reject": 0}}

func _four(lane: Array, cargo: Array) -> Array:
	var zs: Array = []
	for i in range(4):
		var l: Array = []
		var c: Array = []
		for j in range(int(lane[i])):
			l.append(1000 + 100 * i + j)
		for j in range(int(cargo[i])):
			c.append(2000 + 100 * i + j)
		zs.append(_zone(i, l, c))
	return zs

func _initialize() -> void:
	var M := OverviewFourArm
	# ---------- pure helper ----------
	_ck(M.ids_line("lane", [], 0) == "lane: none", "ids_line: zero packages -> 'lane: none'")
	_ck(M.ids_line("lane", [1000, 1001], 2) == "lane: #1000 #1001", "ids_line: complete ids shown as #id")
	_ck(M.ids_line("cargo", [0, 7], 2) == "cargo: #0 #7", "ids_line: id 0 is a valid id and is shown")
	_ck(M.ids_line("lane", [1, 2, 3, 4, 5], 5) == "lane: #1 #2 #3 +2", "ids_line: long list -> first 3 then +N (the rest is counted, not dropped silently)")
	_ck(M.ids_line("lane", null, 2) == "lane: ids n/a (MISSING)", "ids_line: absent ids with count>0 -> 'ids n/a (MISSING)', nothing invented")
	_ck(M.ids_line("lane", [5], 2) == "lane: ids n/a (MISMATCH)", "ids_line: count/id mismatch -> 'ids n/a (MISMATCH)', the lone id is NOT shown")
	_ck(M.ids_line("lane", [5, "NOT_RECORDED", -2], 3) == "lane: #5 n/a n/a", "ids_line: invalid / NOT_RECORDED entries -> n/a per entry")
	_ck(M.ids_line("lane", [5, 6, 5], 3) == "lane: #5(dup) #6 #5(dup)", "ids_line: duplicates shown as given and flagged")
	# ---------- live path: build_model from the bridge-validated four_arm block ----------
	var fa: Dictionary = BridgeSnapshot.parse_four_arm({"four_arm": _block(_four([2, 1, 3, 0], [0, 2, 1, 4]))})
	_ck(fa["status"] == "OBSERVED", "precondition: bridge block observed")
	var m: Dictionary = M.build_model("LIVE_QNX_TELEMETRY", {"four_arm": fa, "pipeline3": {"status": "LIVE", "available": true, "zones": {"RED": 0, "BLUE": 0, "GREEN": 0, "YELLOW": 0}}}, {}, "NORMAL")
	var arms: Array = m["arms"]
	_ck(arms.size() == 4 and arms[0]["line3"] == "lane: #1000 #1001" and arms[0]["line4"] == "cargo: none", "live RED: lane ids #1000 #1001, cargo none")
	_ck(arms[1]["line3"] == "lane: #1100" and arms[1]["line4"] == "cargo: #2100 #2101", "live BLUE: its own lane and cargo ids")
	_ck(arms[2]["line3"] == "lane: #1200 #1201 #1202" and arms[2]["line4"] == "cargo: #2200", "live GREEN: its own ids")
	_ck(arms[3]["line3"] == "lane: none" and arms[3]["line4"] == "cargo: #2300 #2301 #2302 +1", "live YELLOW: 4 cargo ids -> 3 shown +1")
	var iso := true
	for i in range(4):
		for ln in [str(arms[i]["line3"]), str(arms[i]["line4"])]:
			for tok in ln.split(" "):
				if tok.begins_with("#"):
					var v := int(tok.substr(1))
					iso = iso and (v / 100) % 10 == i       # ids encode their zone (1000+100*z / 2000+100*z)
	_ck(iso, "live: no zone shows an id belonging to another zone")
	# ---------- same interpretation as the 3D scene (identity_plan) ----------
	var plan := FourArmTwinState.identity_plan([1200, 1201, 1202], 3)
	_ck(plan["status"] == "COMPLETE" and arms[2]["line3"] == "lane: " + " ".join(PackedStringArray(["#1200", "#1201", "#1202"])), "2D line agrees with identity_plan() for the same zone")
	# ---------- non-OBSERVED states never show ids ----------
	for st in ["INVALID", "NOT_POLLED", "QUERY_FAILED", "UNSUPPORTED_LEGACY_CELL", "NOT_RECORDED"]:
		var v2: Dictionary = M.arm_view("RED", 0, _zone(0, [1, 2], [3]), st)
		_ck(v2["line3"] == "" and v2["line4"] == "", "status %s: no package ids are shown (and arm not shown as idle)" % st)
	_ck(M.arm_view("RED", 0, {"validity": "NOT_RECORDED"}, "OBSERVED")["line3"] == "", "zone NOT_RECORDED inside an OBSERVED record: no ids")
	var stale: Dictionary = M.arm_view("RED", 0, _zone(0, [1000], []), "STALE")
	_ck(stale["tone"] == "warn" and stale["line3"] == "lane: #1000", "STALE record: ids kept but tone is warn (last-known, not current)")
	# ---------- zone without ids but with counts (older record): honest, not invented ----------
	var zno: Dictionary = _zone(0, [1, 2], [])
	zno.erase("lane_ids")
	_ck(M.arm_view("RED", 0, zno, "OBSERVED")["line3"] == "lane: ids n/a (MISSING)", "OBSERVED zone with lane_len=2 but no lane_ids -> 'ids n/a (MISSING)'")
	# ---------- replay path (this is what the Evidence Explorer renders) ----------
	var rpl := FourArmReplay.new()
	var fr1 := {"kind": "EVENT", "event_type": "FOUR_ARM_SNAPSHOT", "layer": "plc_adapter_cell", "clock": "c", "session": "fa-9", "frame_id": 1, "ref": {"run_id": "r", "seq": 1},
		"four_arm": {"status": "OBSERVED", "layer": "plc_adapter_cell", "cell_session": "fa-9", "snapshot_rev": 1, "complete": true, "plant_stopped": false, "dws_step": "IDLE", "zones": _four([2, 0, 1, 0], [0, 1, 0, 2])}}
	rpl.load_frames({"frames": [fr1]})
	rpl.seek_frame(0)
	var rm: Dictionary = rpl.overview_model()
	var ra: Array = rm["arms"]
	_ck(ra.size() == 4 and ra[0]["line3"] == "lane: #1000 #1001" and ra[1]["line4"] == "cargo: #2100" and ra[3]["line4"] == "cargo: #2300 #2301", "replay overview model carries the RECORDED ids per zone")
	_ck(ra[2]["line3"] == "lane: #1200" and ra[2]["line4"] == "cargo: none", "replay GREEN: lane #1200, cargo none")
	# replay record with no ids at all (older recording): counts without ids -> unavailable, not invented
	var fr2 := fr1.duplicate(true)
	for z in fr2["four_arm"]["zones"]:
		(z as Dictionary).erase("lane_ids")
		(z as Dictionary).erase("cargo_ids")
	var rpl2 := FourArmReplay.new()
	rpl2.load_frames({"frames": [fr2]})
	rpl2.seek_frame(0)
	var ra2: Array = rpl2.overview_model()["arms"]
	_ck(ra2[0]["line3"].find("ids n/a") >= 0 and ra2[3]["line4"].find("ids n/a") >= 0 and ra2[1]["line3"] == "lane: none", "replay without recorded ids: 'ids n/a' where packages exist, 'none' where the count is 0 (nothing inferred)")
	# ---------- the drawing control itself instantiates and accepts the model (no crash; layout is not asserted) ----------
	var ov := OverviewFourArm.new()
	root.add_child(ov)
	ov.set_model(m)
	ov.set_model(rm)
	_ck(ov.model == rm and ov.model["arms"][0]["line3"] == "lane: #1000 #1001", "OverviewFourArm control accepts live and replay models; arm lines readable from control.model")
	print("RESULT checks=%d fails=%d" % [_checks, _fails])
	print("OVERVIEW_PACKAGE_ID ", "PASS" if _fails == 0 else "FAIL")
	quit(1 if _fails > 0 else 0)
