extends SceneTree

## Headless test for FactoryScene3D (3D mode of cockpit page 17).  EVIDENCE CLASS: SIMULATION / SYNTHETIC.
## Run: godot --headless --path godot --script res://tests/headless_factory_scene3d_test.gd     Exit 0 = PASS.

var _fails: PackedStringArray = PackedStringArray()
var _n := 0

func _ck(cond: bool, msg: String) -> void:
	_n += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _pick(v: FactoryReplayView, name: String) -> void:
	for i in range(v.scen_opt.item_count):
		if v.scen_opt.get_item_text(i) == name:
			v.select_scenario(i)

func _show(v: FactoryReplayView, ms: float) -> Dictionary:
	v.trace.seek_time(ms)
	v._refresh()
	return v.scene3d.summary()

func _vis(sm: Dictionary) -> Array:
	var out: Array = []
	for pid in sm["products"]:
		if bool((sm["products"][pid] as Dictionary)["visible"]):
			out.append(pid)
	return out

func _initialize() -> void:
	print("== Factory 3D scene tests ==")
	var v := FactoryReplayView.new()
	root.add_child(v)
	await process_frame
	_ck(v.scene3d != null and not v.scene3d.visible and v.canvas.visible, "page starts in 2D; the 3D scene is built but hidden")
	v.view_opt.select(1)
	v._on_view(1)
	_ck(v.scene3d.visible and not v.canvas.visible and v.preset_opt.visible, "switching to 3D shows the scene and camera presets, hides the 2D canvas")

	# heartbeat timeout: FAULT frame
	_pick(v, "heartbeat_timeout")
	var sm := _show(v, 21000.0)
	var fr := v.trace.current()
	_ck(sm["provenance"] == "SIMULATION", "scene readback is labelled SIMULATION")
	_ck(int(sm["plc_state"]) == 3 and not bool(sm["motion"]) and bool(sm["belt_alert"]), "FAULT frame: lamp state FAULT, motion off, belt shown de-energised")
	_ck(str(sm["label"]).contains("FAULT") and str(sm["label"]).contains("DE-ENERGISED"), "3D label says FAULT and DE-ENERGISED")
	var arms_ok := true
	for i in range(4):
		if int((sm["arms"][i] as Dictionary)["state"]) != int(fr["arms"][i]):
			arms_ok = false
	_ck(arms_ok, "each 3D arm shows the recorded state of that arm")
	var vis := _vis(sm)
	_ck(vis.size() == (fr["products"] as Array).size(), "visible products == products in the held frame (%d)" % vis.size())
	var pos_ok := true
	for q in fr["products"]:
		var p: Dictionary = sm["products"][int(q[0])]
		if absf((p["pos"] as Vector3).x - float(q[2])) > 0.0005 or not bool(p["visible"]):
			pos_ok = false
	_ck(pos_ok, "every product sits at its recorded belt position (no interpolation)")

	_ck(v.time_lbl.text.contains("21.00 s") and v.status.text.contains("HB_TIMEOUT"), "in 3D mode the time label and status line follow the play head too")
	# running frame
	sm = _show(v, 12000.0)
	_ck(int(sm["plc_state"]) == 1 and bool(sm["motion"]) and not bool(sm["belt_alert"]), "RUN frame: lamp RUN, belt running, no alert")
	var lg: Color = sm["lamp"]
	_ck(lg.g > 0.7 and lg.r < 0.4, "RUN lamp is green")
	sm = _show(v, 21000.0)
	var lr: Color = sm["lamp"]
	_ck(lr.r > 0.85 and lr.g < 0.4, "FAULT lamp is red")
	_pick(v, "conveyor_jam")
	var t_stop := 0.0
	for fr3 in v.trace.frames:
		if int(fr3["plc"]["state"]) == 2:
			t_stop = float(fr3["t_ms"]) + 100.0
			break
	sm = _show(v, t_stop)
	var la: Color = sm["lamp"]
	_ck(int(sm["plc_state"]) == 2 and la.r > 0.9 and la.g > 0.6 and la.b < 0.4, "STOPPED lamp is amber")
	_pick(v, "heartbeat_timeout")

	# pose depends on state only, and the states look different
	var by_state := {}
	var times: Array = []
	var seen_states := {}
	for fr2 in v.trace.frames:
		for a2 in fr2["arms"]:
			if not seen_states.has(int(a2)):
				seen_states[int(a2)] = true
				times.append(float(fr2["t_ms"]))
	for t in times:
		sm = _show(v, t)
		for a in sm["arms"]:
			var st := int((a as Dictionary)["state"])
			var w: Vector3 = (a as Dictionary)["wrist"]
			if not by_state.has(st):
				by_state[st] = w
			else:
				_ck(absf((by_state[st] as Vector3).y - w.y) < 0.0001 and absf((by_state[st] as Vector3).z - w.z) < 0.0001, "arms in state %d share one state-derived pose (t=%d)" % [st, int(t)])
	_ck(by_state.has(0) and by_state.has(1) and by_state.has(2), "IDLE, BUSY and DONE all occur in the recording and were shown")
	if by_state.has(0) and by_state.has(1):
		_ck((by_state[0] as Vector3).y > (by_state[1] as Vector3).y and (by_state[1] as Vector3).z > (by_state[0] as Vector3).z, "BUSY pose reaches toward the belt and lower than IDLE")
	if by_state.has(1) and by_state.has(2):
		_ck(absf((by_state[1] as Vector3).z - (by_state[2] as Vector3).z) > 0.1, "BUSY and DONE poses are visibly different")

	# held semantics: between two frames the scene equals the earlier frame
	var ta := float(v.trace.frames[200]["t_ms"])
	var tb := float(v.trace.frames[201]["t_ms"])
	var s1 := _show(v, ta)
	var s2 := _show(v, (ta + tb) / 2.0)
	_ck(str(s1["products"]) == str(s2["products"]) and str(s1["arms"]) == str(s2["arms"]), "between two recorded frames the 3D scene is held, not interpolated")

	# start of the trace: nothing on the belt
	sm = _show(v, 0.0)
	_ck(_vis(sm).is_empty(), "at t=0 no product is shown")

	# sorted and rejected products
	_pick(v, "close_pair_defer")
	var k := -1
	for i in range(v.trace.events.size()):
		if str((v.trace.events[i] as Dictionary)["text"]).contains("sorted by arm"):
			k = i
			break
	v.trace.goto_event(k)
	v._refresh()
	sm = v.scene3d.summary()
	var found_s := false
	for pid in sm["products"]:
		var p: Dictionary = sm["products"][pid]
		if bool(p["visible"]) and str(p["code"]) == "S":
			found_s = true
			_ck(absf((p["pos"] as Vector3).y - 0.62) < 0.001 and absf((p["pos"] as Vector3).z - (FactoryScene3D.ARM_Z + 0.55)) < 0.001, "a sorted product is shown lifted beside its arm")
	_ck(found_s, "a sorted product appears in the frame of the sorted event")
	_pick(v, "close_pair_strict")
	k = -1
	for i in range(v.trace.events.size()):
		if str((v.trace.events[i] as Dictionary)["text"]).contains("left on the reject end"):
			k = i
			break
	v.trace.goto_event(k)
	v._refresh()
	sm = v.scene3d.summary()
	var found_r := false
	for pid in sm["products"]:
		if bool((sm["products"][pid] as Dictionary)["visible"]) and str((sm["products"][pid] as Dictionary)["code"]) == "R":
			found_r = true
	_ck(found_r, "the rejected product of the strict policy is shown as rejected")

	# camera and view toggle
	v.scene3d.set_preset("top")
	_ck(v.scene3d.cam.position.y > 7.0 and absf(v.scene3d.cam.position.z - (-0.4)) < 1.0, "top preset places the camera above the cell")
	v.scene3d.set_preset("side")
	_ck(v.scene3d.cam.position.y < 5.0, "side preset places the camera near belt height")
	v.view_opt.select(0)
	v._on_view(0)
	_ck(v.canvas.visible and not v.scene3d.visible, "switching back to 2D restores the canvas")

	# a rejected trace in the view: labels cleared, no stale 3D state shown as live
	var vb := FactoryReplayView.new()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("user://ft_bad3"))
	var srcd: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://fixtures/factory_traces/close_pair_defer.json"))
	srcd["frames"][20]["arms"] = [2, 2, 2, 2]
	var fh := FileAccess.open("user://ft_bad3/bad.json", FileAccess.WRITE)
	fh.store_string(JSON.stringify(srcd))
	fh.close()
	var ih := FileAccess.open("user://ft_bad3/index.json", FileAccess.WRITE)
	ih.store_string(JSON.stringify({"traces": [{"scenario": "bad", "file": "bad.json"}]}))
	ih.close()
	vb.base = "user://ft_bad3/"
	root.add_child(vb)
	await process_frame
	vb._on_view(1)
	vb.view_opt.select(1)
	vb._refresh()
	_ck(vb.banner.text.begins_with("TRACE REJECTED") and vb.time_lbl.text == "" and vb.status.text == "" and vb.scene3d.summary()["arms"].is_empty(), "a rejected trace in 3D mode clears the labels and builds no scene")

	# a rejected trace builds nothing
	var bad := FactoryTrace.new()
	var sc := FactoryScene3D.new()
	root.add_child(sc)
	sc.apply_trace(bad)
	_ck(sc.summary()["arms"].is_empty() and sc.summary()["products"].is_empty(), "an invalid trace builds and shows nothing")

	# structure
	var src := FileAccess.get_file_as_string("res://factory/factory_scene3d.gd")
	for b in ["StreamPeerTCP", "HTTPRequest", "OS.execute", "OS.create_process", "WebSocketPeer", "PacketPeerUDP", "send_command"]:
		_ck(not src.contains(b), "3D scene code contains no control/network path (%s)" % b)
	_ck(src.contains("derived from the recorded arm STATE") and src.contains("SIMULATION"), "3D scene source states that poses are state-derived and the scene is SIMULATION")

	print("")
	if _fails.is_empty():
		print("FACTORY_SCENE3D PASS checks=%d" % _n)
		quit(0)
	else:
		print("FACTORY_SCENE3D FAIL (%d of %d)" % [_fails.size(), _n])
		quit(1)
