extends SceneTree

## Headless test for the Phase C/D production layer + Cockpit shell.
## Run (Godot 4.7.2):  godot --headless --path godot -s res://tests/headless_shell_test.gd
## STATUS IN THIS DELIVERY: WRITTEN, NOT RUN (no Godot binary was available).

var checks := 0
var fails := 0

func ck(c: bool, name: String) -> void:
	checks += 1
	if c:
		print("PASS  ", name)
	else:
		fails += 1
		print("FAIL  ", name)

func _init() -> void:
	# --- fixture playback = C model trace --------------------------------
	var fx := FixtureSource.new()
	ck(fx.load_fixture(), "fixture loads (" + fx.load_error + ")")
	ck(fx.rows.size() > 50, "fixture has C-model transitions")
	var ad := ProductionAdapter.new()
	var saw_weight_before_stable := false
	var saw_dest_before_route := false
	var saw_stop_keep_id := false
	var last_id := -1
	for r in fx.rows:
		var s := ad.from_fixture_row(r)
		var st: int = int(s["step"])
		if bool(s["has_current"]):
			if st >= 1 and st < ProductionAdapter.S_WEIGH_STABLE and int(s["pkg"]["weight_g"]) >= 0:
				saw_weight_before_stable = true
			if st >= 1 and st < ProductionAdapter.S_ROUTE and int(s["pkg"]["dest"]) >= 0:
				saw_dest_before_route = true
			if bool(s["protective_stop"]) and int(s["pkg"]["id"]) == last_id and int(s["pkg"]["dest"]) >= 0:
				saw_stop_keep_id = true
			last_id = int(s["pkg"]["id"])
	ck(not saw_weight_before_stable, "weight hidden until WEIGHT_STABLE (no early/ramped value)")
	ck(not saw_dest_before_route, "class/destination hidden until ROUTE_SELECTION")
	ck(saw_stop_keep_id, "during protective stop identity + latched values kept")
	# --- bridge snapshot sorting block -----------------------------------
	var line := '{"timestamp":1,"stale":false,"protective_state":"NORMAL","fault_active":false,"active_fault_seq":0,"highest_fault_seq":0,"condition_cleared":true,"actuator_result":"UNKNOWN","pending_cmd":"NONE","pending_cmd_seq":0,"plc_data_available":true,"plc_state":"GRIP","completed_cycles":3,"current_cycle":4,"plc_snapshot_timestamp":99,"sorting_step":"ROBOT_GRIP","package_id":7,"package_color":"RED","package_weight_g":1500,"package_destination":"STATION_C","cnt_A":1,"cnt_B":1,"cnt_C":1,"cnt_manual":0,"cnt_reject":0,"version":"1.1"}'
	var snap = BridgeSnapshot.parse_line(line)
	ck(snap != null and bool(snap["sorting"]["available"]), "bridge v1.1 sorting block parsed")
	var live := ProductionAdapter.new().from_bridge(snap)
	ck(live["source"] == ProductionAdapter.SRC_LIVE and int(live["pkg"]["dest"]) == SortingAdapter.PkgDest.STATION_C, "live state carries destination from bridge")
	ck(int(live["pkg"]["w_cm"]) == -1 and int(live["pkg"]["cls"]) == -1, "live: dimensions/classification stay NOT_AVAILABLE (never synthesised)")
	ck("package coordinates" in live["fields_not_provided"] and "robot joints" in live["fields_not_provided"], "live: coordinates / joints flagged not provided")
	var old = BridgeSnapshot.parse_line('{"timestamp":1,"stale":false,"protective_state":"NORMAL","fault_active":false,"active_fault_seq":0,"highest_fault_seq":0,"condition_cleared":true,"actuator_result":"UNKNOWN","pending_cmd":"NONE","pending_cmd_seq":0}')
	ck(old != null and not bool(old["sorting"]["available"]), "older bridge JSON: sorting block unavailable")
	ck(ProductionAdapter.new().from_bridge(old)["step"] == -1, "older bridge: step UNKNOWN, not IDLE")
	ck(BridgeSnapshot.parse_line("{not json") == null, "malformed line rejected")
	# --- honesty modules -------------------------------------------------
	ck(HvStatus.status()["state"] == "NOT_CONFIGURED", "hypervisor NOT_CONFIGURED")
	ck(OpsAdvisor.provider_status()["provider"] == "NOT_CONFIGURED", "AI provider NOT_CONFIGURED")
	var dj := OpsAdvisor.draft_job({"recipe_id": "X", "package_count": 5, "routes": ["STATION_A"]})
	ck(dj["valid"] and dj["proposal"]["status"] == "DRAFT_NOT_SUBMITTED", "job draft is never submitted")
	ck(not OpsAdvisor.draft_job({"recipe_id": "", "package_count": 0, "routes": []})["valid"], "invalid draft rejected")
	# --- no control path in production code ------------------------------
	for path in ["res://cockpit/cockpit_shell.gd", "res://production/production_adapter.gd", "res://production/fixture_source.gd", "res://ai/ops_advisor.gd", "res://bridge_client.gd"]:
		var src := FileAccess.get_file_as_string(path)
		ck(not ("put_data" in src or "put_utf8_string" in src or "put_string" in src), "no socket write in " + path)
		ck(not ("time_scale" in src), "no Engine.time_scale in " + path)
	print("RESULT checks=%d fails=%d" % [checks, fails])
	quit(1 if fails > 0 else 0)
