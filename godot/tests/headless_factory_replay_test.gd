extends SceneTree

## Headless test for FactoryTrace (virtual-factory SIMULATION trace player).  EVIDENCE CLASS: SIMULATION / SYNTHETIC.
## Run: godot --headless --path godot --script res://tests/headless_factory_replay_test.gd     Exit 0 = PASS.

var _fails: PackedStringArray = PackedStringArray()
var _n := 0
const DIR := "res://fixtures/factory_traces/"

func _ck(cond: bool, msg: String) -> void:
	_n += 1
	if cond:
		print("PASS  ", msg)
	else:
		_fails.append(msg)
		print("FAIL  ", msg)

func _load(name: String) -> FactoryTrace:
	return FactoryTrace.load_file(DIR + name + ".json")

func _raw(name: String) -> Dictionary:
	return JSON.parse_string(FileAccess.get_file_as_string(DIR + name + ".json"))

func _initialize() -> void:
	print("== Factory replay tests ==")
	var idx = JSON.parse_string(FileAccess.get_file_as_string(DIR + "index.json"))
	_ck(idx is Dictionary and (idx as Dictionary).get("provenance", "") == "SIMULATION/SYNTHETIC", "index is labelled SIMULATION/SYNTHETIC")
	var names: Array = []
	for t in (idx as Dictionary).get("traces", []):
		names.append(str((t as Dictionary)["scenario"]))
	_ck(names.size() == 8, "8 scenario traces are indexed")

	# 1. every shipped trace loads and its recomputed frames hash matches the exporter's
	for n in names:
		var tr := _load(n)
		_ck(tr.valid, "%s loads, structure valid, frames_sha256 recomputed in Godot matches Python" % n)
		_ck(tr.label().contains("SIMULATION") and tr.label().contains("not live") and tr.label().contains("not physical"), "%s label says simulation / not live / not physical" % n)

	# 2. invariants over every recorded frame of every trace
	var bad_motion := 0
	var bad_x := 0
	var frames_total := 0
	for n in names:
		var tr := _load(n)
		for fr in tr.frames:
			frames_total += 1
			var p: Dictionary = fr["plc"]
			if bool(p["motion"]) and int(p["state"]) != 1:
				bad_motion += 1
			for q in fr["products"]:
				if float(q[2]) < 0.0 or float(q[2]) > 12.5:
					bad_x += 1
	_ck(frames_total > 4000, "invariants checked over %d frames" % frames_total)
	_ck(bad_motion == 0, "belt motion is never on while the PLC is not in RUN (all traces)")
	_ck(bad_x == 0, "no product outside the belt (all traces)")

	# 3. tampering is rejected
	var base := _raw("conveyor_jam")
	var t1: Dictionary = base.duplicate(true)
	t1["frames"][50]["plc"]["state"] = (int(t1["frames"][50]["plc"]["state"]) + 1) % 4
	var tr1 := FactoryTrace.new()
	_ck(not tr1.load_dict(t1) and str(tr1.problems).contains("frames_sha256"), "edited frame is rejected by the hash")
	var t2: Dictionary = base.duplicate(true)
	(t2["evidence_class"] as Dictionary)["physical"] = true
	_ck(not FactoryTrace.new().load_dict(t2), "a trace claiming physical=true is rejected")
	var t2b: Dictionary = base.duplicate(true)
	(t2b["evidence_class"] as Dictionary)["live"] = true
	_ck(not FactoryTrace.new().load_dict(t2b), "a trace claiming live=true is rejected")
	var t3: Dictionary = base.duplicate(true)
	t3["frames"][7]["t_ms"] = 0
	t3["frames_sha256"] = FactoryTrace.compute_hash(t3["frames"])        # attacker re-hashes: the structure check must still refuse
	var tr3 := FactoryTrace.new()
	_ck(not tr3.load_dict(t3) and str(tr3.problems).contains("back in time"), "time going backwards is rejected even when the hash is recomputed")
	var t4: Dictionary = base.duplicate(true)
	t4["frames"][3]["arms"] = [0, 0, 0]
	t4["frames_sha256"] = FactoryTrace.compute_hash(t4["frames"])
	var tr4 := FactoryTrace.new()
	_ck(not tr4.load_dict(t4) and str(tr4.problems).contains("four arms"), "a frame with three arms is rejected even when the hash is recomputed")
	var t5: Dictionary = base.duplicate(true)
	t5["schema"] = "something/else"
	_ck(not FactoryTrace.new().load_dict(t5), "wrong schema is rejected")
	_ck(not FactoryTrace.new().load_dict("not a dict"), "non-object input is rejected")
	var inv := FactoryTrace.new()
	inv.load_dict(t1)
	inv.seek_time(5000.0)
	_ck(inv.current().is_empty() and inv.duration_ms() == 0.0, "a rejected trace exposes nothing to play")

	# 4. HELD semantics, stepping and playing
	var jam := _load("conveyor_jam")
	var i := 100
	var ta := float(jam.frames[i]["t_ms"])
	var tb := float(jam.frames[i + 1]["t_ms"])
	jam.seek_time((ta + tb) / 2.0)
	_ck(jam.pos == i and jam.is_held() and jam.held_note().begins_with("held"), "between two recorded frames the earlier one is HELD and reported as held")
	jam.seek_time(tb)
	_ck(jam.pos == i + 1 and not jam.is_held(), "at a recorded time the frame is exact, not held")
	jam.step_frame(-1000000)
	_ck(jam.pos == 0, "stepping back clamps at the first frame")
	jam.step_frame(1000000)
	_ck(jam.pos == jam.frames.size() - 1, "stepping forward clamps at the last frame")
	jam.seek_time(0.0)
	jam.playing = true
	jam.speed = 4.0
	jam.advance(1.0)
	_ck(absf(jam.t_ms - 4000.0) < 0.01 and jam.playing, "advance(1 s) at 4x moves the play head 4000 ms")
	jam.advance(1000.0)
	_ck(jam.t_ms == jam.duration_ms() and not jam.playing, "playback stops at the recorded end")
	jam.playing = false
	jam.seek_time(10.0)
	jam.advance(5.0)
	_ck(jam.t_ms == 10.0, "advance does nothing while paused")

	# 5. incident navigation on the jam: SAFE_STOP latched -> STOPPED -> belt de-energised -> ... -> RUN again
	var jn := _load("conveyor_jam")
	var ev_stop := -1
	var ev_run_again := -1
	for k in range(jn.events.size()):
		var tx := str((jn.events[k] as Dictionary)["text"])
		if tx == "PLC RUN -> STOPPED" and ev_stop < 0:
			ev_stop = k
		if tx == "PLC STOPPED -> RUN":
			ev_run_again = k
	_ck(ev_stop >= 0 and ev_run_again > ev_stop, "jam trace contains STOPPED and a later explicit return to RUN")
	jn.goto_event(ev_stop)
	_ck(int(jn.current()["plc"]["state"]) == 2 and not bool(jn.current()["plc"]["motion"]), "at the STOPPED event the held frame shows STOPPED and belt off")
	jn.goto_event(ev_run_again)
	_ck(int(jn.current()["plc"]["state"]) == 1, "at the return-to-RUN event the frame shows RUN")
	var sup: Array = jn.anchors(["SUPERVISOR"])
	_ck(sup.size() >= 2, "supervisor latch and release are navigable anchors")
	_ck(not jn.goto_event(99999) and not jn.goto_event(-1), "an invalid event index does not move the play head")

	# 6. heartbeat timeout: fault bit, belt off, and that recovery was an explicit reset
	var hb := _load("heartbeat_timeout")
	var fk: Array = hb.anchors(["FAULT"])
	_ck(fk.size() >= 1, "heartbeat trace has a FAULT anchor")
	hb.goto_event(int(fk[0]))
	_ck((int(hb.current()["plc"]["faults"]) & 1) == 1 and not bool(hb.current()["plc"]["motion"]), "at the FAULT event: HB_TIMEOUT latched and belt off")
	var texts := ""
	for e in hb.events:
		texts += str((e as Dictionary)["text"]) + "\n"
	_ck(texts.contains("heartbeat stopped") and texts.contains("heartbeat resumed"), "controller heartbeat stop/resume are recorded events")

	# 7. strict vs defer shows the real difference
	var st := _load("close_pair_strict")
	var df := _load("close_pair_defer")
	var st_txt := ""
	for e in st.events:
		st_txt += str((e as Dictionary)["text"]) + "\n"
	var df_txt := ""
	for e in df.events:
		df_txt += str((e as Dictionary)["text"]) + "\n"
	_ck(st_txt.contains("rejected_arm_busy") and not df_txt.contains("rejected_arm_busy"), "strict policy records the PLC's arm-busy refusal, defer does not")
	var last_df: Dictionary = (df.frames[df.frames.size() - 1] as Dictionary)["counters"]
	var last_st: Dictionary = (st.frames[st.frames.size() - 1] as Dictionary)["counters"]
	_ck(int(((last_df["sorted_by_arm"]) as Array)[1]) == 2 and int(last_st["rejected"]) == 1, "final counters: defer sorted 2 by arm 2; strict left 1 on the reject end")

	print("")
	if _fails.is_empty():
		print("FACTORY_REPLAY PASS checks=%d" % _n)
		quit(0)
	else:
		print("FACTORY_REPLAY FAIL (%d of %d)" % [_fails.size(), _n])
		quit(1)
