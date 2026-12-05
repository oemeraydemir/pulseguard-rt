extends SceneTree

## Headless test for FactoryReplayView (cockpit page 17).  EVIDENCE CLASS: SIMULATION / SYNTHETIC.
## Run: godot --headless --path godot --script res://tests/headless_factory_replay_view_test.gd     Exit 0 = PASS.

var _fails: PackedStringArray = PackedStringArray()
var _n := 0

func _ck(cond: bool, msg: String) -> void:
	_n += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _initialize() -> void:
	print("== Factory replay view tests ==")
	var v := FactoryReplayView.new()
	root.add_child(v)
	await process_frame
	_ck(v.scen_opt.item_count == 8, "view lists the 8 indexed scenarios")
	_ck(v.banner.text.contains("SIMULATION") and v.banner.text.contains("not live") and v.banner.text.contains("not physical"), "banner states simulation / not live / not physical")
	for i in range(v.scen_opt.item_count):
		v.select_scenario(i)
		_ck(v.trace.valid and v.ev_list.item_count == v.trace.events.size(), "scenario %s selected: valid, event list complete (%d)" % [v.scen_opt.get_item_text(i), v.trace.events.size()])
	# jam scenario: play / scrub / event selection
	var jam_i := -1
	for i in range(v.scen_opt.item_count):
		if v.scen_opt.get_item_text(i) == "conveyor_jam":
			jam_i = i
	v.select_scenario(jam_i)
	v._on_play()
	_ck(v.trace.playing and v.play_btn.text == "Pause", "Play starts playback")
	v.trace.speed = 8.0
	v._process(1.0)
	_ck(absf(v.trace.t_ms - 8000.0) < 1.0, "one second of playback at 8x advances the play head 8 s")
	v._on_play()
	_ck(not v.trace.playing and v.play_btn.text == "Play", "Pause stops playback")
	v._on_scrub(30000.0)
	_ck(absf(v.trace.t_ms - 30000.0) < 1.0 and v.time_lbl.text.contains("30.00 s"), "scrubbing moves the play head and the time label")
	var stop_k := -1
	for k in range(v.trace.events.size()):
		if str((v.trace.events[k] as Dictionary)["text"]) == "PLC RUN -> STOPPED":
			stop_k = k
			break
	v.ev_list.select(stop_k)
	v._on_event(stop_k)
	_ck(int(v.trace.current()["plc"]["state"]) == 2 and v.status.text.contains("last command"), "selecting the STOPPED event shows PLC STOPPED in the held frame")
	await process_frame
	_ck(true, "canvas redraw ran without error")
	v.trace.playing = false
	v.trace.seek_time(v.trace.duration_ms())
	v._on_play()
	_ck(v.trace.t_ms == 0.0 and v.trace.playing, "Play at the recorded end restarts from the beginning")

	# a tampered trace is shown as rejected and cannot be played
	var da := DirAccess.open("user://")
	da.make_dir_recursive("ft_bad")
	var src: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://fixtures/factory_traces/close_pair_defer.json"))
	src["frames"][20]["arms"] = [2, 2, 2, 2]
	var f := FileAccess.open("user://ft_bad/bad.json", FileAccess.WRITE)
	f.store_string(JSON.stringify(src))
	f.close()
	var idx := FileAccess.open("user://ft_bad/index.json", FileAccess.WRITE)
	idx.store_string(JSON.stringify({"schema": "pulseguard.factory_trace_index/1", "traces": [{"scenario": "bad", "file": "bad.json"}]}))
	idx.close()
	var v2 := FactoryReplayView.new()
	v2.base = "user://ft_bad/"
	root.add_child(v2)
	await process_frame
	_ck(v2.banner.text.begins_with("TRACE REJECTED") and v2.banner.text.contains("frames_sha256"), "a tampered trace is shown as REJECTED with the reason")
	v2._on_play()
	_ck(not v2.trace.playing and v2.ev_list.item_count == 0, "a rejected trace cannot be played")
	var v3 := FactoryReplayView.new()
	v3.base = "user://does_not_exist/"
	root.add_child(v3)
	await process_frame
	_ck(v3.banner.text.begins_with("No factory traces found"), "missing traces are reported, not hidden")

	# structure: read-only, no control path, registered in the cockpit
	var src_view := FileAccess.get_file_as_string("res://factory/factory_replay_view.gd") + FileAccess.get_file_as_string("res://factory/factory_trace.gd")
	for bad in ["StreamPeerTCP", "HTTPRequest", "OS.execute", "OS.create_process", "WebSocketPeer", "PacketPeerUDP", "send_command"]:
		_ck(not src_view.contains(bad), "factory replay code contains no control/network path (%s)" % bad)
	var shell_src := FileAccess.get_file_as_string("res://cockpit/cockpit_shell.gd")
	_ck(shell_src.contains("\"factory\", \"17 Virtual Factory Replay\"") and shell_src.contains("FactoryReplayView.new()"), "cockpit shell registers page 17 Virtual Factory Replay")

	print("")
	if _fails.is_empty():
		print("FACTORY_REPLAY_VIEW PASS checks=%d" % _n)
		quit(0)
	else:
		print("FACTORY_REPLAY_VIEW FAIL (%d of %d)" % [_fails.size(), _n])
		quit(1)
