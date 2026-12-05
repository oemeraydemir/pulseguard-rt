class_name FourArmReplay
extends RefCounted

## Digital-Twin replay of the RECORDED four-arm state (RED / BLUE / GREEN / YELLOW).
##
## Consumes ONLY the `replay.frames` list that pgrt (tool/pgrt/incident.py) built from recorded events.  It keeps no plant
## model of its own and has no business logic: it applies recorded FOUR_ARM frames in their recorded (bundle) order.
##   * Nothing is interpolated: between two recorded snapshots the last one is HELD and labelled "held, not observed".
##   * No motion frame is created for unrecorded time; playback pace is a UI pace, not recorded timing.
##   * A BOUNDARY frame (clock domain or session changed) is surfaced explicitly; the state held across it is marked
##     DISCONTINUITY and is never presented as one continuous stream.
##   * Everything shown is a REPLAY of a recorded bundle (historical, not live) of SIMULATED plant data (not physical).
##   * Step-back re-applies the recorded frames from the start; it never invents state.
## No control path exists here: the replay cannot command a PLC, robot, AMR or QNX process.

const PACE_S := 0.6                 # UI playback pace: one recorded frame per PACE_S (not recorded timing)

var frames: Array = []              # recorded frames (all kinds), bundle order
var _fa_idx: Array = []             # indices of FOUR_ARM frames inside `frames`
var pos := -1                       # index into `frames` of the last applied frame (-1 = before the first)
var playing := false
var _acc := 0.0
var evidence_class: Dictionary = {}
var meta: Dictionary = {}
var primary_layer := ""              # ONE source layer drives the twin; frames of another layer never replace its state
var _twin_idx: Array = []            # indices (into `frames`) of four-arm frames of the primary layer
var _twin_set: Dictionary = {}       # same indices as a set (O(1) membership)
var _twin_break: Dictionary = {}     # frame index -> reason: this twin frame starts a NEW source segment (clock or cell session changed)
var anchors: Array = []              # pgrt incident anchors (frame_id, ref, four_arm_before_frame / after_frame, affected_arm = NOT_ASSERTED)

## frames: replay.frames from the pgrt incident JSON.  Anything that is not a Dictionary is dropped and counted.
func load_frames(replay: Dictionary) -> void:
	frames.clear()
	_fa_idx.clear()
	pos = -1
	playing = false
	_acc = 0.0
	evidence_class = replay.get("evidence_class", {}) if replay.get("evidence_class", {}) is Dictionary else {}
	var dropped := 0
	for f in replay.get("frames", []):
		if f is Dictionary:
			frames.append(f)
		else:
			dropped += 1
	for i in range(frames.size()):
		if str((frames[i] as Dictionary).get("kind", "")) == "EVENT" and (frames[i] as Dictionary).get("four_arm", null) is Dictionary:
			_fa_idx.append(i)
	_select_primary_layer()
	anchors.clear()
	for a in replay.get("incident_anchors", []):
		if a is Dictionary and int((a as Dictionary).get("frame_id", -1)) >= 0 and int((a as Dictionary).get("frame_id", -1)) < frames.size():
			anchors.append(a)
	meta = {"dropped_non_object_frames": dropped, "four_arm_frames": _fa_idx.size(), "twin_frames": _twin_idx.size(), "primary_layer": primary_layer, "anchors": anchors.size(), "truncated": bool(replay.get("truncated", false))}

## Picks the layer that drives the twin: the PLC-adapter/cell observation if recorded, else the bridge-reported one.  Two layers are never
## interleaved into one twin state.  Also marks where a new source segment starts (clock or cell session differs from the previous twin frame).
func _select_primary_layer() -> void:
	_twin_idx.clear()
	_twin_set.clear()
	_twin_break.clear()
	primary_layer = ""
	var layers := {}
	for i in _fa_idx:
		var fa: Dictionary = (frames[i] as Dictionary)["four_arm"]
		layers[str(fa.get("layer", (frames[i] as Dictionary).get("layer", "")))] = true
	if layers.has("plc_adapter_cell"):
		primary_layer = "plc_adapter_cell"
	elif not layers.is_empty():
		var ks: Array = layers.keys()
		ks.sort()
		primary_layer = str(ks[0])
	var prev := -1
	for i in _fa_idx:
		var f: Dictionary = frames[i]
		var fa: Dictionary = f["four_arm"]
		if str(fa.get("layer", f.get("layer", ""))) != primary_layer:
			continue
		_twin_idx.append(i)
		_twin_set[i] = true
		if prev >= 0:
			var pf: Dictionary = frames[prev]
			var pfa: Dictionary = pf["four_arm"]
			if str(pf.get("clock", "")) != str(f.get("clock", "")):
				_twin_break[i] = "clock domain changed"
			elif str(pfa.get("cell_session", "")) != str(fa.get("cell_session", "")):
				_twin_break[i] = "cell session changed"
		prev = i

func twin_frame_count() -> int:
	return _twin_idx.size()

## Frame index of a recorded event reference {run_id, seq}; -1 if no frame carries it.
func frame_for_ref(ref: Dictionary) -> int:
	for i in range(frames.size()):
		var r = (frames[i] as Dictionary).get("ref", null)
		if r is Dictionary and str((r as Dictionary).get("run_id", "")) == str(ref.get("run_id", "")) and int((r as Dictionary).get("seq", -1)) == int(ref.get("seq", -2)):
			return i
	return -1

## Seek to a frame (-1 = before the first).  Exact recorded frames only; nothing is interpolated.
func seek_frame(i: int) -> void:
	if frames.is_empty():
		return
	playing = false
	pos = clampi(i, -1, frames.size() - 1)

func seek_start() -> void:
	seek_frame(-1)

## Jump to the previous/next recorded twin (four-arm, primary layer) frame.  Returns false if there is none in that direction.
func step_state(delta: int) -> bool:
	playing = false
	if delta == 0 or _twin_idx.is_empty():
		return false
	if delta > 0:
		for i in _twin_idx:
			if i > pos:
				pos = i
				return true
	else:
		for k in range(_twin_idx.size() - 1, -1, -1):
			if _twin_idx[k] < pos:
				pos = _twin_idx[k]
				return true
	return false

## Incident navigation.  Selecting an anchor positions the replay AT the recorded event frame; the nearest four-arm frames before/after
## (same segment only) are offered via anchor_four_arm_frames().  The affected arm is never inferred.
func goto_anchor(k: int) -> bool:
	if k < 0 or k >= anchors.size():
		return false
	seek_frame(int((anchors[k] as Dictionary).get("frame_id", -1)))
	return true

func anchor_four_arm_frames(k: int) -> Dictionary:
	if k < 0 or k >= anchors.size():
		return {}
	var a: Dictionary = anchors[k]
	return {"before": int(a.get("four_arm_before_frame", -1)) if a.get("four_arm_before_frame", null) != null else -1,
		"after": int(a.get("four_arm_after_frame", -1)) if a.get("four_arm_after_frame", null) != null else -1,
		"basis": str(a.get("four_arm_basis", "")), "affected_arm": "NOT_ASSERTED"}

func has_four_arm() -> bool:
	return not _fa_idx.is_empty()

func at_end() -> bool:
	return not frames.is_empty() and pos >= frames.size() - 1

func play() -> void:
	if frames.is_empty():
		return
	if at_end():
		reset()
	playing = true
	_acc = PACE_S

func pause() -> void:
	playing = false

func reset() -> void:
	pos = -1
	playing = false
	_acc = 0.0

func step(delta: int) -> void:
	if frames.is_empty():
		return
	playing = false
	pos = clampi(pos + delta, -1, frames.size() - 1)

func seek_end() -> void:
	playing = false
	pos = frames.size() - 1

func tick(dt: float) -> void:
	if not playing:
		return
	_acc += dt
	while _acc >= PACE_S and playing:
		_acc -= PACE_S
		if pos >= frames.size() - 1:
			playing = false           # defined end of replay
			return
		pos += 1

## Reconstructs the displayed state from frames[0..pos] ONLY (the exact recorded prefix: step-back and seek re-derive it, they never
## restore anything from a separate copy).  Only primary-layer four-arm frames hold state.
func current_state() -> Dictionary:
	var held: Dictionary = {}
	var held_idx := -1
	var boundary_since_held := false
	var boundaries := 0
	var last_boundary: Dictionary = {}
	var segment := 0
	var segment_start := false
	for i in range(0, pos + 1):
		var f: Dictionary = frames[i]
		var kind := str(f.get("kind", ""))
		if kind == "BOUNDARY":
			boundaries += 1
			last_boundary = f
			if held_idx >= 0:
				boundary_since_held = true
		elif kind == "EVENT" and f.get("four_arm", null) is Dictionary and _twin_set.has(i):
			held = f["four_arm"]
			held_idx = i
			boundary_since_held = false
			if _twin_break.has(i):
				segment += 1
			segment_start = _twin_break.has(i) and i == pos
	return {"held": held, "held_frame": held_idx, "pos": pos, "total": frames.size(),
		"boundary_after_held": boundary_since_held, "boundaries_passed": boundaries, "last_boundary": last_boundary,
		"playing": playing, "at_end": at_end(), "evidence_class": evidence_class, "layer": primary_layer,
		"segment": segment, "segment_start": segment_start,
		"frames_since_held": (pos - held_idx) if held_idx >= 0 else -1}

## THE twin contract for this replay position (identical shape to the live one).  The 3D scene receives only this.
func twin_state() -> Dictionary:
	return FourArmTwinState.from_replay(current_state())

## The OverviewFourArm model for the current replay position (pure; pgrt-supplied values are shown as-is).
func overview_model() -> Dictionary:
	var st := current_state()
	var fa: Dictionary = st["held"]
	var arms: Array = []
	var status := "NOT_RECORDED"
	var detail := "replay is before the first recorded four-arm snapshot (or the bundle holds none)"
	if not fa.is_empty():
		status = str(fa.get("status", "NOT_RECORDED"))
		detail = str(fa.get("detail", "")) if fa.get("detail", null) is String else ""
		var zs = fa.get("zones", null)
		for i in range(4):
			var z = (zs as Array)[i] if (zs is Array and (zs as Array).size() == 4) else null
			arms.append(OverviewFourArm.arm_view(BridgeSnapshot.FA_ZONES[i], i, z if z is Dictionary else {}, status))
	else:
		for i in range(4):
			arms.append(OverviewFourArm.arm_view(BridgeSnapshot.FA_ZONES[i], i, {}, status))
	var qual: PackedStringArray = []
	if bool(st["boundary_after_held"]):
		qual.append("SESSION/CLOCK DISCONTINUITY after the held snapshot — not one continuous stream")
	if int(st["frames_since_held"]) > 0:
		qual.append("held for %d recorded frame(s): arm state between records is NOT recorded" % int(st["frames_since_held"]))
	return {"kind": "REPLAY", "badge": "REPLAY · RECORDED · SIMULATED", "arms": arms, "four_arm_status": status, "four_arm_detail": detail,
		"zones": {"RED": "NOT AVAILABLE", "BLUE": "NOT AVAILABLE", "GREEN": "NOT AVAILABLE", "YELLOW": "NOT AVAILABLE"},
		"reject": "NOT AVAILABLE", "safety": "NOT PART OF THIS RECORDING (replay never shows protective state)",
		"device_io": "DEVICE I/O: NOT CONFIGURED",
		"note": "frame %d/%d · %s%s" % [int(st["pos"]) + 1, int(st["total"]), "PLAYING" if bool(st["playing"]) else ("END OF REPLAY" if bool(st["at_end"]) else "PAUSED"),
			(" · " + " · ".join(qual)) if not qual.is_empty() else ""],
		"replay": st}
