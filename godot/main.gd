extends Control

## PulseGuard RT — Virtual Cockpit (read-only observer).
## Professional industrial HMI over the live QNX telemetry bridge JSON stream.
## NEVER writes to the socket; NEVER issues RESET / actuator control commands.

## Task 5.5: the 2D CellIllustration script (godot/cell_illustration.gd) is
## preserved on disk but superseded by the reusable 3D scene below.
const Cell3DView = preload("res://scenes/cell3d_view.tscn")

const BG := Color(0.055, 0.068, 0.088)
const PANEL := Color(0.100, 0.125, 0.160)
const PANEL_ALT := Color(0.130, 0.158, 0.198)
const BORDER := Color(0.200, 0.240, 0.300)
const TEXT := Color(0.920, 0.940, 0.960)
const MUTED := Color(0.580, 0.630, 0.700)
const ACCENT := Color(0.280, 0.700, 0.900)
const GOOD := Color(0.240, 0.820, 0.520)
const WARN := Color(0.980, 0.720, 0.220)
const BAD := Color(0.940, 0.320, 0.300)
const NEUTRAL := Color(0.550, 0.600, 0.660)
const INFO := Color(0.450, 0.700, 0.950)

const HISTORY_CAP := 20
const HISTORY_FIELDS := [
	"stale", "protective_state", "fault_active", "active_fault_seq",
	"highest_fault_seq", "condition_cleared", "actuator_result",
	"pending_cmd", "pending_cmd_seq",
	"plc_state", "completed_cycles", "plc_fault_mask",
]

var client: BridgeClient

# --- header / TCP connection indicator -------------------------------------
var _conn_pill: PanelContainer
var _conn_pill_sb: StyleBoxFlat
var _conn_dot: Panel
var _conn_dot_sb: StyleBoxFlat
var _conn_text: Label
var _header_endpoint_label: Label
var _conn_status_name: String = "DISCONNECTED"
var _conn_col: Color = NEUTRAL
var _connected := false

# --- left: protective state ------------------------------------------------
var _state_card_sb: StyleBoxFlat
var _state_badge: PanelContainer
var _state_badge_sb: StyleBoxFlat
var _state_value_label: Label
var _state_sub_label: Label
var _stale_banner: PanelContainer
var _link_lost_note: PanelContainer
var _fault_label: Label
var _seq_labels := {}
var _act_label: Label
var _pend_label: Label
var _pend_seq_label: Label

# --- center: 3D cell + data-honesty badges ----------------------------------
var _cell: Control
var _cell_status: PanelContainer
var _cell_status_sb: StyleBoxFlat
var _cell_status_label: Label
var _honesty_live_sb: StyleBoxFlat
var _honesty_live_label: Label
var _honesty_plc_sb: StyleBoxFlat
var _honesty_plc_label: Label
var _plc_state_label: Label
var _plc_cycles_label: Label
var _plc_data_label: Label

# --- right: telemetry link -------------------------------------------------
var _host_edit: LineEdit
var _port_edit: LineEdit
var _connect_btn: Button
var _conn_detail_label: Label
var _endpoint_label: Label
var _last_msg_label: Label
var _last_ts_label: Label
var _fresh_label: Label
var _quality_label: Label

# --- bottom: observed state changes ----------------------------------------
var _timeline_rows: VBoxContainer
var _timeline_empty: Label
var _history: Array = []
var _sig_prev: Dictionary = {}

# --- Stage B/C: IoT device health + advisory anomaly detection (read-only) ---
var _health: DeviceHealth = DeviceHealth.new()
var _detector: AnomalyDetector = AnomalyDetector.new()
var _dev_rows := {}                  # device id -> [state Label, name Label, detail Label]
var _ai_head_label: Label
var _ai_rows: VBoxContainer
var _chips := {}                     # key -> [PanelContainer, Label, StyleBoxFlat]
var _plc_fault_label: Label
var _plc_fault_banner: PanelContainer
var _plc_fault_banner_label: Label

var _last_snap: Dictionary = {}
var tel_recorder: TelemetryRecorder
var _cap_path := ""
var _cap_acc := 0.0
const CAPTURE_AUTOSAVE_S := 5.0

## Capture location: $PGRT_CAPTURE_DIR if set (point it at the host-side collection/results directory so
## tool/pgrt/lifecycle_bundle.py picks the file up), else a per-application-session directory under user://.
## One directory per application session; an earlier session's file is never overwritten.
func _init_capture_path() -> void:
	var base := OS.get_environment("PGRT_CAPTURE_DIR")
	if base.is_empty():
		base = ProjectSettings.globalize_path("user://captures").path_join(tel_recorder.app_session_id)
	_cap_path = base.path_join("telemetry.capture.jsonl")
	get_tree().call_group("cockpit_shell", "set_capture_path", _cap_path)

func _save_capture(finalized: bool) -> void:
	if tel_recorder == null or _cap_path.is_empty():
		return
	if not finalized and not tel_recorder.dirty():
		return
	var err := tel_recorder.export_capture(_cap_path, finalized)
	tel_recorder.last_export_error = err if err != OK else 0
	if err != OK:
		tel_recorder.last_export_ok = false
		push_warning("telemetry capture export FAILED (%d): %s — collection state NOT persisted" % [err, _cap_path])
var _clock_acc := 0.0
var _stopping := false

func _ready():
	_build_ui()
	client = BridgeClient.new()
	add_child(client)
	client.status_changed.connect(_on_status_changed)
	client.snapshot_received.connect(_on_snapshot)
	# Observer-only receipt recorder (no send path).  Label is the operator-chosen source, never inferred.
	tel_recorder = TelemetryRecorder.new()
	tel_recorder.attach(client, "LIVE")
	_init_capture_path()
	get_tree().call_group("cockpit_shell", "set_telemetry_recorder", tel_recorder)
	_on_status_changed(BridgeClient.Status.DISCONNECTED, "Stopped")
	if OS.get_environment("COCKPIT_AUTOCONNECT") == "1":
		call_deferred("_toggle_connect")

func _notification(what: int):
	if what == NOTIFICATION_WM_CLOSE_REQUEST and not _stopping:
		_stopping = true
		client.stop()
		_save_capture(true)          # clean shutdown: finalized capture
		get_tree().quit()
	elif what == NOTIFICATION_EXIT_TREE:
		if client and not _stopping:
			client.stop()
			_save_capture(true)

func _process(dt: float):
	_cap_acc += dt
	if _cap_acc >= CAPTURE_AUTOSAVE_S:
		_cap_acc = 0.0
		_save_capture(false)         # periodic, UNFINALIZED autosave (survives a crash as incomplete evidence)
	_clock_acc += dt
	if _clock_acc >= 0.2:
		_clock_acc = 0.0
		_refresh_link_views()
		_refresh_diag_views()
		_check_shot_request()

# ---------------------------------------------------------------------------
# Layout helpers
# ---------------------------------------------------------------------------

func _rule(parent: Node, col: Color = BORDER):
	var r := ColorRect.new()
	r.color = col
	r.custom_minimum_size = Vector2(0, 1)
	r.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(r)

func _add_card(parent: Node, title: String) -> Array:
	var pc := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = PANEL
	sb.set_corner_radius_all(10)
	sb.set_border_width_all(1)
	sb.set_border_color(BORDER)
	sb.set_content_margin_all(14)
	pc.add_theme_stylebox_override("panel", sb)
	parent.add_child(pc)

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 7)
	pc.add_child(vb)

	var t := Label.new()
	t.text = title
	t.add_theme_font_size_override("font_size", 12)
	t.add_theme_color_override("font_color", ACCENT)
	vb.add_child(t)
	_rule(vb)
	return [pc, vb, sb]

func _section(v: VBoxContainer, text: String):
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", 11)
	l.add_theme_color_override("font_color", MUTED)
	v.add_child(l)

func _legend_item(hb: HBoxContainer, text: String, col: Color):
	var dot := Panel.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = col
	sb.set_corner_radius_all(4)
	dot.add_theme_stylebox_override("panel", sb)
	dot.custom_minimum_size = Vector2(8, 8)
	dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	hb.add_child(dot)
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", 10)
	l.add_theme_color_override("font_color", MUTED)
	hb.add_child(l)

## Compact data-provenance badge. Makes explicit which part of the screen is
## live QNX telemetry and which part is a static illustrative 3D model.
func _honesty_badge(hb: HBoxContainer, text: String, col: Color) -> Array:
	var pc := PanelContainer.new()
	pc.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var sb := StyleBoxFlat.new()
	sb.set_corner_radius_all(5)
	sb.set_border_width_all(1)
	sb.set_border_color(_dim(col))
	sb.bg_color = _dark_tint(col)
	sb.set_content_margin_all(5)
	pc.add_theme_stylebox_override("panel", sb)
	var l := Label.new()
	l.text = text
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	l.add_theme_font_size_override("font_size", 10)
	l.add_theme_color_override("font_color", col)
	pc.add_child(l)
	hb.add_child(pc)
	return [pc, l, sb]

func _kv_row(v: VBoxContainer, key: String) -> Label:
	var hb := HBoxContainer.new()
	hb.add_theme_constant_override("separation", 8)
	var k := Label.new()
	k.text = key
	k.add_theme_font_size_override("font_size", 13)
	k.add_theme_color_override("font_color", MUTED)
	k.custom_minimum_size = Vector2(148, 0)
	hb.add_child(k)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hb.add_child(spacer)
	var val := Label.new()
	val.text = "--"
	val.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	val.add_theme_font_size_override("font_size", 15)
	val.add_theme_color_override("font_color", TEXT)
	hb.add_child(val)
	v.add_child(hb)
	return val

func _make_banner(v: VBoxContainer, text: String, col: Color) -> Array:
	var pc := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(col.r * 0.16 + 0.08, col.g * 0.16 + 0.08, col.b * 0.16 + 0.08)
	sb.set_corner_radius_all(6)
	sb.set_border_width_all(1)
	sb.set_border_color(col)
	sb.set_content_margin_all(7)
	pc.add_theme_stylebox_override("panel", sb)
	var l := Label.new()
	l.text = text
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.add_theme_font_size_override("font_size", 12)
	l.add_theme_color_override("font_color", col)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	pc.add_child(l)
	v.add_child(pc)
	return [pc, l, sb]

func _dim(col: Color) -> Color:
	return Color(col.r * 0.35, col.g * 0.35, col.b * 0.35, 1.0)

func _dark_tint(col: Color) -> Color:
	return Color(col.r * 0.15 + 0.09, col.g * 0.15 + 0.09, col.b * 0.15 + 0.09)

# ---------------------------------------------------------------------------
# UI construction — 1280 x 820
# ---------------------------------------------------------------------------

func _build_ui():
	set_anchors_preset(Control.PRESET_FULL_RECT)
	# Explicit dark HMI background (Godot's default clear colour is neutral gray).
	var backdrop := ColorRect.new()
	backdrop.color = BG
	backdrop.set_anchors_preset(Control.PRESET_FULL_RECT)
	backdrop.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(backdrop)

	var root := MarginContainer.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_theme_constant_override("margin_left", 16)
	root.add_theme_constant_override("margin_right", 16)
	root.add_theme_constant_override("margin_top", 14)
	root.add_theme_constant_override("margin_bottom", 14)
	add_child(root)

	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 12)
	root.add_child(v)

	_build_header(v)

	var mid := HBoxContainer.new()
	mid.add_theme_constant_override("separation", 12)
	mid.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_child(mid)

	var left_card := _add_card(mid, "PROTECTIVE STATE")
	var left: VBoxContainer = left_card[1]
	left_card[0].custom_minimum_size = Vector2(268, 0)
	left_card[0].size_flags_horizontal = Control.SIZE_FILL
	_state_card_sb = left_card[2]
	_build_state(left)

	var center_card := _add_card(mid, "ROBOTIC CELL — 3D DIGITAL TWIN (ILLUSTRATIVE, PLC-DRIVEN MOTION)")
	var center: VBoxContainer = center_card[1]
	center_card[0].size_flags_horizontal = Control.SIZE_EXPAND_FILL
	center_card[0].size_flags_stretch_ratio = 4.0
	_build_cell(center)

	var right_card := _add_card(mid, "TELEMETRY LINK")
	var right: VBoxContainer = right_card[1]
	right_card[0].custom_minimum_size = Vector2(286, 0)
	right_card[0].size_flags_horizontal = Control.SIZE_FILL
	_build_link(right)

	var bottom_row := HBoxContainer.new()
	bottom_row.add_theme_constant_override("separation", 12)
	bottom_row.custom_minimum_size = Vector2(0, 200)
	v.add_child(bottom_row)

	var bottom_card := _add_card(bottom_row, "OBSERVED STATE CHANGES — sampled telemetry, not a complete event log")
	bottom_card[0].custom_minimum_size = Vector2(0, 120)
	var bottom: VBoxContainer = bottom_card[1]
	bottom_card[0].custom_minimum_size = Vector2(0, 96)
	bottom_card[0].size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bottom_card[0].size_flags_stretch_ratio = 1.5
	_build_timeline(bottom)

	var dev_card := _add_card(bottom_row, "IOT DEVICE HEALTH — live telemetry via bridge (read-only)")
	dev_card[0].size_flags_horizontal = Control.SIZE_EXPAND_FILL
	dev_card[0].size_flags_stretch_ratio = 1.2
	_build_device_health(dev_card[1])

	var ai_card := _add_card(bottom_row, "AI DIAGNOSTICS — advisory, read-only")
	ai_card[0].size_flags_horizontal = Control.SIZE_EXPAND_FILL
	ai_card[0].size_flags_stretch_ratio = 1.6
	_build_ai_panel(ai_card[1])

func _build_header(v: VBoxContainer):
	var hb := HBoxContainer.new()
	hb.add_theme_constant_override("separation", 14)
	hb.custom_minimum_size = Vector2(0, 54)
	v.add_child(hb)

	var titles := VBoxContainer.new()
	titles.add_theme_constant_override("separation", 1)
	var title := Label.new()
	title.text = "PULSEGUARD RT"
	title.add_theme_font_size_override("font_size", 26)
	title.add_theme_color_override("font_color", TEXT)
	titles.add_child(title)
	var sub := Label.new()
	sub.text = "Independent Protective Control"
	sub.add_theme_font_size_override("font_size", 12)
	sub.add_theme_color_override("font_color", ACCENT)
	titles.add_child(sub)
	hb.add_child(titles)

	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hb.add_child(spacer)

	var ro := Label.new()
	ro.text = "READ-ONLY OBSERVER"
	ro.add_theme_font_size_override("font_size", 11)
	ro.add_theme_color_override("font_color", MUTED)
	hb.add_child(ro)

	# Task 3.1 — navigate to the Smart Sorting Cell module (model/fixture-driven).
	var sort_btn := Button.new()
	sort_btn.text = "SMART SORTING CELL"
	sort_btn.focus_mode = Control.FOCUS_NONE
	sort_btn.add_theme_font_size_override("font_size", 12)
	sort_btn.pressed.connect(_open_sorting_module)
	hb.add_child(sort_btn)

	_conn_pill = PanelContainer.new()
	_conn_pill_sb = StyleBoxFlat.new()
	_conn_pill_sb.bg_color = PANEL_ALT
	_conn_pill_sb.set_corner_radius_all(6)
	_conn_pill_sb.set_border_width_all(1)
	_conn_pill_sb.set_border_color(BORDER)
	_conn_pill_sb.set_content_margin_all(8)
	_conn_pill.add_theme_stylebox_override("panel", _conn_pill_sb)
	var pillbox := HBoxContainer.new()
	pillbox.add_theme_constant_override("separation", 8)
	_conn_pill.add_child(pillbox)
	_conn_dot = Panel.new()
	_conn_dot_sb = StyleBoxFlat.new()
	_conn_dot_sb.bg_color = NEUTRAL
	_conn_dot_sb.set_corner_radius_all(5)
	_conn_dot.add_theme_stylebox_override("panel", _conn_dot_sb)
	_conn_dot.custom_minimum_size = Vector2(10, 10)
	_conn_dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	pillbox.add_child(_conn_dot)
	_conn_text = Label.new()
	_conn_text.text = "DISCONNECTED"
	_conn_text.add_theme_font_size_override("font_size", 13)
	_conn_text.add_theme_color_override("font_color", NEUTRAL)
	_conn_text.custom_minimum_size = Vector2(118, 0)
	pillbox.add_child(_conn_text)
	hb.add_child(_conn_pill)

	_header_endpoint_label = Label.new()
	_header_endpoint_label.text = "192.168.56.103 : 7777"
	_header_endpoint_label.add_theme_font_size_override("font_size", 12)
	_header_endpoint_label.add_theme_color_override("font_color", MUTED)
	hb.add_child(_header_endpoint_label)

func _build_state(v: VBoxContainer):
	_state_badge = PanelContainer.new()
	_state_badge_sb = StyleBoxFlat.new()
	_state_badge_sb.bg_color = PANEL_ALT
	_state_badge_sb.set_corner_radius_all(9)
	_state_badge_sb.set_border_width_all(2)
	_state_badge_sb.set_border_color(NEUTRAL)
	_state_badge_sb.set_content_margin_all(10)
	_state_badge.add_theme_stylebox_override("panel", _state_badge_sb)
	_state_badge.custom_minimum_size = Vector2(0, 84)
	var bv := VBoxContainer.new()
	bv.add_theme_constant_override("separation", 3)
	_state_badge.add_child(bv)
	var cap := Label.new()
	cap.text = "MANAGER-REPORTED PROTECTIVE STATE"
	cap.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	cap.add_theme_font_size_override("font_size", 10)
	cap.add_theme_color_override("font_color", MUTED)
	bv.add_child(cap)
	_state_value_label = Label.new()
	_state_value_label.text = "NO LIVE STATE"
	_state_value_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_state_value_label.add_theme_font_size_override("font_size", 27)
	_state_value_label.add_theme_color_override("font_color", NEUTRAL)
	bv.add_child(_state_value_label)
	_state_sub_label = Label.new()
	_state_sub_label.text = "TCP link down — awaiting connection"
	_state_sub_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_state_sub_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_state_sub_label.add_theme_font_size_override("font_size", 11)
	_state_sub_label.add_theme_color_override("font_color", MUTED)
	bv.add_child(_state_sub_label)
	v.add_child(_state_badge)

	var stale_arr := _make_banner(v, "STALE SNAPSHOT — manager unreachable; showing last valid values", WARN)
	_stale_banner = stale_arr[0]
	_stale_banner.visible = false
	var link_arr := _make_banner(v, "TCP LINK LOST — values below are last received, not live", NEUTRAL)
	_link_lost_note = link_arr[0]
	_link_lost_note.visible = false

	_rule(v)
	_section(v, "SNAPSHOT FIELDS")
	_fault_label = _kv_row(v, "Fault active")
	_seq_labels["active"] = _kv_row(v, "Active fault seq")
	_seq_labels["highest"] = _kv_row(v, "Highest fault seq")
	_seq_labels["cleared"] = _kv_row(v, "Condition cleared")
	_act_label = _kv_row(v, "Actuator result")
	_pend_label = _kv_row(v, "Pending command")
	_pend_seq_label = _kv_row(v, "Pending cmd seq")
	_rule(v)
	_section(v, "PLC (SEPARATE FROM PROTECTIVE STATE)")
	_plc_fault_label = _kv_row(v, "PLC fault mask")
	var pf_arr := _make_banner(v, "PLC FAULT — PLC-originated; independent of the manager's protective state", BAD)
	_plc_fault_banner = pf_arr[0]
	_plc_fault_banner_label = pf_arr[1]
	_plc_fault_banner.visible = false

	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_child(spacer)
	_rule(v)
	var note := Label.new()
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	note.text = "Manager-reported protective fields only. PLC execution state and completed cycle count are shown separately in the cell panel (live from virtual_cell); sensor values, velocity and event history are not provided by the bridge."
	note.add_theme_color_override("font_color", MUTED)
	note.add_theme_font_size_override("font_size", 11)
	v.add_child(note)

func _build_cell(v: VBoxContainer):
	_cell_status = PanelContainer.new()
	_cell_status_sb = StyleBoxFlat.new()
	_cell_status_sb.bg_color = PANEL_ALT
	_cell_status_sb.set_corner_radius_all(6)
	_cell_status_sb.set_border_width_all(1)
	_cell_status_sb.set_border_color(NEUTRAL)
	_cell_status_sb.set_content_margin_all(7)
	_cell_status.add_theme_stylebox_override("panel", _cell_status_sb)
	_cell_status_label = Label.new()
	_cell_status_label.text = "SAFETY STATUS: UNKNOWN — NO LIVE DATA"
	_cell_status_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_cell_status_label.add_theme_font_size_override("font_size", 13)
	_cell_status_label.add_theme_color_override("font_color", NEUTRAL)
	_cell_status.add_child(_cell_status_label)
	v.add_child(_cell_status)

	# Operator condition chips: every condition is a TEXT label (colour is only
	# a secondary cue).  Separate chips keep PLC fault, protective state,
	# actuator state, telemetry transport and device staleness apart.
	var chip_flow := HFlowContainer.new()
	chip_flow.add_theme_constant_override("h_separation", 6)
	chip_flow.add_theme_constant_override("v_separation", 4)
	for key in ["protective", "actuator", "plc", "telemetry", "devices", "ai"]:
		_chips[key] = _make_chip(chip_flow)
	v.add_child(chip_flow)

	# Explicit data-provenance strip: which values are live, which are a model,
	# and which telemetry does not exist at all.
	var honesty := HBoxContainer.new()
	honesty.add_theme_constant_override("separation", 8)
	var live_badge := _honesty_badge(honesty, "LIVE PROTECTIVE TELEMETRY", NEUTRAL)
	_honesty_live_sb = live_badge[2]
	_honesty_live_label = live_badge[1]
	_honesty_badge(honesty, "ILLUSTRATIVE 3D MODEL", ACCENT)
	var plc_badge := _honesty_badge(honesty, "PLC MOTION DATA: NOT AVAILABLE", WARN)
	_honesty_plc_sb = plc_badge[2]
	_honesty_plc_label = plc_badge[1]
	v.add_child(honesty)

	_cell = Cell3DView.instantiate()
	_cell.custom_minimum_size = Vector2(320, 360)
	_build_view_toolbar(v)
	v.add_child(_cell)
	_cell.set_safety("UNKNOWN", NEUTRAL, false, false)

	# Live PLC readout (verified bridge fields: plc_state, cycle counts).
	var plcbar := HBoxContainer.new()
	plcbar.add_theme_constant_override("separation", 12)
	_plc_state_label = Label.new()
	_plc_state_label.text = "PLC STATE: UNAVAILABLE"
	_plc_state_label.add_theme_font_size_override("font_size", 13)
	_plc_state_label.add_theme_color_override("font_color", NEUTRAL)
	plcbar.add_child(_plc_state_label)
	_plc_cycles_label = Label.new()
	_plc_cycles_label.text = "CYCLES: --"
	_plc_cycles_label.add_theme_font_size_override("font_size", 13)
	_plc_cycles_label.add_theme_color_override("font_color", NEUTRAL)
	plcbar.add_child(_plc_cycles_label)
	var plcspacer := Control.new()
	plcspacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	plcbar.add_child(plcspacer)
	_plc_data_label = Label.new()
	_plc_data_label.text = "PLC DATA: UNAVAILABLE"
	_plc_data_label.add_theme_font_size_override("font_size", 12)
	_plc_data_label.add_theme_color_override("font_color", NEUTRAL)
	plcbar.add_child(_plc_data_label)
	v.add_child(plcbar)

	_rule(v)
	var legend := HBoxContainer.new()
	legend.add_theme_constant_override("separation", 12)
	var key_label := Label.new()
	key_label.text = "KEY:"
	key_label.add_theme_font_size_override("font_size", 10)
	key_label.add_theme_color_override("font_color", MUTED)
	legend.add_child(key_label)
	_legend_item(legend, "NORMAL", GOOD)
	_legend_item(legend, "SAFE", BAD)
	_legend_item(legend, "RESET_REJECTED (transient)", WARN)
	_legend_item(legend, "UNKNOWN", NEUTRAL)
	v.add_child(legend)

	var caption := Label.new()
	caption.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	caption.text = "ILLUSTRATIVE MODEL — arm motion follows the live PLC state reported by the bridge; it is not a measured actuator position and does not prove physical stopping. Motion freezes when PLC data is unavailable or a protective stop is active."
	caption.add_theme_color_override("font_color", MUTED)
	caption.add_theme_font_size_override("font_size", 10)
	v.add_child(caption)

func _build_link(v: VBoxContainer):
	_conn_detail_label = _kv_row(v, "TCP status")
	_endpoint_label = _kv_row(v, "Endpoint")
	_last_msg_label = _kv_row(v, "Last received")
	_last_ts_label = _kv_row(v, "Snapshot timestamp")
	_fresh_label = _kv_row(v, "Data freshness")
	_rule(v)
	_section(v, "SNAPSHOT QUALITY")
	_quality_label = Label.new()
	_quality_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_quality_label.text = "Fields 10/10  ·  0 JSON lines  ·  0 parse errors"
	_quality_label.add_theme_font_size_override("font_size", 12)
	_quality_label.add_theme_color_override("font_color", TEXT)
	v.add_child(_quality_label)

	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_child(spacer)
	_rule(v)
	_section(v, "LINK SETTINGS (OBSERVER ONLY)")

	var hrow := HBoxContainer.new()
	hrow.add_theme_constant_override("separation", 6)
	var hl := Label.new()
	hl.text = "Host"
	hl.custom_minimum_size = Vector2(38, 0)
	hl.add_theme_font_size_override("font_size", 12)
	hl.add_theme_color_override("font_color", MUTED)
	hrow.add_child(hl)
	_host_edit = LineEdit.new()
	_host_edit.text = OS.get_environment("COCKPIT_HOST") if not OS.get_environment("COCKPIT_HOST").is_empty() else "192.168.56.103"   # env override (same variable the shell uses) so COCKPIT_AUTOCONNECT reaches the intended bridge
	_host_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hrow.add_child(_host_edit)
	v.add_child(hrow)

	var prow := HBoxContainer.new()
	prow.add_theme_constant_override("separation", 6)
	var pl := Label.new()
	pl.text = "Port"
	pl.custom_minimum_size = Vector2(38, 0)
	pl.add_theme_font_size_override("font_size", 12)
	pl.add_theme_color_override("font_color", MUTED)
	prow.add_child(pl)
	_port_edit = LineEdit.new()
	_port_edit.text = OS.get_environment("COCKPIT_PORT") if not OS.get_environment("COCKPIT_PORT").is_empty() else "7777"
	_port_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	prow.add_child(_port_edit)
	v.add_child(prow)

	_connect_btn = Button.new()
	_connect_btn.text = "Connect"
	_connect_btn.pressed.connect(_toggle_connect)
	_connect_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	v.add_child(_connect_btn)

	var note := Label.new()
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	note.text = "The cockpit opens a read-only TCP stream. It never writes to the socket and sends no reset, resume or actuator commands."
	note.add_theme_color_override("font_color", MUTED)
	note.add_theme_font_size_override("font_size", 11)
	v.add_child(note)

func _build_timeline(v: VBoxContainer):
	var toolbar := HBoxContainer.new()
	toolbar.add_theme_constant_override("separation", 10)
	var hint := Label.new()
	hint.text = "Newest first  ·  max 20 entries  ·  only changes in received snapshot fields"
	hint.add_theme_font_size_override("font_size", 11)
	hint.add_theme_color_override("font_color", MUTED)
	hint.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	toolbar.add_child(hint)
	var clear_btn := Button.new()
	clear_btn.text = "Clear"
	clear_btn.pressed.connect(_clear_history)
	toolbar.add_child(clear_btn)
	v.add_child(toolbar)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.custom_minimum_size = Vector2(0, 46)
	v.add_child(scroll)
	_timeline_rows = VBoxContainer.new()
	_timeline_rows.add_theme_constant_override("separation", 3)
	_timeline_rows.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(_timeline_rows)
	_timeline_empty = Label.new()
	_timeline_empty.text = "(no state changes observed yet)"
	_timeline_empty.add_theme_font_size_override("font_size", 12)
	_timeline_empty.add_theme_color_override("font_color", MUTED)
	_timeline_rows.add_child(_timeline_empty)

# ---------------------------------------------------------------------------
# Connection status — derived ONLY from the TCP client state machine
# ---------------------------------------------------------------------------

## Viewer-only camera controls (never touch telemetry or the read-only socket).
var _view_buttons := {}
var _orbit_btn: Button

func _build_view_toolbar(v: VBoxContainer):
	var hb := HBoxContainer.new()
	hb.add_theme_constant_override("separation", 6)
	var cap := Label.new()
	cap.text = "CAMERA"
	cap.add_theme_font_size_override("font_size", 10)
	cap.add_theme_color_override("font_color", MUTED)
	hb.add_child(cap)
	for n in ["OVERVIEW", "ROBOT", "PLC", "TOP"]:
		var b := Button.new()
		b.text = n if n != "PLC" else "PLC CABINET"
		b.focus_mode = Control.FOCUS_NONE
		b.add_theme_font_size_override("font_size", 11)
		b.pressed.connect(_on_view_pressed.bind(n))
		hb.add_child(b)
		_view_buttons[n] = b
	_orbit_btn = Button.new()
	_orbit_btn.text = "AUTO-ORBIT"
	_orbit_btn.toggle_mode = true
	_orbit_btn.focus_mode = Control.FOCUS_NONE
	_orbit_btn.add_theme_font_size_override("font_size", 11)
	_orbit_btn.toggled.connect(_on_orbit_toggled)
	hb.add_child(_orbit_btn)
	var sp := Control.new()
	sp.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hb.add_child(sp)
	var hint := Label.new()
	hint.text = "drag = orbit   wheel = zoom   keys 1-4 = views   O = auto-orbit"
	hint.add_theme_font_size_override("font_size", 10)
	hint.add_theme_color_override("font_color", MUTED)
	hb.add_child(hint)
	v.add_child(hb)

func _on_view_pressed(n: String):
	if _orbit_btn:
		_orbit_btn.set_pressed_no_signal(false)
	_cell.set_view(n)

func _on_orbit_toggled(on: bool):
	_cell.set_auto_orbit(on)


func _set_conn_style(name: String, col: Color):
	_conn_status_name = name
	_conn_col = col
	_conn_text.text = name
	_conn_text.add_theme_color_override("font_color", col)
	_conn_dot_sb.bg_color = col
	_conn_pill_sb.set_border_color(_dim(col))
	_conn_pill_sb.bg_color = _dark_tint(col)
	_conn_dot.queue_redraw()
	_conn_pill.queue_redraw()

func _on_status_changed(s: int, detail: String):
	_connected = s == BridgeClient.Status.CONNECTED
	_health.on_link(_connected, Time.get_ticks_msec())
	_detector.reset_continuity()      # spacing across a (re)connect is not a measurement
	_connect_btn.text = "Disconnect" if _connected else "Connect"
	match s:
		BridgeClient.Status.CONNECTED:
			_set_conn_style("CONNECTED", GOOD)
		BridgeClient.Status.CONNECTING:
			_set_conn_style("CONNECTING", WARN)
		BridgeClient.Status.RECONNECTING:
			_set_conn_style("RECONNECTING", WARN)
		BridgeClient.Status.ERROR:
			_set_conn_style("DISCONNECTED", BAD)
		_:
			_set_conn_style("DISCONNECTED", NEUTRAL)

	if _connected:
		_stale_banner.visible = false
		_link_lost_note.visible = false
		_state_value_label.text = "AWAITING SNAPSHOT"
		_state_value_label.add_theme_color_override("font_color", NEUTRAL)
		_state_sub_label.text = "awaiting first manager snapshot"
		_state_badge_sb.set_border_color(NEUTRAL)
		_state_badge_sb.bg_color = PANEL_ALT
		_state_card_sb.set_border_color(BORDER)
		_cell_status_label.text = "SAFETY STATUS: AWAITING SNAPSHOT"
		_cell_status_label.add_theme_color_override("font_color", NEUTRAL)
		_cell_status_sb.set_border_color(NEUTRAL)
		_cell_status_sb.bg_color = PANEL_ALT
		# TCP is up but no snapshot yet: neutral model, normal lighting, no lamps.
		_cell.set_safety("UNKNOWN", NEUTRAL, true, false)
	else:
		# A lost TCP link is NOT the same as a stale snapshot. Suppress the
		# stale warning and show a distinct "link lost" indicator instead.
		_stale_banner.visible = false
		_link_lost_note.visible = true
		_state_value_label.text = "NO LIVE STATE"
		_state_value_label.add_theme_color_override("font_color", NEUTRAL)
		_state_sub_label.text = "TCP link down — retained values only"
		_state_badge_sb.set_border_color(NEUTRAL)
		_state_badge_sb.bg_color = PANEL_ALT
		_state_card_sb.set_border_color(BORDER)
		_cell_status_label.text = "SAFETY STATUS: UNKNOWN — NO LIVE DATA"
		_cell_status_label.add_theme_color_override("font_color", NEUTRAL)
		_cell_status_sb.set_border_color(NEUTRAL)
		_cell_status_sb.bg_color = PANEL_ALT
		# Link down: neutral gray 3D cell, lamps off, dimmed lighting. An old
		# snapshot is never presented as if it were current.
		_cell.set_safety("UNKNOWN", NEUTRAL, false, false)
		# Task 7 — dark the PLC panel LEDs when the telemetry link is lost.
		_cell.set_plc_hw("UNAVAILABLE", false, false, "UNKNOWN", false, "UNKNOWN")
		# Stage B: the textual PLC readout and fault rows must not keep presenting
		# the last PLC data as live after the telemetry link is lost.
		_apply_plc_readout("NO LIVE DATA", false, false)
		_apply_plc_fault_rows(_last_snap)
	_state_badge.queue_redraw()
	_cell_status.queue_redraw()
	_refresh_link_views()

	if OS.get_environment("COCKPIT_PROOF") == "1":
		var state_name := "disconnected"
		match s:
			BridgeClient.Status.CONNECTED:
				state_name = "connected"
			BridgeClient.Status.CONNECTING, BridgeClient.Status.RECONNECTING:
				state_name = "connecting"
			BridgeClient.Status.ERROR:
				state_name = "error"
		print("PROOF status: ", state_name, " | ", detail)
		print("PROOF HMI conn=", _conn_status_name)

func _refresh_link_views():
	if _conn_detail_label == null:
		return
	var age := client.last_message_age_msec()
	_conn_detail_label.text = _conn_status_name
	_conn_detail_label.add_theme_color_override("font_color", _conn_col)
	var ep := "%s : %s" % [_host_edit.text.strip_edges(), _port_edit.text.strip_edges()]
	_endpoint_label.text = ep
	_header_endpoint_label.text = ep
	if age < 0:
		_last_msg_label.text = "--"
	else:
		_last_msg_label.text = "%s ago" % _format_age(age)
	if _last_snap.is_empty():
		_last_ts_label.text = "--"
	else:
		_last_ts_label.text = "%d ms" % int(_last_snap["timestamp"])
	if not _connected:
		_fresh_label.text = "NO LIVE DATA"
		_fresh_label.add_theme_color_override("font_color", NEUTRAL)
	elif bool(_last_snap.get("stale", false)):
		# Keep the value short so the right column keeps a fixed width; the
		# explanatory amber banner lives under the protective state badge.
		_fresh_label.text = "STALE"
		_fresh_label.add_theme_color_override("font_color", WARN)
	else:
		_fresh_label.text = "FRESH"
		_fresh_label.add_theme_color_override("font_color", GOOD)
	var plc_count := 0
	for k in BridgeSnapshot.PLC_KEYS:
		if _last_snap.has(k):
			plc_count += 1
	_quality_label.text = "Core %d/%d · PLC %d/%d · %d JSON lines · %d parse errors" % [
		BridgeSnapshot.required_keys().size(), BridgeSnapshot.required_keys().size(),
		plc_count, BridgeSnapshot.PLC_KEYS.size(),
		client.lines_received(), client.parse_errors()]
	_update_honesty_live()

func _update_honesty_live():
	if _honesty_live_label == null:
		return
	var col: Color = NEUTRAL
	if _connected:
		col = WARN if bool(_last_snap.get("stale", false)) else GOOD
	_honesty_live_label.add_theme_color_override("font_color", col)
	_honesty_live_sb.set_border_color(_dim(col))
	_honesty_live_sb.bg_color = _dark_tint(col)

func _apply_plc_readout(plc_st: String, available: bool, protective_active: bool):
	if _plc_state_label == null:
		return
	_plc_state_label.text = "PLC STATE: %s" % plc_st
	_plc_cycles_label.text = "CYCLES: %d (exec %d)" % [
		int(_last_snap.get("completed_cycles", 0)),
		int(_last_snap.get("current_cycle", 0))]
	var live_data: bool = available and _connected
	var data_col: Color = NEUTRAL
	if not _connected:
		_plc_data_label.text = "PLC DATA: NO LINK"
	elif not available:
		_plc_data_label.text = "PLC DATA: UNAVAILABLE"
		data_col = WARN
	else:
		_plc_data_label.text = "PLC DATA: AVAILABLE"
		data_col = GOOD
	_plc_data_label.add_theme_color_override("font_color", data_col)
	_plc_state_label.add_theme_color_override("font_color", TEXT if live_data else NEUTRAL)

	if _honesty_plc_label == null:
		return
	if not _connected or not available:
		_honesty_plc_label.text = "PLC MOTION DATA: NOT AVAILABLE"
		_honesty_plc_label.add_theme_color_override("font_color", WARN)
		_honesty_plc_sb.set_border_color(_dim(WARN))
		_honesty_plc_sb.bg_color = _dark_tint(WARN)
	elif protective_active:
		_honesty_plc_label.text = "PLC MOTION DATA: FROZEN (PROTECTIVE STOP)"
		_honesty_plc_label.add_theme_color_override("font_color", WARN)
		_honesty_plc_sb.set_border_color(_dim(WARN))
		_honesty_plc_sb.bg_color = _dark_tint(WARN)
	else:
		_honesty_plc_label.text = "PLC MOTION DATA: LIVE (BRIDGE-SOURCED)"
		_honesty_plc_label.add_theme_color_override("font_color", GOOD)
		_honesty_plc_sb.set_border_color(_dim(GOOD))
		_honesty_plc_sb.bg_color = _dark_tint(GOOD)

# ---------------------------------------------------------------------------
# Stage B/C — condition chips, IoT device health, advisory AI diagnostics
# (observer-only: nothing here writes to the socket or influences QNX)
# ---------------------------------------------------------------------------

func _make_chip(parent: Node) -> Array:
	var pc := PanelContainer.new()
	var sb := StyleBoxFlat.new()
	sb.set_corner_radius_all(5)
	sb.set_border_width_all(1)
	sb.set_content_margin_all(4)
	sb.bg_color = PANEL_ALT
	sb.set_border_color(NEUTRAL)
	pc.add_theme_stylebox_override("panel", sb)
	var l := Label.new()
	l.text = "--"
	l.add_theme_font_size_override("font_size", 11)
	l.add_theme_color_override("font_color", NEUTRAL)
	pc.add_child(l)
	parent.add_child(pc)
	return [pc, l, sb]

func _set_chip(key: String, text: String, col: Color) -> void:
	if not _chips.has(key):
		return
	var c: Array = _chips[key]
	c[1].text = text
	c[1].add_theme_color_override("font_color", col)
	c[2].set_border_color(_dim(col) if col != NEUTRAL else NEUTRAL)
	c[2].bg_color = _dark_tint(col)

func _health_color(st: String) -> Color:
	match st:
		DeviceHealth.STATE_ONLINE:
			return GOOD
		DeviceHealth.STATE_STALE:
			return WARN
		DeviceHealth.STATE_DISCONNECTED:
			return BAD
		_:
			return NEUTRAL

func _build_device_health(v: VBoxContainer) -> void:
	var hint := Label.new()
	hint.text = "Derived from live telemetry only. UNKNOWN = not observable; never shown green."
	hint.add_theme_font_size_override("font_size", 10)
	hint.add_theme_color_override("font_color", MUTED)
	hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	v.add_child(hint)
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.custom_minimum_size = Vector2(0, 40)
	v.add_child(scroll)
	var rows := VBoxContainer.new()
	rows.add_theme_constant_override("separation", 3)
	rows.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(rows)
	for d in _health.evaluate(0):
		var hb := HBoxContainer.new()
		hb.add_theme_constant_override("separation", 8)
		var stl := Label.new()
		stl.custom_minimum_size = Vector2(110, 0)
		stl.add_theme_font_size_override("font_size", 13)
		hb.add_child(stl)
		var nl := Label.new()
		nl.custom_minimum_size = Vector2(158, 0)
		nl.add_theme_font_size_override("font_size", 13)
		nl.add_theme_color_override("font_color", TEXT)
		hb.add_child(nl)
		var dl := Label.new()
		dl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		dl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		dl.add_theme_font_size_override("font_size", 12)
		dl.add_theme_color_override("font_color", MUTED)
		hb.add_child(dl)
		rows.add_child(hb)
		_dev_rows[d["id"]] = [stl, nl, dl]

func _build_ai_panel(v: VBoxContainer) -> void:
	_ai_head_label = Label.new()
	_ai_head_label.text = "AI: no data"
	_ai_head_label.add_theme_font_size_override("font_size", 13)
	_ai_head_label.add_theme_color_override("font_color", NEUTRAL)
	_ai_head_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	v.add_child(_ai_head_label)
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.custom_minimum_size = Vector2(0, 40)
	v.add_child(scroll)
	_ai_rows = VBoxContainer.new()
	_ai_rows.add_theme_constant_override("separation", 4)
	_ai_rows.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(_ai_rows)

func _sev_color(sev: String) -> Color:
	match sev:
		AnomalyDetector.SEV_CRITICAL:
			return BAD
		AnomalyDetector.SEV_WARNING:
			return WARN
		_:
			return INFO

func _fmt_evidence(e: Dictionary) -> String:
	var parts: PackedStringArray = PackedStringArray()
	for k in e:
		var val = e[k]
		parts.append("%s=%s" % [k, ("%.1f" % val) if val is float else str(val)])
	return ", ".join(parts)

var _ai_rendered_total := -1

func _refresh_diag_views() -> void:
	if _ai_head_label == null:
		return
	var now := Time.get_ticks_msec()
	var devs := _health.evaluate(now)
	var worst_stale := ""
	var worst_disc := ""
	var online := 0
	var observable := 0
	for d in devs:
		var row: Array = _dev_rows.get(d["id"], [])
		if row.size() == 3:
			row[0].text = "[%s]" % d["state"]
			row[0].add_theme_color_override("font_color", _health_color(d["state"]))
			row[1].text = d["name"]
			var extra := ""
			if int(d["age_ms"]) >= 0:
				extra = "  (%s since change)" % _format_age(int(d["age_ms"]))
			row[2].text = str(d["detail"]) + extra
		if d["source"] != "none":
			observable += 1
			if d["state"] == DeviceHealth.STATE_ONLINE:
				online += 1
			elif d["state"] == DeviceHealth.STATE_STALE and worst_stale == "":
				worst_stale = d["id"]
			elif d["state"] == DeviceHealth.STATE_DISCONNECTED and worst_disc == "":
				worst_disc = d["id"]

	# ---- chips ----
	var have: bool = _connected and not _last_snap.is_empty()
	var st := str(_last_snap.get("protective_state", ""))
	var stale: bool = bool(_last_snap.get("stale", false))
	if not have:
		_set_chip("protective", "PROTECTIVE: NO LIVE DATA", NEUTRAL)
	elif stale:
		_set_chip("protective", "PROTECTIVE: STALE (last valid: %s)" % st, WARN)
	else:
		_set_chip("protective", "PROTECTIVE: %s" % st, _state_color(st))

	var act := str(_last_snap.get("actuator_result", "UNKNOWN"))
	if not have:
		_set_chip("actuator", "ACTUATOR: NO LIVE DATA", NEUTRAL)
	elif act == BridgeSnapshot.ACTUATOR_UNKNOWN and (st != BridgeSnapshot.STATE_NORMAL or bool(_last_snap.get("fault_active", false))):
		_set_chip("actuator", "ACTUATOR_STATE_UNKNOWN", WARN)
	else:
		_set_chip("actuator", "ACTUATOR: %s" % act, _actuator_color(act) if act != BridgeSnapshot.ACTUATOR_UNKNOWN else MUTED)

	var plc_av: bool = bool(_last_snap.get("plc_data_available", false))
	var plc_st := str(_last_snap.get("plc_state", "UNAVAILABLE"))
	var mask := int(_last_snap.get("plc_fault_mask", -1))
	if not have or not plc_av:
		_set_chip("plc", "PLC: NO DATA", NEUTRAL)
	elif mask > 0:
		_set_chip("plc", "PLC FAULT: %s" % ",".join(BridgeSnapshot.plc_fault_names(mask)), BAD)
	elif plc_st == "STOPPED" and st == BridgeSnapshot.STATE_SAFE_ACTIVE:
		_set_chip("plc", "PLC: STOPPED (protective stop)", WARN)
	elif plc_st == "STOPPED":
		_set_chip("plc", "PLC: STOPPED (no fault bit%s)" % ("" if mask == 0 else ", mask n/a"), WARN)
	else:
		_set_chip("plc", "PLC: %s%s" % [plc_st, "" if mask >= 0 else " (fault mask n/a)"], GOOD)

	if _connected:
		var link_stale := false
		for d in devs:
			if d["id"] == "telemetry_link" and d["state"] != DeviceHealth.STATE_ONLINE:
				link_stale = true
		_set_chip("telemetry", "TELEMETRY: STALE LINK" if link_stale else "TELEMETRY: CONNECTED", WARN if link_stale else GOOD)
	else:
		_set_chip("telemetry", "TELEMETRY DISCONNECTED (link only)", WARN)

	if worst_disc != "":
		_set_chip("devices", "DEVICE DISCONNECTED: %s" % worst_disc, BAD)
	elif worst_stale != "":
		_set_chip("devices", "DEVICE STALE: %s" % worst_stale, WARN)
	elif online > 0 and online == observable:
		_set_chip("devices", "DEVICES ONLINE %d/%d observable" % [online, observable], GOOD)
	else:
		_set_chip("devices", "DEVICES: UNKNOWN", NEUTRAL)

	# ---- AI diagnostics ----
	var sm := _detector.summary()
	var act_codes: Array = sm["active"]
	if not _connected:
		_ai_head_label.text = "NO LIVE DATA — findings below are history, not current.  %s" % sm["method"]
		_ai_head_label.add_theme_color_override("font_color", NEUTRAL)
		_set_chip("ai", "AI: NO LIVE DATA", NEUTRAL)
	elif sm["phase"] == "LEARNING":
		_ai_head_label.text = "LEARNING baseline %d/%d samples — statistical findings suppressed.  %s" % [sm["samples"], sm["warmup_n"], sm["method"]]
		_ai_head_label.add_theme_color_override("font_color", INFO)
		_set_chip("ai", "AI: LEARNING %d/%d" % [sm["samples"], sm["warmup_n"]], INFO)
	else:
		_ai_head_label.text = "MONITORING — cadence baseline %.0f ± %.0f ms, %d active.  %s" % [sm["interval_mean_ms"], sm["interval_std_ms"], act_codes.size(), sm["method"]]
		_ai_head_label.add_theme_color_override("font_color", WARN if act_codes.size() > 0 else GOOD)
		_set_chip("ai", "AI: %d ACTIVE" % act_codes.size() if act_codes.size() > 0 else "AI: MONITORING, none active", WARN if act_codes.size() > 0 else GOOD)
	if int(sm["findings_total"]) != _ai_rendered_total:
		_ai_rendered_total = int(sm["findings_total"])
		_rebuild_ai_rows()

func _rebuild_ai_rows() -> void:
	for c in _ai_rows.get_children():
		_ai_rows.remove_child(c)
		c.queue_free()
	var fl := _detector.findings()
	if fl.is_empty():
		var e := Label.new()
		e.text = "(no findings)  Advisory only: findings are observations, not confirmed root causes, and never trigger or authorise any protective action."
		e.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		e.add_theme_font_size_override("font_size", 10)
		e.add_theme_color_override("font_color", MUTED)
		_ai_rows.add_child(e)
		return
	fl.reverse()
	var shown := 0
	for f in fl:
		if shown >= 8:
			break
		shown += 1
		var col := _sev_color(str(f["severity"]))
		var l1 := Label.new()
		var score_txt := ""
		if f["score"] != null:
			score_txt = "  z=%.1f" % float(f["score"])
		l1.text = "[%s] %s%s  t=%d ms  q=%s  (%s, %s)" % [f["severity"], f["code"] + (" CLEARED" if f["cleared"] else ""), score_txt, int(f["t_ms"]), f["data_quality"], f["method"], str(f["kind"]).replace("_", " ")]
		l1.add_theme_font_size_override("font_size", 13)
		l1.add_theme_color_override("font_color", col)
		l1.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		_ai_rows.add_child(l1)
		var l2 := Label.new()
		l2.text = "%s — evidence: %s\n%s" % [f["observation"], _fmt_evidence(f["evidence"]), f["explanation"]]
		l2.add_theme_font_size_override("font_size", 12)
		l2.add_theme_color_override("font_color", MUTED)
		l2.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		_ai_rows.add_child(l2)

func _apply_plc_fault_rows(snap: Dictionary) -> void:
	if _plc_fault_label == null:
		return
	var mask := int(snap.get("plc_fault_mask", -1))
	var avail: bool = bool(snap.get("plc_data_available", false))
	if not _connected:
		_plc_fault_label.text = "no live data"
		_plc_fault_label.add_theme_color_override("font_color", MUTED)
		_plc_fault_banner.visible = false
	elif not avail or mask < 0:
		_plc_fault_label.text = "not provided"
		_plc_fault_label.add_theme_color_override("font_color", MUTED)
		_plc_fault_banner.visible = false
	elif mask == 0:
		_plc_fault_label.text = "none (0x00)"
		_plc_fault_label.add_theme_color_override("font_color", GOOD)
		_plc_fault_banner.visible = false
	else:
		var names := ",".join(BridgeSnapshot.plc_fault_names(mask))
		_plc_fault_label.text = "0x%02X %s" % [mask, names]
		_plc_fault_label.add_theme_color_override("font_color", BAD)
		_plc_fault_banner_label.text = "PLC FAULT: %s — PLC-originated; independent of the manager's protective state" % names
		_plc_fault_banner.visible = true

func _format_age(ms: int) -> String:
	if ms < 1000:
		return "%d ms" % ms
	return "%.1f s" % (float(ms) / 1000.0)

# ---------------------------------------------------------------------------
# Snapshot application — protective state colouring
# ---------------------------------------------------------------------------

func _state_color(st: String) -> Color:
	# Only real protective_state values from the bridge get semantic colours.
	# RESET_REJECTED is a real (transient) manager field, not an invented state.
	if not BridgeSnapshot.PROTECTIVE_STATES.has(st):
		return NEUTRAL
	match st:
		BridgeSnapshot.STATE_NORMAL:
			return GOOD
		BridgeSnapshot.STATE_SAFE_ACTIVE:
			return BAD
		BridgeSnapshot.STATE_RESET_REJECTED:
			return WARN
		_:
			return NEUTRAL

func _actuator_color(a: String) -> Color:
	match a:
		BridgeSnapshot.ACTUATOR_SAFE_STOPPED:
			return BAD
		BridgeSnapshot.ACTUATOR_STOP_ACK:
			return WARN
		BridgeSnapshot.ACTUATOR_RESUME_ACK:
			return NEUTRAL      # RESUME_RECEIVED is a RECEIPT only: not green, not proof that operation resumed
		_:
			return MUTED

func _bool_text(b: bool) -> String:
	return "true" if b else "false"

func _on_snapshot(snap: Dictionary):
	_last_snap = snap
	_apply_snapshot(snap)
	_push_history(snap)
	var now_ms := Time.get_ticks_msec()
	_health.observe(snap, now_ms)
	_detector.observe_sample(now_ms, snap)
	_apply_plc_fault_rows(snap)
	_refresh_diag_views()
	if OS.get_environment("COCKPIT_PROOF") == "1":
		print("PROOF UI snapshot: state=", snap["protective_state"],
			" stale=", snap["stale"], " fault=", snap["fault_active"],
			" act=", snap["actuator_result"], " pend=", snap["pending_cmd"],
			" pendseq=", snap["pending_cmd_seq"])
		print("PROOF HMI state=", snap["protective_state"],
			" color=", _color_name(_state_color(snap["protective_state"])),
			" conn=", _conn_status_name, " history=", _history.size())
		print("PROOF PLC state=", snap.get("plc_state", "UNAVAILABLE"),
			" avail=", snap.get("plc_data_available", false),
			" cycles=", snap.get("completed_cycles", 0),
			" current=", snap.get("current_cycle", 0))

func _color_name(c: Color) -> String:
	if c.is_equal_approx(GOOD):
		return "green"
	if c.is_equal_approx(BAD):
		return "red"
	if c.is_equal_approx(WARN):
		return "amber"
	return "gray"

func _apply_snapshot(snap: Dictionary):
	var st: String = snap["protective_state"]
	var known: bool = BridgeSnapshot.PROTECTIVE_STATES.has(st)
	var col: Color = _state_color(st)

	_state_value_label.text = st
	_state_value_label.add_theme_color_override("font_color", col)
	if st == BridgeSnapshot.STATE_RESET_REJECTED:
		_state_sub_label.text = "transient manager observation (not a permanent mode)"
	elif not known:
		_state_sub_label.text = "unrecognized state value — shown as received"
	else:
		_state_sub_label.text = "manager-reported protective state"
	_state_badge_sb.set_border_color(col)
	_state_badge_sb.bg_color = _dark_tint(col)
	_state_card_sb.set_border_color(_dim(col))
	_state_badge.queue_redraw()

	_fault_label.text = _bool_text(snap["fault_active"])
	_fault_label.add_theme_color_override("font_color", BAD if snap["fault_active"] else GOOD)
	_seq_labels["active"].text = str(snap["active_fault_seq"])
	_seq_labels["highest"].text = str(snap["highest_fault_seq"])
	_seq_labels["cleared"].text = _bool_text(snap["condition_cleared"])
	_seq_labels["cleared"].add_theme_color_override("font_color", GOOD if snap["condition_cleared"] else MUTED)
	_act_label.text = snap["actuator_result"]
	_act_label.add_theme_color_override("font_color", _actuator_color(snap["actuator_result"]))
	_pend_label.text = snap["pending_cmd"]
	_pend_label.add_theme_color_override("font_color", INFO if snap["pending_cmd"] != BridgeSnapshot.CMD_NONE else MUTED)
	_pend_seq_label.text = str(snap["pending_cmd_seq"])

	# Stale telemetry is a MANAGER-reachability warning, not a TCP disconnect.
	_stale_banner.visible = bool(snap["stale"])
	_link_lost_note.visible = not _connected

	# 3D cell colouring uses ONLY the verified bridge fields: protective_state,
	# TCP link state and stale.
	_cell.set_safety(st, col, _connected, bool(snap["stale"]))
	_cell_status_label.text = "SAFETY STATUS: %s" % st
	_cell_status_label.add_theme_color_override("font_color", col)
	_cell_status_sb.set_border_color(_dim(col))
	_cell_status_sb.bg_color = _dark_tint(col)
	_cell_status.queue_redraw()

	# Task 5.6: drive the 3D arm from verified PLC telemetry.  Motion freezes
	# when PLC data is unavailable or a protective stop (SAFE_STATE_ACTIVE) is
	# active.  Protective state and PLC execution state are kept distinct.
	var plc_avail: bool = bool(snap.get("plc_data_available", false))
	var plc_st: String = str(snap.get("plc_state", BridgeSnapshot.PLC_UNAVAILABLE))
	var protective_active: bool = st == BridgeSnapshot.STATE_SAFE_ACTIVE
	_cell.set_plc(plc_st, plc_avail, protective_active, _connected)
	# Task 7 — feed verified telemetry into the 3D PLC panel LEDs.
	_cell.set_plc_hw(plc_st, plc_avail, _connected,
		st, bool(snap.get("fault_active", false)),
		str(snap.get("actuator_result", "UNKNOWN")))
	_apply_plc_readout(plc_st, plc_avail, protective_active)
	_refresh_link_views()

# ---------------------------------------------------------------------------
# Observed state changes — change-based sampling, never per-snapshot spam
# ---------------------------------------------------------------------------

func _fmt_value(v) -> String:
	return str(v)

func _push_history(snap: Dictionary):
	var changes: PackedStringArray = PackedStringArray()
	if _sig_prev.is_empty():
		changes.append("first sample (baseline): state=%s; fault=%s; stale=%s; actuator=%s" % [
			snap["protective_state"], _fmt_value(snap["fault_active"]),
			_fmt_value(snap["stale"]), snap["actuator_result"]])
	else:
		for k in HISTORY_FIELDS:
			var before = _sig_prev.get(k, null)
			var after = snap.get(k, null)
			if before != after:
				changes.append("%s: %s -> %s" % [k, _fmt_value(before), _fmt_value(after)])
		if changes.is_empty():
			return  # identical snapshot: NO new history entry
	for k in HISTORY_FIELDS:
		_sig_prev[k] = snap.get(k, null)
	var entry := {
		"time": Time.get_time_string_from_system(false),
		"ts": int(snap["timestamp"]),
		"text": "; ".join(changes),
		"color": _state_color(snap["protective_state"]),
	}
	_history.push_front(entry)
	if _history.size() > HISTORY_CAP:
		_history.resize(HISTORY_CAP)
	_rebuild_timeline()
	if OS.get_environment("COCKPIT_PROOF") == "1":
		print("PROOF HISTORY n=", _history.size(), " t=", entry["ts"], " ", entry["text"])
		print("PROOF 3D ", _cell.debug_state())

func _rebuild_timeline():
	for c in _timeline_rows.get_children():
		_timeline_rows.remove_child(c)
		c.queue_free()
	_timeline_empty = Label.new()
	_timeline_empty.text = "(no state changes observed yet)"
	_timeline_empty.add_theme_font_size_override("font_size", 12)
	_timeline_empty.add_theme_color_override("font_color", MUTED)
	_timeline_rows.add_child(_timeline_empty)
	_timeline_empty.visible = _history.is_empty()
	_timeline_empty.add_theme_font_size_override("font_size", 13)
	for e in _history:
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 10)
		var dot := Panel.new()
		var dsb := StyleBoxFlat.new()
		dsb.bg_color = e["color"]
		dsb.set_corner_radius_all(4)
		dot.add_theme_stylebox_override("panel", dsb)
		dot.custom_minimum_size = Vector2(8, 8)
		dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		row.add_child(dot)
		var tl := Label.new()
		tl.text = "%s   t=%d ms" % [e["time"], e["ts"]]
		tl.custom_minimum_size = Vector2(160, 0)
		tl.add_theme_font_size_override("font_size", 13)
		tl.add_theme_color_override("font_color", MUTED)
		row.add_child(tl)
		var xl := Label.new()
		xl.text = e["text"]
		xl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		xl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		xl.add_theme_font_size_override("font_size", 13)
		xl.add_theme_color_override("font_color", TEXT)
		row.add_child(xl)
		_timeline_rows.add_child(row)

func _clear_history():
	_history.clear()
	_sig_prev = {}
	_rebuild_timeline()

# ---------------------------------------------------------------------------
# Screenshot capture (Godot Viewport API only) and connect control
# ---------------------------------------------------------------------------

func _unhandled_key_input(event: InputEvent):
	if event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_F12:
				_capture_to("user://screenshot.png")
			KEY_1:
				_on_view_pressed("OVERVIEW")
			KEY_2:
				_on_view_pressed("ROBOT")
			KEY_3:
				_on_view_pressed("PLC")
			KEY_4:
				_on_view_pressed("TOP")
			KEY_O:
				if _orbit_btn:
					_orbit_btn.button_pressed = not _orbit_btn.button_pressed

func _capture_screenshot():
	_capture_to("user://screenshot.png")

func _capture_to(path: String):
	var img := get_viewport().get_texture().get_image()
	var err := img.save_png(path)
	if err == OK:
		var bytes = FileAccess.get_file_as_bytes(path) if FileAccess.file_exists(path) else null
		var size := -1
		if bytes != null:
			size = bytes.size()
		printerr("SCREENSHOT_SAVED:", path, " SIZE:", size)
	else:
		printerr("SCREENSHOT_FAILED err=", err)

## Automation aid for locked-down environments where OS key injection is
## blocked: when COCKPIT_SHOT_DIR/request.txt exists, its first line is the
## target filename. Capture uses the SAME Viewport API as F12.
func _check_shot_request():
	var dir := OS.get_environment("COCKPIT_SHOT_DIR")
	if dir.is_empty():
		return
	var req := dir.path_join("request.txt")
	if not FileAccess.file_exists(req):
		return
	var f := FileAccess.open(req, FileAccess.READ)
	if f == null:
		return
	var name := f.get_line().strip_edges()
	f.close()
	DirAccess.remove_absolute(req)
	if name.is_empty():
		return
	_capture_to(dir.path_join(name))

func _open_sorting_module():
	# Smart Sorting Cell lives INSIDE the Cockpit shell (no detached demo scene).
	if get_tree().get_nodes_in_group("cockpit_shell").size() > 0:
		get_tree().call_group("cockpit_shell", "goto_page", "sorting")
		return
	get_tree().change_scene_to_file("res://scenes/sorting_demo.tscn")

func _toggle_connect():
	if _connected:
		client.stop()
		return
	var hp := _host_edit.text.strip_edges()
	var p := int(_port_edit.text.strip_edges())
	if hp.is_empty() or p <= 0 or p > 65535:
		return
	client.start(hp, p)
