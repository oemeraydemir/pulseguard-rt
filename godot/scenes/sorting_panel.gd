extends CanvasLayer

## PulseGuard RT — Phase 2.0 Task 3: compact operator panel for the sorting cell
## digital twin.  Read-only: it only presents the model state; it never changes
## production logic.  Labels are intentionally compact and do not cover the 3D
## cell.

const BG := Color(0.055, 0.068, 0.088, 0.92)
const PANEL := Color(0.100, 0.125, 0.160, 0.94)
const BORDER := Color(0.200, 0.240, 0.300)
const TEXT := Color(0.920, 0.940, 0.960)
const MUTED := Color(0.580, 0.630, 0.700)
const ACCENT := Color(0.280, 0.700, 0.900)
const GOOD := Color(0.240, 0.820, 0.520)
const WARN := Color(0.980, 0.720, 0.220)
const BAD := Color(0.940, 0.320, 0.300)

var _cell: Node3D
var _labels := {}
var _acc := 0.0

func setup(cell: Node3D) -> void:
	_cell = cell
	_build()

func _build() -> void:
	var panel := PanelContainer.new()
	panel.set_anchors_preset(Control.PRESET_TOP_LEFT)
	panel.position = Vector2(14, 12)
	var sb := StyleBoxFlat.new()
	sb.bg_color = PANEL
	sb.set_corner_radius_all(10)
	sb.set_border_width_all(1)
	sb.set_border_color(BORDER)
	sb.set_content_margin_all(12)
	panel.add_theme_stylebox_override("panel", sb)
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 4)
	panel.add_child(vb)

	var title := Label.new()
	title.text = "SORTING CELL — DIGITAL TWIN (source label shown below; production state owned by the C model)"
	title.add_theme_font_size_override("font_size", 12)
	title.add_theme_color_override("font_color", ACCENT)
	vb.add_child(title)

	var line := ColorRect.new()
	line.color = BORDER
	line.custom_minimum_size = Vector2(420, 1)
	vb.add_child(line)

	_add_kv(vb, "PLC STATE", "step", TEXT)
	_add_kv(vb, "ACTIVE PKG", "pkg", TEXT)
	_add_kv(vb, "COLOR", "color", TEXT)
	_add_kv(vb, "WEIGHT", "weight", TEXT)
	_add_kv(vb, "DIMENSIONS (LxWxH)", "dims", TEXT)
	_add_kv(vb, "MEASUREMENT", "meas", MUTED)
	_add_kv(vb, "CLASSIFICATION", "classification", MUTED)
	_add_kv(vb, "DESTINATION", "destination", ACCENT)

	var line2 := ColorRect.new()
	line2.color = BORDER
	line2.custom_minimum_size = Vector2(420, 1)
	vb.add_child(line2)

	var counters := HBoxContainer.new()
	counters.add_theme_constant_override("separation", 10)
	vb.add_child(counters)
	for key in ["A", "B", "C", "MAN", "REJ"]:
		var c := VBoxContainer.new()
		c.add_theme_constant_override("separation", 0)
		var cap := Label.new()
		cap.text = key
		cap.add_theme_font_size_override("font_size", 10)
		cap.add_theme_color_override("font_color", MUTED)
		c.add_child(cap)
		var val := Label.new()
		val.text = "0"
		val.add_theme_font_size_override("font_size", 22)
		val.add_theme_color_override("font_color", TEXT)
		c.add_child(val)
		counters.add_child(c)
		_labels["cnt_" + key] = val

	var cyc := Label.new()
	cyc.name = "Cycles"
	vb.add_child(cyc)
	_labels["cycles"] = cyc

	var status := Label.new()
	status.name = "Status"
	vb.add_child(status)
	_labels["status"] = status

	var note := Label.new()
	note.text = "Display only. FIXTURE = host trace of the C model (tool/trace_gen.c); LIVE_QNX_TELEMETRY only when the bridge supplies it. Values the source does not provide show NOT_AVAILABLE."
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	note.custom_minimum_size = Vector2(420, 0)
	note.add_theme_font_size_override("font_size", 9)
	note.add_theme_color_override("font_color", MUTED)
	vb.add_child(note)

	add_child(panel)

func _add_kv(parent: Node, cap: String, key: String, col: Color) -> void:
	var hb := HBoxContainer.new()
	hb.add_theme_constant_override("separation", 8)
	var k := Label.new()
	k.text = cap
	k.custom_minimum_size = Vector2(120, 0)
	k.add_theme_font_size_override("font_size", 11)
	k.add_theme_color_override("font_color", MUTED)
	hb.add_child(k)
	var v := Label.new()
	v.text = "--"
	v.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	v.add_theme_font_size_override("font_size", 13)
	v.add_theme_color_override("font_color", col)
	hb.add_child(v)
	parent.add_child(hb)
	_labels[key] = v

func _process(dt: float) -> void:
	if _cell == null:
		return
	_acc += dt
	if _acc < 0.15:
		return
	_acc = 0.0
	_update()

func _update() -> void:
	var h: Dictionary = _cell.get_hud_data()
	_labels["step"].text = h["step"]
	var na := ProductionAdapter.NA
	if h["has_current"]:
		_labels["pkg"].text = "PKG %d" % int(h["id"]) if int(h["id"]) >= 0 else na
		_labels["color"].text = h["color"]
		_labels["weight"].text = h["weight_txt"]
		_labels["dims"].text = h["dims_txt"]
		_labels["meas"].text = h["meas"]
		_labels["classification"].text = h["classification"]
		_labels["destination"].text = h["destination"]
	else:
		for k in ["pkg", "color", "weight", "dims", "meas", "classification", "destination"]:
			_labels[k].text = "--"
	_labels["cnt_A"].text = _cnt(h["cnt_A"])
	_labels["cnt_B"].text = _cnt(h["cnt_B"])
	_labels["cnt_C"].text = _cnt(h["cnt_C"])
	_labels["cnt_MAN"].text = _cnt(h["cnt_manual"])
	_labels["cnt_REJ"].text = _cnt(h["cnt_reject"])
	_labels["cycles"].text = "COMPLETED: " + _cnt(h["completed_cycles"]) + "   SOURCE: " + str(h["source"])
	var st := "RUNNING"
	var col: Color = GOOD
	if bool(h["protective_stop"]):
		st = "PROTECTIVE STOP — MOTION FROZEN"
		col = BAD
	elif bool(h["process_fault"]):
		st = "PROCESS FAULT (latched)"
		col = WARN
	_labels["status"].text = st
	_labels["status"].add_theme_color_override("font_color", col)

func _cnt(v) -> String:
	return str(int(v)) if int(v) >= 0 else "N/A"
