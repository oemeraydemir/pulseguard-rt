class_name FactoryTrace
extends RefCounted

## Player state for a virtual-factory SIMULATION TRACE (schema pulseguard.factory_trace/1, written by tool/factory_replay_export.py).
##
## Contract (same honesty rules as FourArmReplay):
##   * It is a REPLAY of a software simulation (virtual PLC + virtual plant): not live, not QNX, not a PGRT bundle, not physical.
##   * Nothing is interpolated: between two recorded frames the last frame is HELD and reported as held.
##   * The frames are integrity-checked: frames_sha256 is recomputed here from the canonical frame lines and must match.
##     A hash detects edits; it is not an authority (an optional DEMO-PKI signature is verified by the Python tool, not here).
##   * This class is pure: no node, no timer, no socket, no command path.  It cannot drive a PLC, robot or QNX process.

const SCHEMA := "pulseguard.factory_trace/1"
const ZONES := ["RED", "BLUE", "GREEN", "YELLOW"]

var data: Dictionary = {}
var frames: Array = []
var events: Array = []
var problems: PackedStringArray = PackedStringArray()
var valid := false
var pos := 0                 # index of the frame currently applied (HELD semantics)
var t_ms := 0.0              # play head
var playing := false
var speed := 1.0

static func frame_line(fr: Dictionary) -> String:
	var p: Dictionary = fr["plc"]
	var arms := ""
	for a in fr["arms"]:
		arms += str(int(a))
	var ps: PackedStringArray = PackedStringArray()
	for q in fr["products"]:
		ps.append("%d:%d:%s:%s" % [int(q[0]), int(q[1]), "%.3f" % float(q[2]), str(q[3])])
	return "%d|%d|%d|%d|%s|%s\n" % [int(fr["t_ms"]), int(p["state"]), int(p["faults"]), 1 if bool(p["motion"]) else 0, arms, ",".join(ps)]

static func compute_hash(fs: Array) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for fr in fs:
		ctx.update(frame_line(fr).to_utf8_buffer())
	return ctx.finish().hex_encode()

## Returns true when the trace is structurally valid AND its frames hash matches.  Otherwise `problems` says why and nothing is playable.
func load_dict(d) -> bool:
	data = {}
	frames = []
	events = []
	problems = PackedStringArray()
	valid = false
	pos = 0
	t_ms = 0.0
	playing = false
	if not (d is Dictionary):
		problems.append("not an object")
		return false
	var dd: Dictionary = d
	if str(dd.get("schema", "")) != SCHEMA:
		problems.append("schema must be " + SCHEMA)
	var ec = dd.get("evidence_class", {})
	if not (ec is Dictionary) or (ec as Dictionary).get("physical", null) != false or (ec as Dictionary).get("live", null) != false or (ec as Dictionary).get("simulation_trace", null) != true:
		problems.append("evidence_class must say simulation_trace=true, live=false, physical=false")
	var fs = dd.get("frames", [])
	if not (fs is Array) or (fs as Array).is_empty():
		problems.append("no frames")
		return false
	var last := -1.0
	for i in range((fs as Array).size()):
		var f = (fs as Array)[i]
		if not (f is Dictionary) or not (f as Dictionary).has("plc") or not (f as Dictionary).has("arms") or not (f as Dictionary).has("t_ms") or not (f as Dictionary).has("products"):
			problems.append("frame %d is malformed" % i)
			break
		if ((f as Dictionary)["arms"] as Array).size() != 4:
			problems.append("frame %d does not carry exactly four arms" % i)
			break
		if float((f as Dictionary)["t_ms"]) < last:
			problems.append("frame %d goes back in time" % i)
			break
		last = float((f as Dictionary)["t_ms"])
	if int(dd.get("frame_count", -1)) != (fs as Array).size():
		problems.append("frame_count does not match")
	if problems.is_empty() and compute_hash(fs) != str(dd.get("frames_sha256", "")):
		problems.append("frames_sha256 does not match the frames (edited after export)")
	if not problems.is_empty():
		return false
	data = dd
	frames = fs
	events = dd.get("events", []) if dd.get("events", []) is Array else []
	valid = true
	return true

static func load_file(path: String) -> FactoryTrace:
	var tr := FactoryTrace.new()
	if not FileAccess.file_exists(path):
		tr.problems.append("file not found: " + path)
		return tr
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(path))
	tr.load_dict(parsed)
	return tr

func label() -> String:
	return "SIMULATION TRACE (virtual PLC + virtual plant) - REPLAY of a recording: not live, not QNX, not a PGRT bundle, not physical"

func duration_ms() -> float:
	return float(frames[frames.size() - 1]["t_ms"]) if valid else 0.0

## Index of the last frame with t <= ms (the frame that is HELD at ms); 0 before the first frame.
func frame_index_at(ms: float) -> int:
	if not valid:
		return 0
	var lo := 0
	var hi := frames.size() - 1
	var ans := 0
	while lo <= hi:
		var mid := (lo + hi) / 2
		if float(frames[mid]["t_ms"]) <= ms:
			ans = mid
			lo = mid + 1
		else:
			hi = mid - 1
	return ans

func current() -> Dictionary:
	return frames[pos] if valid else {}

func is_held() -> bool:
	return valid and t_ms > float(frames[pos]["t_ms"]) + 0.5

func held_note() -> String:
	if not valid:
		return ""
	if is_held():
		return "held: last recorded frame at %d ms (not interpolated)" % int(frames[pos]["t_ms"])
	return "recorded frame at %d ms" % int(frames[pos]["t_ms"])

func seek_time(ms: float) -> void:
	if not valid:
		return
	t_ms = clampf(ms, 0.0, duration_ms())
	pos = frame_index_at(t_ms)

func step_frame(delta: int) -> void:
	if not valid:
		return
	playing = false
	pos = clampi(pos + delta, 0, frames.size() - 1)
	t_ms = float(frames[pos]["t_ms"])

## UI pace only: simulation time advances by delta_s * speed.  Stops at the recorded end.
func advance(delta_s: float) -> void:
	if not valid or not playing:
		return
	seek_time(t_ms + delta_s * 1000.0 * speed)
	if t_ms >= duration_ms():
		playing = false

func event_index_at(ms: float) -> int:
	var ans := -1
	for i in range(events.size()):
		if float((events[i] as Dictionary)["t_ms"]) <= ms:
			ans = i
		else:
			break
	return ans

func goto_event(k: int) -> bool:
	if k < 0 or k >= events.size():
		return false
	playing = false
	seek_time(float((events[k] as Dictionary)["t_ms"]))
	return true

## Event indices whose kind is in `kinds` (e.g. PLC_STATE, FAULT, SUPERVISOR): the incident-navigation anchors of a trace.
func anchors(kinds: Array) -> Array:
	var out: Array = []
	for i in range(events.size()):
		if kinds.has(str((events[i] as Dictionary).get("kind", ""))):
			out.append(i)
	return out
