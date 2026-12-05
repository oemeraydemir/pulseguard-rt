class_name FactoryReplayView
extends VBoxContainer

## Cockpit page 17 - Virtual Factory Replay (READ-ONLY).
## Plays a recorded SIMULATION TRACE of the virtual factory (virtual PLC + virtual plant, tool/virtual_factory.py): belt, products,
## the four sorting arms, PLC state/faults, and the recorded event log.  Everything shown is a REPLAY of a recording: not live,
## not QNX, not a PGRT evidence bundle, not physical.  Frames are held, never interpolated.  This page has no control path: it cannot
## start a scenario, command a PLC or robot, or touch a QNX process; the only inputs are playback controls and event selection.

const C_OK := Color(0.24, 0.82, 0.54)
const C_BAD := Color(0.94, 0.31, 0.31)
const C_WARN := Color(0.96, 0.72, 0.22)
const C_DIM := Color(0.55, 0.59, 0.66)
const C_ACC := Color(0.28, 0.70, 0.90)
const ZONE_COL := [Color(0.90, 0.30, 0.30), Color(0.30, 0.50, 0.95), Color(0.30, 0.80, 0.45), Color(0.95, 0.80, 0.25)]
const SPEEDS := [1.0, 2.0, 4.0, 8.0, 16.0]

var base := "res://fixtures/factory_traces/"
var trace := FactoryTrace.new()
var banner: Label
var scen_opt: OptionButton
var speed_opt: OptionButton
var play_btn: Button
var scrub: HSlider
var time_lbl: Label
var status: RichTextLabel
var ev_list: ItemList
var info: RichTextLabel
var canvas: Control
var scene3d: FactoryScene3D
var view_opt: OptionButton
var preset_opt: OptionButton
var _index: Array = []
var _scrub_guard := false
var _last_pos := -1

class _Canvas extends Control:
	var tr: FactoryTrace = null
	func _init() -> void:
		custom_minimum_size = Vector2(640, 260)
		size_flags_horizontal = Control.SIZE_EXPAND_FILL
		clip_contents = true
	func _draw() -> void:
		var f := ThemeDB.fallback_font
		draw_rect(Rect2(Vector2.ZERO, size), Color(0.08, 0.10, 0.13))
		if tr == null or not tr.valid:
			draw_string(f, Vector2(16, 28), "no valid trace loaded", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, FactoryReplayView.C_BAD)
			return
		var fr: Dictionary = tr.current()
		var plc: Dictionary = fr["plc"]
		var plant: Dictionary = tr.data.get("plant", {})
		var length := float(plant.get("conveyor_length_m", 12.0))
		var pick: Dictionary = plant.get("arm_pick_x", {})
		var left := 40.0
		var sx := (size.x - 80.0) / length
		var by := size.y * 0.66
		var motion := bool(plc["motion"])
		# belt
		draw_rect(Rect2(left, by, length * sx, 26), Color(0.20, 0.22, 0.27) if motion else Color(0.30, 0.14, 0.14))
		for k in range(int(length) + 1):
			draw_line(Vector2(left + k * sx, by + 26), Vector2(left + k * sx, by + 32), FactoryReplayView.C_DIM, 1.0)
		draw_string(f, Vector2(left, by + 48), "0 m", HORIZONTAL_ALIGNMENT_LEFT, -1, 11, FactoryReplayView.C_DIM)
		draw_string(f, Vector2(left + length * sx - 90, by + 48), "reject end %d m" % int(length), HORIZONTAL_ALIGNMENT_LEFT, -1, 11, FactoryReplayView.C_DIM)
		# arms
		var arms: Array = fr["arms"]
		var names := ["IDLE", "BUSY", "DONE"]
		for i in range(4):
			var px := float(pick.get(str(i + 1), 4.0 + 2.5 * i))
			var cx := left + px * sx
			var st := int(arms[i])
			var col := FactoryReplayView.C_DIM if st == 0 else (FactoryReplayView.C_WARN if st == 1 else FactoryReplayView.C_OK)
			draw_rect(Rect2(cx - 34, by - 118, 68, 62), Color(0.13, 0.15, 0.19))
			draw_rect(Rect2(cx - 34, by - 118, 68, 62), FactoryReplayView.ZONE_COL[i], false, 2.0)
			draw_string(f, Vector2(cx - 30, by - 100), FactoryTrace.ZONES[i], HORIZONTAL_ALIGNMENT_LEFT, -1, 12, FactoryReplayView.ZONE_COL[i])
			draw_string(f, Vector2(cx - 30, by - 82), "arm %d" % (i + 1), HORIZONTAL_ALIGNMENT_LEFT, -1, 11, FactoryReplayView.C_DIM)
			draw_string(f, Vector2(cx - 30, by - 64), names[clampi(st, 0, 2)], HORIZONTAL_ALIGNMENT_LEFT, -1, 12, col)
			draw_line(Vector2(cx, by - 56), Vector2(cx, by), col, 3.0 if st == 1 else 1.0)
		# products
		for q in fr["products"]:
			var x := left + float(q[2]) * sx
			var c: Color = FactoryReplayView.ZONE_COL[clampi(int(q[1]) - 1, 0, 3)]
			var code := str(q[3])
			if code == "B":
				draw_circle(Vector2(x, by + 13), 9.0, c)
			elif code == "S":
				draw_circle(Vector2(x, by + 13), 9.0, c)
				draw_arc(Vector2(x, by + 13), 13.0, 0, TAU, 24, FactoryReplayView.C_OK, 2.0)
			else:
				draw_line(Vector2(x - 8, by + 5), Vector2(x + 8, by + 21), FactoryReplayView.C_BAD, 3.0)
				draw_line(Vector2(x - 8, by + 21), Vector2(x + 8, by + 5), FactoryReplayView.C_BAD, 3.0)
		# PLC badge
		var sname: String = (tr.data["labels"]["plc_state"] as Array)[clampi(int(plc["state"]), 0, 3)]
		var sc := FactoryReplayView.C_OK if int(plc["state"]) == 1 else (FactoryReplayView.C_WARN if int(plc["state"]) == 2 else FactoryReplayView.C_BAD)
		draw_string(f, Vector2(12, 22), "VIRTUAL PLC: " + sname, HORIZONTAL_ALIGNMENT_LEFT, -1, 15, sc)
		draw_string(f, Vector2(12, 42), "belt: " + ("RUNNING" if motion else "DE-ENERGISED"), HORIZONTAL_ALIGNMENT_LEFT, -1, 13, FactoryReplayView.C_OK if motion else FactoryReplayView.C_BAD)
		draw_string(f, Vector2(size.x - 330, 22), "SIMULATION REPLAY - not live, not physical", HORIZONTAL_ALIGNMENT_LEFT, -1, 12, FactoryReplayView.C_WARN)

func _init() -> void:
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 6)
	var title := Label.new()
	title.text = "VIRTUAL FACTORY REPLAY (read-only)"
	title.add_theme_color_override("font_color", C_ACC)
	title.add_theme_font_size_override("font_size", 14)
	add_child(title)
	banner = Label.new()
	banner.add_theme_color_override("font_color", C_WARN)
	banner.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(banner)
	var bar := HBoxContainer.new()
	add_child(bar)
	var l := Label.new()
	l.text = "Scenario"
	bar.add_child(l)
	scen_opt = OptionButton.new()
	scen_opt.item_selected.connect(_on_scenario)
	bar.add_child(scen_opt)
	play_btn = _btn(bar, "Play", _on_play)
	_btn(bar, "|<", func() -> void: _seek(0.0))
	_btn(bar, "< frame", func() -> void: trace.step_frame(-1); _refresh())
	_btn(bar, "frame >", func() -> void: trace.step_frame(1); _refresh())
	speed_opt = OptionButton.new()
	for s in SPEEDS:
		speed_opt.add_item("%dx" % int(s))
	speed_opt.item_selected.connect(func(i: int) -> void: trace.speed = float(SPEEDS[i]))
	bar.add_child(speed_opt)
	view_opt = OptionButton.new()
	view_opt.add_item("2D view")
	view_opt.add_item("3D view")
	view_opt.item_selected.connect(_on_view)
	bar.add_child(view_opt)
	preset_opt = OptionButton.new()
	for pn in ["overview", "side", "top"]:
		preset_opt.add_item(pn)
	preset_opt.item_selected.connect(func(i: int) -> void: scene3d.set_preset(preset_opt.get_item_text(i)))
	preset_opt.visible = false
	bar.add_child(preset_opt)
	time_lbl = Label.new()
	time_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bar.add_child(time_lbl)
	scrub = HSlider.new()
	scrub.step = 10.0
	scrub.value_changed.connect(_on_scrub)
	add_child(scrub)
	canvas = _Canvas.new()
	add_child(canvas)
	scene3d = FactoryScene3D.new()
	scene3d.visible = false
	add_child(scene3d)
	status = RichTextLabel.new()
	status.bbcode_enabled = true
	status.fit_content = true
	status.scroll_active = false
	add_child(status)
	var split := HSplitContainer.new()
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(split)
	ev_list = ItemList.new()
	ev_list.custom_minimum_size = Vector2(430, 140)
	ev_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	ev_list.item_selected.connect(_on_event)
	split.add_child(ev_list)
	info = RichTextLabel.new()
	info.bbcode_enabled = true
	info.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	split.add_child(info)
	var foot := Label.new()
	foot.text = "Read-only: this page replays a recording. It cannot start a scenario or command a PLC, robot or QNX process."
	foot.add_theme_color_override("font_color", C_DIM)
	add_child(foot)
	set_process(true)

func _btn(parent: Node, text: String, cb: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.focus_mode = Control.FOCUS_NONE
	b.pressed.connect(cb)
	parent.add_child(b)
	return b

func _ready() -> void:
	load_index()

## Reads index.json from `base`; selects the first trace.  A missing/invalid index is shown, never papered over.
func load_index() -> void:
	scen_opt.clear()
	_index = []
	var p := base + "index.json"
	if not FileAccess.file_exists(p):
		banner.text = "No factory traces found in " + base + " (export them with: python tool/factory_replay_export.py export godot/fixtures/factory_traces)"
		return
	var idx = JSON.parse_string(FileAccess.get_file_as_string(p))
	if not (idx is Dictionary):
		banner.text = "index.json is not valid"
		return
	for t in (idx as Dictionary).get("traces", []):
		_index.append(t)
		scen_opt.add_item(str((t as Dictionary)["scenario"]))
	if not _index.is_empty():
		select_scenario(0)

func select_scenario(i: int) -> void:
	if i < 0 or i >= _index.size():
		return
	scen_opt.select(i)
	trace = FactoryTrace.load_file(base + str((_index[i] as Dictionary)["file"]))
	trace.speed = float(SPEEDS[speed_opt.selected]) if speed_opt.selected >= 0 else 1.0
	(canvas as _Canvas).tr = trace
	if not trace.valid:
		banner.text = "TRACE REJECTED: " + "; ".join(trace.problems)
		banner.add_theme_color_override("font_color", C_BAD)
		ev_list.clear()
		info.text = ""
		scrub.max_value = 0
		_refresh()
		return
	banner.add_theme_color_override("font_color", C_WARN)
	banner.text = trace.label()
	scrub.max_value = trace.duration_ms()
	ev_list.clear()
	for e in trace.events:
		ev_list.add_item("%7.2f s  %s" % [float((e as Dictionary)["t_ms"]) / 1000.0, str((e as Dictionary)["text"])])
	var lines := "[b]%s[/b]\n%s\n\n[b]Recorded scenario checks[/b]\n" % [str(trace.data.get("scenario", "")), str(trace.data.get("description", ""))]
	for c in trace.data.get("checks", []):
		lines += "%s %s\n" % ["[color=#3dd18a]PASS[/color]" if bool((c as Dictionary)["ok"]) else "[color=#f05050]FAIL[/color]", str((c as Dictionary)["name"])]
	lines += "\n[b]Not recorded[/b]\n"
	for n in trace.data.get("not_recorded", []):
		lines += "- %s\n" % str(n)
	lines += "\nframes_sha256 %s (recomputed here: match)" % str(trace.data.get("frames_sha256", "")).substr(0, 16)
	info.text = lines
	_last_pos = -1
	_seek(0.0)

func _on_scenario(i: int) -> void:
	select_scenario(i)

func _on_view(i: int) -> void:
	canvas.visible = (i == 0)
	scene3d.visible = (i == 1)
	preset_opt.visible = (i == 1)
	_refresh()

func _on_play() -> void:
	if not trace.valid:
		return
	if not trace.playing and trace.t_ms >= trace.duration_ms():
		trace.seek_time(0.0)
	trace.playing = not trace.playing
	_refresh()

func _on_scrub(v: float) -> void:
	if _scrub_guard:
		return
	trace.playing = false
	trace.seek_time(v)
	_refresh()

func _on_event(k: int) -> void:
	trace.goto_event(k)
	_refresh()

func _seek(ms: float) -> void:
	trace.playing = false
	trace.seek_time(ms)
	_refresh()

func _process(delta: float) -> void:
	if trace.valid and trace.playing:
		trace.advance(delta)
		_refresh()

func _refresh() -> void:
	play_btn.text = "Pause" if trace.playing else "Play"
	if not trace.valid:
		time_lbl.text = ""
		status.text = ""
		canvas.queue_redraw()
		return
	_scrub_guard = true
	scrub.value = trace.t_ms
	_scrub_guard = false
	time_lbl.text = "t = %.2f s / %.2f s   %s" % [trace.t_ms / 1000.0, trace.duration_ms() / 1000.0, trace.held_note()]
	var fr := trace.current()
	var plc: Dictionary = fr["plc"]
	var faults := PackedStringArray()
	var bits := int(plc["faults"])
	for b in [[1, "HB_TIMEOUT"], [2, "COMMS_LOST"], [4, "SENSOR_FAULT"]]:
		if bits & int(b[0]):
			faults.append(str(b[1]))
	var ack: String = (trace.data["labels"]["ack"] as Array)[clampi(int(plc["ack"]), 0, 5)]
	var cn: Dictionary = fr.get("counters", {})
	var sb: Array = cn.get("sorted_by_arm", [0, 0, 0, 0])
	var pname: String = (trace.data["labels"]["plc_state"] as Array)[clampi(int(plc["state"]), 0, 3)]
	status.text = "PLC: [b]%s[/b]    faults: [color=%s]%s[/color]    last command: seq %d, %s    sorted per arm (R/B/G/Y): %d / %d / %d / %d    rejected: %d    spawned: %d" % [
		pname, "#f05050" if not faults.is_empty() else "#3dd18a", ", ".join(faults) if not faults.is_empty() else "none", int(plc["ack_seq"]), ack,
		int(sb[0]), int(sb[1]), int(sb[2]), int(sb[3]), int(cn.get("rejected", 0)), int(cn.get("spawned", 0))]
	var ek := trace.event_index_at(trace.t_ms)
	if ek >= 0 and ek < ev_list.item_count and not ev_list.is_selected(ek):
		ev_list.deselect_all()
		ev_list.select(ek)
		ev_list.ensure_current_is_visible()
	canvas.queue_redraw()
	if scene3d.visible:
		scene3d.apply_trace(trace)
