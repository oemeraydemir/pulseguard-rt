extends Control

## PulseGuard RT — Cockpit shell (Phase C + D)
## ============================================================================
## Main application entry (project run/main_scene).  Hosts the 12 Cockpit pages
## and the Smart Sorting Cell 3D view.  READ-ONLY OBSERVER: no code path here
## sends SAFE_STOP / RESET / RESUME / actuator / PLC commands.
## Production state is OWNED by the C model (src/sorting_plc.h):
##   FIXTURE mode : plays tool/trace_gen output (host run of the C model)
##   LIVE mode    : shows only what the QNX telemetry bridge supplies
## Production motion freezes on STALE / DISCONNECTED / UNKNOWN or protective
## stop; the UI, link status and event display keep running (the engine clock is never stopped).

const CELL_SCENE := "res://scenes/sorting_cell_3d.tscn"
const MAIN_PAGE_SCENE := preload("res://main.tscn")

const BG := Color(0.055, 0.068, 0.088)
const PANEL := Color(0.100, 0.125, 0.160)
const BORDER := Color(0.200, 0.240, 0.300)
const TEXT := Color(0.920, 0.940, 0.960)
const MUTED := Color(0.580, 0.630, 0.700)
const ACCENT := Color(0.280, 0.700, 0.900)
const GOOD := Color(0.240, 0.820, 0.520)
const WARN := Color(0.980, 0.720, 0.220)
const BAD := Color(0.940, 0.320, 0.300)

const PAGES := [
	["overview", "1  Overview"], ["sorting", "2  Legacy Single-Robot Cell (not the 4-arm line)"], ["qnx", "3  QNX Protective Core"],
	["plc", "4  PLC / I/O"], ["iot", "5  IoT / Device Health"], ["production", "6  Production / Packages"],
	["analytics", "7  Analytics / ML"], ["ai", "8  AI Diagnostics"], ["events", "9  Events"],
	["hypervisor", "10 Hypervisor"], ["settings", "11 Settings / System"],
	["dispatch", "12 Four-Arm Digital Twin (3D)"], ["pipeline", "13 Live 4-Zone Pipeline"], ["evidence", "14 Test Evidence"], ["scenarios", "15 Scenarios & Targets"], ["library", "16 Component Library"],
	["factory", "17 Virtual Factory Replay"],
]
const LIVE_STALE_MS := 1500
const EVENT_CAP := 200

var mode := "FIXTURE"                        # "FIXTURE" | "LIVE"
var main_page: Control
var fixture: FixtureSource
var adapter := ProductionAdapter.new()
var stats := ProductionStats.new()
var health := DeviceHealth.new()
var detector := AnomalyDetector.new()

var state: Dictionary = ProductionAdapter.unknown_state(ProductionAdapter.SRC_UNKNOWN)
var _last_live_snap: Dictionary = {}
var _live_state: Dictionary = {}
var _ever_live := false
var _live_connected := false
var _events: Array = []
var _pkgs: Dictionary = {}
var _pkg_order: Array = []
var _prev_step := ""
var _prev_stop := false
var _prev_src := ""
var _acc := 0.0

var _pages := {}
var _nav_buttons := {}
var _banner: Label
var _banner_panel: PanelContainer
var _svc: SubViewportContainer
var _sv: SubViewport
var _cell: Node3D
var _slots := {}
var _lbl := {}
var _txt := {}
var _cur_page := "overview"
var _job_out: TextEdit
var _host_edit: LineEdit
var _port_edit: LineEdit
var _mode_btn: Button
# --- Dispatch Cell (4-zone pipeline-3) integration ---
var _dispatch: Control
var _dispatch_summary: Dictionary = {}

# --- professional IoT device-health cards ---
var _iot_cards := {}
# --- four-arm Overview (page 1) + read-only test evidence view (page 14) ---
var _ov4: OverviewFourArm
var _evidence: Dictionary = {}
var _evidence_guest: Dictionary = {}
var _explorer: EvidenceExplorer
var _scen_page: ScenariosPage
var _lib_holder: VBoxContainer
var _lib_built := false
var _ev_acc := 99.0
# --- professional overview dashboard cards ---
var _ov_prot_dot_sb: StyleBoxFlat
var _ov_src_dot_sb: StyleBoxFlat

func _ready() -> void:
	add_to_group("cockpit_shell")
	set_anchors_preset(Control.PRESET_FULL_RECT)
	var bd := ColorRect.new()
	bd.color = BG
	bd.set_anchors_preset(Control.PRESET_FULL_RECT)
	bd.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(bd)
	_build_layout()
	_build_cell()
	fixture = FixtureSource.new()
	add_child(fixture)
	fixture.row_played.connect(_on_fixture_state)
	_build_pages()
	# The legacy single-cell 3D view lives on page 2; keep it inside the tree from the start so its
	# _ready() runs even before page 2 is opened (page 1 no longer hosts a 3D slot).
	_attach_cell(_slots["sorting"])
	main_page = MAIN_PAGE_SCENE.instantiate()
	_pages["qnx"].add_child(main_page)
	main_page.client.snapshot_received.connect(_on_live_snapshot)
	main_page.client.status_changed.connect(_on_live_status)
	if OS.get_environment("COCKPIT_AUTOCONNECT") == "1":
		_set_mode("LIVE")
		main_page.call_deferred("_toggle_connect")
	else:
		_set_mode("FIXTURE")
	goto_page("overview")

# ---------------------------------------------------------------- layout --
func _label(parent: Node, text: String, size: int = 13, col: Color = TEXT) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", col)
	parent.add_child(l)
	return l

func _style(col: Color, border: Color = BORDER) -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = col
	sb.set_corner_radius_all(6)
	sb.set_border_width_all(1)
	sb.set_border_color(border)
	sb.set_content_margin_all(8)
	return sb

func _build_layout() -> void:
	var root := HBoxContainer.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_theme_constant_override("separation", 0)
	add_child(root)
	var nav_panel := PanelContainer.new()
	nav_panel.custom_minimum_size = Vector2(214, 0)
	nav_panel.add_theme_stylebox_override("panel", _style(PANEL))
	root.add_child(nav_panel)
	var nv := VBoxContainer.new()
	nv.add_theme_constant_override("separation", 4)
	nav_panel.add_child(nv)
	_label(nv, "PULSEGUARD RT", 16, ACCENT)
	_label(nv, "Smart Sorting Cell", 11, MUTED)
	for p in PAGES:
		var b := Button.new()
		b.text = p[1]
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.focus_mode = Control.FOCUS_NONE
		b.pressed.connect(goto_page.bind(p[0]))
		nv.add_child(b)
		_nav_buttons[p[0]] = b
	var sp := Control.new()
	sp.size_flags_vertical = Control.SIZE_EXPAND_FILL
	nv.add_child(sp)
	var ro := _label(nv, "READ-ONLY OBSERVER\nno control path to QNX / PLC", 11, MUTED)
	ro.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var right := VBoxContainer.new()
	right.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right.add_theme_constant_override("separation", 6)
	root.add_child(right)
	_banner_panel = PanelContainer.new()
	_banner_panel.add_theme_stylebox_override("panel", _style(PANEL))
	right.add_child(_banner_panel)
	_banner = _label(_banner_panel, "SOURCE: UNKNOWN", 13, MUTED)
	var stack := Control.new()
	stack.size_flags_vertical = Control.SIZE_EXPAND_FILL
	stack.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right.add_child(stack)
	stack.set_meta("is_stack", true)
	set_meta("stack", stack)

func _build_cell() -> void:
	_svc = SubViewportContainer.new()
	_svc.stretch = true
	_svc.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_svc.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_sv = SubViewport.new()
	_sv.own_world_3d = true
	_sv.msaa_3d = Viewport.MSAA_2X
	_svc.add_child(_sv)
	_cell = load(CELL_SCENE).instantiate()
	_sv.add_child(_cell)

func _attach_cell(slot: Control) -> void:
	if _svc.get_parent() != null:
		_svc.get_parent().remove_child(_svc)
	slot.add_child(_svc)
	_svc.set_anchors_preset(Control.PRESET_FULL_RECT)

func _new_page(id: String) -> VBoxContainer:
	var holder := MarginContainer.new()
	holder.set_anchors_preset(Control.PRESET_FULL_RECT)
	holder.add_theme_constant_override("margin_left", 10)
	holder.add_theme_constant_override("margin_right", 10)
	holder.add_theme_constant_override("margin_top", 6)
	holder.add_theme_constant_override("margin_bottom", 8)
	holder.visible = false
	get_meta("stack").add_child(holder)
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 6)
	holder.add_child(v)
	_pages[id] = holder
	return v

func _kv(parent: Node, key: String, cap: String) -> void:
	var hb := HBoxContainer.new()
	var k := _label(hb, cap, 12, MUTED)
	k.custom_minimum_size = Vector2(190, 0)
	var v := _label(hb, "--", 13, TEXT)
	v.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	parent.add_child(hb)
	_lbl[key] = v

func _textbox(parent: Node, key: String, min_h: int = 140) -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = false
	r.fit_content = false
	r.scroll_active = true
	r.size_flags_vertical = Control.SIZE_EXPAND_FILL
	r.custom_minimum_size = Vector2(0, min_h)
	r.add_theme_font_size_override("normal_font_size", 12)
	parent.add_child(r)
	_txt[key] = r
	return r

func _build_pages() -> void:
	# 1 Overview: professional dashboard with 3D cell + status cards
	var ov := _new_page("overview")
	# -- top dashboard strip with status indicators --
	var dash := HFlowContainer.new()   # wraps instead of widening the page (four-arm view needs the full width)
	dash.add_theme_constant_override("h_separation", 8)
	dash.add_theme_constant_override("v_separation", 4)
	ov.add_child(dash)
	# consistent navigation from the main page (display pages only; none of these starts a test or sends a command)
	var navrow := HFlowContainer.new()
	navrow.add_theme_constant_override("h_separation", 6)
	ov.add_child(navrow)
	for nb in [["Test Evidence · Run Explorer", "evidence"], ["Scenarios & Targets", "scenarios"], ["Four-arm 3D Digital Twin (live / replay)", "dispatch"], ["Live 4-zone pipeline", "pipeline"], ["Legacy single-robot cell (3D, NOT the four-arm line)", "sorting"], ["Component library", "library"]]:
		var b := Button.new()
		b.text = str(nb[0])
		b.add_theme_font_size_override("font_size", 12)
		b.pressed.connect(goto_page.bind(str(nb[1])))
		navrow.add_child(b)
	# protective state card
	var prot_card := PanelContainer.new()
	prot_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	prot_card.custom_minimum_size = Vector2(200, 0)
	dash.add_child(prot_card)
	var prot_v := HBoxContainer.new()
	prot_v.add_theme_constant_override("separation", 8)
	prot_card.add_child(prot_v)
	var prot_dot := Panel.new()
	_ov_prot_dot_sb = StyleBoxFlat.new()
	_ov_prot_dot_sb.bg_color = MUTED
	_ov_prot_dot_sb.set_corner_radius_all(6)
	prot_dot.add_theme_stylebox_override("panel", _ov_prot_dot_sb)
	prot_dot.custom_minimum_size = Vector2(12, 12)
	prot_dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	prot_v.add_child(prot_dot)
	_lbl["ov_prot"] = _label(prot_v, "PROTECTIVE: --", 12, TEXT)
	# source card
	var src_card := PanelContainer.new()
	src_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	src_card.custom_minimum_size = Vector2(160, 0)
	dash.add_child(src_card)
	var src_v := HBoxContainer.new()
	src_v.add_theme_constant_override("separation", 8)
	src_card.add_child(src_v)
	var src_dot := Panel.new()
	_ov_src_dot_sb = StyleBoxFlat.new()
	_ov_src_dot_sb.bg_color = MUTED
	_ov_src_dot_sb.set_corner_radius_all(6)
	src_dot.add_theme_stylebox_override("panel", _ov_src_dot_sb)
	src_dot.custom_minimum_size = Vector2(12, 12)
	src_dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	src_v.add_child(src_dot)
	_lbl["ov_src"] = _label(src_v, "SOURCE: --", 12, TEXT)
	# step / package / dest / counters cards
	for kc in [["ov_step", "1-CELL STEP: --"], ["ov_pkg", "1-CELL PKG: --"], ["ov_dest", "1-CELL DEST: --"], ["ov_cnt", "1-CELL A/B/C/MAN: --"]]:
		var c := PanelContainer.new()
		c.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
		dash.add_child(c)
		_lbl[kc[0]] = _label(c, kc[1], 12, TEXT)
	# Dispatch (4-zone pipeline) summary card — fed by the Dispatch page itself
	var dpc := PanelContainer.new()
	dpc.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	dash.add_child(dpc)
	_lbl["ov_dispatch"] = _label(dpc, "DISPATCH (4Z): --", 12, TEXT)
	# -- four-arm cell overview (display only). The legacy single-cell 3D view stays
	#    reachable on page 2 (Smart Sorting Cell); nothing was deleted. --
	_ov4 = OverviewFourArm.new()
	ov.add_child(_ov4)
	# 14 Test Evidence: read-only summary of the last evidence run (raw logs stay the evidence)
	var evp := _new_page("evidence")
	_explorer = EvidenceExplorer.new()
	_explorer.request_page.connect(goto_page)
	evp.add_child(_explorer)
	var scp := _new_page("scenarios")
	_scen_page = ScenariosPage.new()
	_scen_page.request_page.connect(goto_page)
	scp.add_child(_scen_page)
	# 17 Virtual factory replay: SIMULATION trace player (read-only, no control path)
	var fcp := _new_page("factory")
	fcp.add_child(FactoryReplayView.new())
	# 16 Component library (LEGACY / REFERENCE components): instantiated lazily on first visit
	_lib_holder = _new_page("library")
	# 2 Smart Sorting Cell: camera presets + package panel
	var sc := _new_page("sorting")
	var legacy_note := _label(sc, "LEGACY SINGLE-ROBOT VIEW — this scene shows ONE robot and is NOT the four-arm production line (RED/BLUE/GREEN/YELLOW). The four-arm 3D Digital Twin is page 12.", 12, WARN)
	legacy_note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	var tb := HBoxContainer.new()
	sc.add_child(tb)
	for cp in [["OVERVIEW", "Overview"], ["CONVEYOR", "Conveyor"], ["WEIGH", "Weighing"], ["ROBOT", "Robot"], ["PLC", "PLC cabinet"], ["MANUAL", "Manual insp."]]:
		var b := Button.new()
		b.text = cp[1]
		b.focus_mode = Control.FOCUS_NONE
		b.pressed.connect(_cam_preset.bind(cp[0]))
		tb.add_child(b)
	var body := HBoxContainer.new()
	body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	sc.add_child(body)
	var sslot := Control.new()
	sslot.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sslot.size_flags_vertical = Control.SIZE_EXPAND_FILL
	body.add_child(sslot)
	_slots["sorting"] = sslot
	var side := PanelContainer.new()
	side.custom_minimum_size = Vector2(330, 0)
	side.add_theme_stylebox_override("panel", _style(PANEL))
	body.add_child(side)
	var sv := VBoxContainer.new()
	side.add_child(sv)
	_label(sv, "ACTIVE PACKAGE (from C model state)", 12, ACCENT)
	for kc in [["s_step", "PLC sorting step"], ["s_id", "package_id"], ["s_color", "color"], ["s_weight", "weight"],
			["s_dims", "dimensions"], ["s_class", "classification"], ["s_dest", "destination"], ["s_station", "station"],
			["s_cnt", "A / B / C / MAN / REJ"], ["s_cyc", "completed cycles"], ["s_na", "not provided by source"]]:
		_kv(sv, kc[0], kc[1])
	_lbl["s_na"].autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_lbl["s_na"].custom_minimum_size = Vector2(130, 0)
	# 3 QNX page is filled in _ready (main cockpit)
	var q := _new_page("qnx")
	q.get_parent().remove_child(q)   # main_page is added directly to the holder
	q.queue_free()
	_pages["qnx"].set_anchors_preset(Control.PRESET_FULL_RECT)
	# 4 PLC / I/O — enhanced with grouped sections
	var pl := _new_page("plc")
	_label(pl, "PLC / I/O", 16, ACCENT)
	var plc_live := PanelContainer.new()
	plc_live.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	pl.add_child(plc_live)
	var plc_live_v := VBoxContainer.new()
	plc_live_v.add_theme_constant_override("separation", 4)
	plc_live.add_child(plc_live_v)
	_label(plc_live_v, "OBSERVED VALUES (from telemetry bridge)", 12, ACCENT)
	for kc in [["p_plc", "PLC state (9-state cell, LIVE only)"], ["p_mask", "PLC fault mask"], ["p_prot", "protective state"],
			["p_act", "actuator result"], ["p_pend", "pending command"], ["p_step", "sorting step (C model)"],
			["p_pipe", "Dispatch pipeline-3 live"]]:
		_kv(plc_live_v, kc[0], kc[1])
	var plc_der := PanelContainer.new()
	plc_der.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	pl.add_child(plc_der)
	var plc_der_v := VBoxContainer.new()
	plc_der_v.add_theme_constant_override("separation", 4)
	plc_der.add_child(plc_der_v)
	_label(plc_der_v, "DERIVED INDICATORS — from step, NOT real I/O (NOT_CONFIGURED)", 12, WARN)
	for kc in [["p_i1", "infeed sensor (derived)"], ["p_i2", "load cell active (derived)"], ["p_i3", "gripper closed (derived)"], ["p_i4", "motion permitted (derived)"]]:
		_kv(plc_der_v, kc[0], kc[1])
	var plc_note := _label(pl, "Real I/O telemetry: NOT_CONFIGURED — no fieldbus/sensor channel exported by the bridge.", 11, MUTED)
	plc_note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# 5 IoT / Device Health — professional card-based layout
	var io := _new_page("iot")
	_label(io, "IoT / DEVICE HEALTH", 16, ACCENT)
	_label(io, "Observable endpoints derived from QNX telemetry bridge — no physical IoT sensors exist", 11, MUTED)
	var io_scroll := ScrollContainer.new()
	io_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	io.add_child(io_scroll)
	var io_grid := VBoxContainer.new()
	io_grid.add_theme_constant_override("separation", 6)
	io_grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	io_scroll.add_child(io_grid)
	for dev_id in ["telemetry_link", "safe_state_manager", "virtual_cell", "rt_controller", "sensor_sim"]:
		var card := PanelContainer.new()
		card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
		io_grid.add_child(card)
		var cv := VBoxContainer.new()
		cv.add_theme_constant_override("separation", 2)
		card.add_child(cv)
		var top_row := HBoxContainer.new()
		top_row.add_theme_constant_override("separation", 8)
		cv.add_child(top_row)
		var dot := Panel.new()
		var dot_sb := StyleBoxFlat.new()
		dot_sb.bg_color = MUTED
		dot_sb.set_corner_radius_all(5)
		dot.add_theme_stylebox_override("panel", dot_sb)
		dot.custom_minimum_size = Vector2(10, 10)
		dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		top_row.add_child(dot)
		var name_l := _label(top_row, dev_id, 13, TEXT)
		name_l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		var state_l := _label(top_row, "UNKNOWN", 12, MUTED)
		var detail_l := _label(cv, "--", 11, MUTED)
		detail_l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		var meta_l := _label(cv, "source: -- | age: -- | quality: --", 10, MUTED)
		_iot_cards[dev_id] = {"dot_sb": dot_sb, "name": name_l, "state": state_l, "detail": detail_l, "meta": meta_l}
	# sensor channels section (NOT_CONFIGURED)
	var sens_card := PanelContainer.new()
	sens_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	io_grid.add_child(sens_card)
	var sens_v := VBoxContainer.new()
	sens_v.add_theme_constant_override("separation", 2)
	sens_card.add_child(sens_v)
	_label(sens_v, "ENVIRONMENTAL / PROCESS SENSOR CHANNELS", 12, WARN)
	for ch in DeviceAdapter.unconfigured_channels():
		var cr := HBoxContainer.new()
		cr.add_theme_constant_override("separation", 8)
		sens_v.add_child(cr)
		_label(cr, "●", 10, MUTED)
		var cl := _label(cr, str(ch["name"]), 11, MUTED)
		cl.custom_minimum_size = Vector2(200, 0)
		_label(cr, str(ch["provenance"]), 11, WARN)
		_label(cr, "value: %s | unit: %s" % [str(ch["value"]), str(ch["unit"])], 11, MUTED)
	var iot_note := _label(io, "3D cell indicators are ILLUSTRATIVE; only protective_state, plc_state, sorting step and counters come from the bridge.", 11, MUTED)
	iot_note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# 6 Production
	var pr := _new_page("production")
	_label(pr, "PRODUCTION / PACKAGES", 16, ACCENT)
	_label(pr, "Packages seen by this cockpit session (not a complete traceability record — no event sequence / retention from the bridge)", 11, WARN)
	_textbox(pr, "pkgs")
	# 7 Analytics / ML — enhanced layout
	var an := _new_page("analytics")
	_label(an, "ANALYTICS", 16, ACCENT)
	var stats_card := PanelContainer.new()
	stats_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	stats_card.size_flags_vertical = Control.SIZE_EXPAND_FILL
	an.add_child(stats_card)
	var stats_cv := VBoxContainer.new()
	stats_cv.add_theme_constant_override("separation", 4)
	stats_card.add_child(stats_cv)
	_label(stats_cv, "PRODUCTION STATISTICS (Welford mean/std, z-score, rate counting)", 12, ACCENT)
	_label(stats_cv, "Method: statistical / heuristic — NOT machine learning", 11, MUTED)
	var stats_tb := RichTextLabel.new()
	stats_tb.bbcode_enabled = false
	stats_tb.fit_content = false
	stats_tb.scroll_active = true
	stats_tb.size_flags_vertical = Control.SIZE_EXPAND_FILL
	stats_tb.custom_minimum_size = Vector2(0, 120)
	stats_tb.add_theme_font_size_override("normal_font_size", 12)
	stats_cv.add_child(stats_tb)
	_txt["stats"] = stats_tb
	# ML status card
	var ml_card := PanelContainer.new()
	ml_card.add_theme_stylebox_override("panel", _style(PANEL, WARN))
	an.add_child(ml_card)
	var ml_cv := VBoxContainer.new()
	ml_cv.add_theme_constant_override("separation", 4)
	ml_card.add_child(ml_cv)
	var ms := ProviderAdapter.ml_status()
	_label(ml_cv, "MACHINE LEARNING: " + str(ms["state"]), 13, WARN)
	_label(ml_cv, "artifact=%s | inference=%s | evaluation=%s" % [str(ms["artifact"]), str(ms["inference_path"]), str(ms["evaluation_evidence"])], 11, MUTED)
	_label(ml_cv, "No trained model, dataset, or inference provider exists in this build.", 11, MUTED)
	_label(ml_cv, str(ms["statistics_note"]) + " No accuracy is claimed.", 11, MUTED)
	var ml_ext := _label(ml_cv, "Future: model provider interface is extensible — connect a trained model via the provider API when available.", 11, MUTED)
	ml_ext.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# anomaly card
	var anom_card := PanelContainer.new()
	anom_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	anom_card.size_flags_vertical = Control.SIZE_EXPAND_FILL
	an.add_child(anom_card)
	var anom_cv := VBoxContainer.new()
	anom_cv.add_theme_constant_override("separation", 4)
	anom_card.add_child(anom_cv)
	_label(anom_cv, "ANOMALY DETECTION BASELINE (EWMA / z-score — statistical, not ML)", 12, ACCENT)
	var anom_tb := RichTextLabel.new()
	anom_tb.bbcode_enabled = false
	anom_tb.fit_content = false
	anom_tb.scroll_active = true
	anom_tb.size_flags_vertical = Control.SIZE_EXPAND_FILL
	anom_tb.custom_minimum_size = Vector2(0, 100)
	anom_tb.add_theme_font_size_override("normal_font_size", 12)
	anom_cv.add_child(anom_tb)
	_txt["anom"] = anom_tb
	# 8 AI diagnostics — enhanced with provider status
	var ai := _new_page("ai")
	var ai_ban := PanelContainer.new()
	ai_ban.add_theme_stylebox_override("panel", _style(BAD, BAD))
	ai.add_child(ai_ban)
	var ai_ban_l := _label(ai_ban, OpsAdvisor.BANNER, 14, Color.WHITE)
	ai_ban_l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	# provider status card
	var prov_card := PanelContainer.new()
	prov_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	ai.add_child(prov_card)
	var prov_v := VBoxContainer.new()
	prov_v.add_theme_constant_override("separation", 2)
	prov_card.add_child(prov_v)
	var ps := ProviderAdapter.ai_status()
	_label(prov_v, "AI PROVIDER STATUS", 12, ACCENT)
	for pk in ["provider", "mode", "external_data_sharing", "live_ai_model", "credential", "authority"]:
		var pr2 := HBoxContainer.new()
		var pk_l := _label(pr2, pk, 11, MUTED)
		pk_l.custom_minimum_size = Vector2(200, 0)
		_label(pr2, str(ps[pk]), 11, WARN if str(ps[pk]).contains("NOT") else TEXT)
		prov_v.add_child(pr2)
	_label(prov_v, "Findings are derived from telemetry evidence only. No external AI service is configured.", 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_textbox(ai, "ai", 200)
	var jb := Button.new()
	jb.text = "Create DRAFT job proposal (preview only — cannot be submitted)"
	jb.focus_mode = Control.FOCUS_NONE
	jb.pressed.connect(_make_job_draft)
	ai.add_child(jb)
	_job_out = TextEdit.new()
	_job_out.editable = false
	_job_out.custom_minimum_size = Vector2(0, 150)
	ai.add_child(_job_out)
	# 9 Events — enhanced
	var ev := _new_page("events")
	_label(ev, "EVENT LOG", 16, ACCENT)
	_label(ev, "Sampled state transitions from this cockpit session — not a complete event log (no sequence numbers / retention from bridge)", 11, WARN)
	_textbox(ev, "events")
	# 10 Hypervisor — enhanced with industrial integration status
	var hv := _new_page("hypervisor")
	_label(hv, "HYPERVISOR & INDUSTRIAL INTEGRATIONS", 16, ACCENT)
	var hv_card := PanelContainer.new()
	hv_card.add_theme_stylebox_override("panel", _style(PANEL, WARN))
	hv.add_child(hv_card)
	var hv_cv := VBoxContainer.new()
	hv_cv.add_theme_constant_override("separation", 4)
	hv_card.add_child(hv_cv)
	var hs := HvStatus.status()
	_label(hv_cv, "QNX HYPERVISOR: " + str(hs["state"]), 14, WARN)
	_label(hv_cv, str(hs["label"]), 12, WARN)
	_label(hv_cv, str(hs["evidence"]), 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	for k in ["vm_names", "cpu", "ram", "uptime", "isolation", "health"]:
		var hb := HBoxContainer.new()
		var kk := _label(hb, k, 11, MUTED)
		kk.custom_minimum_size = Vector2(190, 0)
		_label(hb, str(hs[k]), 12, TEXT)
		hv_cv.add_child(hb)
	var pn := _label(hv_cv, str(hs["preview_note"]), 11, MUTED)
	pn.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# Layered topology bound to the SELECTED evidence bundle (rebuilt when the selection changes).
	hv_topo_box = VBoxContainer.new()
	hv_topo_box.add_theme_constant_override("separation", 4)
	hv_cv.add_child(hv_topo_box)
	_fill_hv_topology()
	# industrial integration status card
	var ind_card := PanelContainer.new()
	ind_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	hv.add_child(ind_card)
	var ind_cv := VBoxContainer.new()
	ind_cv.add_theme_constant_override("separation", 4)
	ind_card.add_child(ind_cv)
	_label(ind_cv, "INDUSTRIAL INTEGRATION ENDPOINTS", 12, ACCENT)
	_label(ind_cv, "No real adapters or endpoints are configured in this build.", 11, MUTED)
	for ep in IndustrialAdapter.statuses():
		var ep_row := HBoxContainer.new()
		ep_row.add_theme_constant_override("separation", 12)
		ind_cv.add_child(ep_row)
		var ep_name := _label(ep_row, str(ep["name"]), 12, TEXT)
		ep_name.custom_minimum_size = Vector2(200, 0)
		_label(ep_row, str(ep["status"]), 12, WARN)
		_label(ep_row, str(ep["reason"]) + "  [%s]" % str(ep["access"]), 11, MUTED)
	# 12 Dispatch Cell (4-zone pipeline-3 observer of the authoritative C trace)
	var dp := _new_page("dispatch")
	var dc: Node = load("res://dispatch/dispatch_cell.tscn").instantiate()
	dc.name = "DispatchCell"
	dc.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	dc.size_flags_vertical = Control.SIZE_EXPAND_FILL
	dc.custom_minimum_size = Vector2(1000, 720)
	var twin_row := HBoxContainer.new()
	dp.add_child(twin_row)
	var tb_fa := Button.new()
	tb_fa.text = "Four-arm twin (live / replay)"
	tb_fa.focus_mode = Control.FOCUS_NONE
	tb_fa.pressed.connect(func() -> void: _twin_use_four_arm(true))
	twin_row.add_child(tb_fa)
	var tb_fx := Button.new()
	tb_fx.text = "Offline C-trace fixture (NOT live, NOT four-arm data)"
	tb_fx.focus_mode = Control.FOCUS_NONE
	tb_fx.pressed.connect(func() -> void: _twin_use_four_arm(false))
	twin_row.add_child(tb_fx)
	dp.add_child(dc)
	_dispatch = dc
	dc.call_deferred("enter_four_arm_mode")   # the 3D cell is the four-arm Digital Twin: live/replay state only, fixture is an explicit opt-in
	if _dispatch.has_signal("state_updated"):
		_dispatch.state_updated.connect(_on_dispatch_state)
	_push_dispatch_context()
	# 13 Live 4-Zone Pipeline — user-requested live four-zone view (read-only)
	var plp := _new_page("pipeline")
	_label(plp, "LIVE 4-ZONE PIPELINE — QNX SIMULATION", 16, ACCENT)
	# mode header (three distinct modes, no silent fallback)
	var plp_mode := PanelContainer.new()
	plp_mode.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	plp.add_child(plp_mode)
	var plp_mode_v := VBoxContainer.new()
	plp_mode_v.add_theme_constant_override("separation", 2)
	plp_mode.add_child(plp_mode_v)
	_lbl["plp_mode"] = _label(plp_mode_v, "MODE: --", 13, TEXT)
	_lbl["plp_detail"] = _label(plp_mode_v, "source detail --", 11, MUTED)
	# device / provenance labels
	var plp_dev := PanelContainer.new()
	plp_dev.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	plp.add_child(plp_dev)
	var plp_dev_v := VBoxContainer.new()
	plp_dev_v.add_theme_constant_override("separation", 2)
	plp_dev.add_child(plp_dev_v)
	_label(plp_dev_v, "DEVICE I/O: NOT CONFIGURED", 11, WARN)
	_label(plp_dev_v, "PLC / sensors: SIMULATED (QNX model source)", 11, WARN)
	_label(plp_dev_v, "Hypervisor: NOT CONFIGURED", 11, WARN)
	_label(plp_dev_v, "This view is READ-ONLY telemetry; no control path to PLC / robot / AMR.", 11, MUTED)
	# central flow
	var plp_flow := PanelContainer.new()
	plp_flow.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	plp.add_child(plp_flow)
	_lbl["plp_flow"] = _label(plp_flow, "INFEED → DWS → T-DIVERTER → RED | BLUE | GREEN | YELLOW zones", 12, TEXT)
	# four zone panels
	var plp_zones := HBoxContainer.new()
	plp_zones.add_theme_constant_override("separation", 8)
	plp_zones.size_flags_vertical = Control.SIZE_EXPAND_FILL
	plp.add_child(plp_zones)
	for z in ["RED", "BLUE", "GREEN", "YELLOW"]:
		var z_card := PanelContainer.new()
		z_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
		z_card.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		z_card.size_flags_vertical = Control.SIZE_EXPAND_FILL
		plp_zones.add_child(z_card)
		var z_v := VBoxContainer.new()
		z_v.add_theme_constant_override("separation", 4)
		z_card.add_child(z_v)
		var zone_col: Color
		match z:
			"RED": zone_col = Color(0.94, 0.32, 0.30)
			"BLUE": zone_col = Color(0.30, 0.50, 0.95)
			"GREEN": zone_col = Color(0.24, 0.82, 0.52)
			"YELLOW": zone_col = Color(0.98, 0.72, 0.22)
		_label(z_v, z + " ZONE", 14, zone_col)
		_lbl["plp_" + z.to_lower() + "_cnt"] = _label(z_v, "terminal counter: --", 13, TEXT)
		_lbl["plp_" + z.to_lower() + "_upd"] = _label(z_v, "last update: --", 10, MUTED)
		_lbl["plp_" + z.to_lower() + "_pkg"] = _label(z_v, "package: --", 10, MUTED)
		_label(z_v, "zone counter is a DIRECT terminal delivery counter (source field)", 10, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# recycling / reject bins (PROPOSED visual design — shared reject buffer, not 4 real lines)
	var plp_rc := PanelContainer.new()
	plp_rc.add_theme_stylebox_override("panel", _style(PANEL, WARN))
	plp.add_child(plp_rc)
	var plp_rc_v := VBoxContainer.new()
	plp_rc_v.add_theme_constant_override("separation", 2)
	plp_rc.add_child(plp_rc_v)
	_label(plp_rc_v, "RECYCLING / REJECT BINS (PROPOSED / SIMULATED ROUTING)", 12, WARN)
	_label(plp_rc_v, "Four visually distinct bins (RED/BLUE/GREEN/YELLOW) are PROPOSED beside each robot arm. The QNX model routes rejects to a SHARED reject buffer — the four bins are a visual proposal, NOT separately fed by the model.", 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_label(plp_rc_v, "WEIGHT OUT OF SPEC — SIMULATED/PROPOSED (no verified threshold in the data contract)", 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# 11 Settings — enhanced with system information
	var se := _new_page("settings")
	_label(se, "SETTINGS / SYSTEM", 16, ACCENT)
	var ds_card := PanelContainer.new()
	ds_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	se.add_child(ds_card)
	var ds_cv := VBoxContainer.new()
	ds_cv.add_theme_constant_override("separation", 6)
	ds_card.add_child(ds_cv)
	_label(ds_cv, "DATA SOURCE", 13, ACCENT)
	_mode_btn = Button.new()
	_mode_btn.focus_mode = Control.FOCUS_NONE
	_mode_btn.pressed.connect(_toggle_mode)
	ds_cv.add_child(_mode_btn)
	var hb2 := HBoxContainer.new()
	ds_cv.add_child(hb2)
	_label(hb2, "bridge host", 12, MUTED)
	_host_edit = LineEdit.new()
	_host_edit.text = OS.get_environment("COCKPIT_HOST") if not OS.get_environment("COCKPIT_HOST").is_empty() else "192.168.56.103"
	_host_edit.custom_minimum_size = Vector2(180, 0)
	hb2.add_child(_host_edit)
	_label(hb2, "port", 12, MUTED)
	_port_edit = LineEdit.new()
	_port_edit.text = OS.get_environment("COCKPIT_PORT") if not OS.get_environment("COCKPIT_PORT").is_empty() else "7777"
	_port_edit.custom_minimum_size = Vector2(80, 0)
	hb2.add_child(_port_edit)
	var cb := Button.new()
	cb.text = "Connect / disconnect LIVE bridge (read-only TCP)"
	cb.focus_mode = Control.FOCUS_NONE
	cb.pressed.connect(_toggle_live_connection)
	ds_cv.add_child(cb)
	var rb := Button.new()
	rb.text = "Restart FIXTURE playback"
	rb.focus_mode = Control.FOCUS_NONE
	rb.pressed.connect(_restart_fixture)
	ds_cv.add_child(rb)
	var info := _label(ds_cv, "FIXTURE = trace of the authoritative C model (tool/trace_gen.c), played offline.\nLIVE = only values from the QNX telemetry bridge; missing fields stay NOT_AVAILABLE.\nBridge schema consumed: v1.2 (additive fields optional; pipeline-3 live block when present).", 11, MUTED)
	info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	# system info card
	var sys_card := PanelContainer.new()
	sys_card.add_theme_stylebox_override("panel", _style(PANEL, BORDER))
	se.add_child(sys_card)
	var sys_cv := VBoxContainer.new()
	sys_cv.add_theme_constant_override("separation", 4)
	sys_card.add_child(sys_cv)
	_label(sys_cv, "SYSTEM INFORMATION", 13, ACCENT)
	for si in [["Product", "PulseGuard RT — Virtual Cockpit"],
			["Target Platform", "QNX 8.0.0 (guest x86_64, VirtualBox)"],
			["Renderer", "GL Compatibility (Godot 4.7)"],
			["Cockpit Role", "READ-ONLY OBSERVER — no control path to QNX / PLC"],
			["Safety Authority", "QNX protective core (src/safe_state_manager.c)"],
			["Production Authority", "C model (src/sorting_plc.h)"],
			["Dispatch (4-zone) Authority", "C pipeline (src/sorting_pipeline.h), trace: pipeline-3 fixture"],
			["Dispatch Live Data", "pipeline-3 live block when the QNX cell snapshot is fresh (else NOT_AVAILABLE)"],
			["Bridge Protocol", "TCP JSON stream (read-only, schema v1.2)"],
			["ML Provider", "NOT_CONFIGURED"],
			["AI Provider", "NOT_CONFIGURED (offline rules only)"],
			["Hypervisor", "NOT_CONFIGURED"],
			["OPC UA / MQTT", "NOT_CONFIGURED"],
			["MES / ERP / SCADA", "NOT_CONFIGURED"]]:
		var sr := HBoxContainer.new()
		var sk := _label(sr, si[0], 11, MUTED)
		sk.custom_minimum_size = Vector2(200, 0)
		_label(sr, si[1], 11, TEXT)
		sys_cv.add_child(sr)

# ------------------------------------------------------------ navigation --
func goto_page(id: String) -> void:
	if not _pages.has(id):
		return
	_cur_page = id
	for k in _pages.keys():
		_pages[k].visible = (k == id)
	for k in _nav_buttons.keys():
		_nav_buttons[k].disabled = (k == id)
	if id == "overview":
		_ev_acc = 99.0
	if id == "evidence" and _explorer != null:
		_explorer.refresh()
	if id == "scenarios" and _scen_page != null:
		_scen_page.refresh()
	if id == "library" and not _lib_built and _lib_holder != null:
		_lib_built = true
		var frame := Control.new()                      # plain Control parent: no container re-layout of the 3D viewer
		frame.size_flags_vertical = Control.SIZE_EXPAND_FILL
		frame.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		frame.clip_contents = true
		_lib_holder.add_child(frame)
		var viewer := ComponentLibraryViewer.new()      # own World3D; VISUAL ONLY, LEGACY / REFERENCE components stay reachable
		frame.add_child(viewer)
		viewer.set_anchors_preset(Control.PRESET_FULL_RECT)
	if _slots.has(id):
		_attach_cell(_slots[id])
		if id == "overview":
			_cell.set_camera_preset("OVERVIEW")

func _cam_preset(name: String) -> void:
	_cell.set_camera_preset(name)

# ---------------------------------------------------------- data sources --
func _set_mode(m: String) -> void:
	mode = m
	_push_dispatch_context()
	adapter = ProductionAdapter.new()
	state = ProductionAdapter.unknown_state(ProductionAdapter.SRC_UNKNOWN)
	_pkgs = {}
	_pkg_order = []
	_prev_step = ""
	stats.reset(ProductionAdapter.SRC_FIXTURE if m == "FIXTURE" else ProductionAdapter.SRC_LIVE)
	if m == "FIXTURE":
		fixture.start()
	else:
		fixture.stop()
		if not _last_live_snap.is_empty():
			_live_state = adapter.from_bridge(_last_live_snap)
			state = _live_state
	if _mode_btn:
		_mode_btn.text = "Mode: %s  (press to switch to %s)" % [m, "LIVE" if m == "FIXTURE" else "FIXTURE"]
	_log_event("mode set to " + m)

func _toggle_mode() -> void:
	_set_mode("LIVE" if mode == "FIXTURE" else "FIXTURE")

func _restart_fixture() -> void:
	if mode == "FIXTURE":
		_set_mode("FIXTURE")

func _toggle_live_connection() -> void:
	main_page._host_edit.text = _host_edit.text
	main_page._port_edit.text = _port_edit.text
	if mode != "LIVE":
		_set_mode("LIVE")
	main_page._toggle_connect()

# ------------------------------------------------ four-arm 3D twin feed --
## LIVE: the bridge-reported four_arm block (validated by BridgeSnapshot) -> ONE canonical FourArmTwinState -> the 3D twin.
## REPLAY: the Evidence Explorer hands recorded frames over with twin_replay_changed(); while it owns the twin, live states are NOT applied
## (and the twin itself refuses them).  The two sources are never mixed.  A dead/stale link yields a state WITHOUT values, never the last snapshot.
var _twin_replay_owner := false
var _twin_fixture_view := false

func _push_live_twin() -> void:
	if _dispatch == null or not is_instance_valid(_dispatch) or _twin_replay_owner or _twin_fixture_view:
		return
	if not _dispatch.has_method("apply_four_arm_state"):
		return
	var fa: Dictionary = {}
	if mode == "LIVE" and not _last_live_snap.is_empty() and _last_live_snap.get("four_arm", null) is Dictionary:
		fa = _last_live_snap["four_arm"]
	var si := source_info()
	var link_live: bool = mode == "LIVE" and str(si["label"]) == ProductionAdapter.SRC_LIVE and not fa.is_empty()
	_dispatch.apply_four_arm_state(FourArmTwinState.from_live(fa, link_live))

func _twin_use_four_arm(on: bool) -> void:
	if _dispatch == null or not is_instance_valid(_dispatch):
		return
	_twin_fixture_view = not on
	if on:
		_dispatch.enter_four_arm_mode()
		_push_live_twin()
	else:
		_twin_replay_owner = false
		_dispatch.leave_four_arm_mode()

## Called by the Evidence Explorer (group "cockpit_shell").  Replay REPLACES live in the twin until twin_replay_ended().
func twin_replay_changed(state: Dictionary) -> void:
	if _dispatch == null or not is_instance_valid(_dispatch) or not _dispatch.has_method("begin_replay"):
		return
	if _twin_fixture_view:
		_twin_use_four_arm(true)
	_twin_replay_owner = true
	if _dispatch.four_arm_mode() != "REPLAY":
		_dispatch.begin_replay()
	_dispatch.apply_four_arm_state(state)

func twin_replay_ended() -> void:
	_twin_replay_owner = false
	if _dispatch != null and is_instance_valid(_dispatch) and _dispatch.has_method("end_replay") and _dispatch.four_arm_mode() == "REPLAY":
		_dispatch.end_replay()
	_push_live_twin()

func _on_fixture_state(s: Dictionary) -> void:
	if mode != "FIXTURE":
		return
	_observe_state(s)

func _on_live_snapshot(snap: Dictionary) -> void:
	_last_live_snap = snap
	_ever_live = true
	var now := Time.get_ticks_msec()
	health.observe(snap, now)
	detector.observe_sample(now, snap)
	if mode == "LIVE":
		_live_state = adapter.from_bridge(snap)
		_observe_state(_live_state)
	_push_dispatch_context()
	_push_live_twin()

func _on_live_status(s: int, _detail: String) -> void:
	_live_connected = (s == BridgeClient.Status.CONNECTED)
	health.on_link(_live_connected, Time.get_ticks_msec())

# --------------------------------------------------- dispatch integration --
## Push cockpit mode/protective context into the Dispatch page (display-only).
func _push_dispatch_context() -> void:
	if _dispatch == null or not is_instance_valid(_dispatch):
		return
	if _dispatch.has_method("set_cockpit_context"):
		var prot := str(_last_live_snap.get("protective_state", "UNKNOWN")) if mode == "LIVE" and not _last_live_snap.is_empty() else "UNKNOWN"
		_dispatch.set_cockpit_context(mode, prot)

## Receive the Dispatch trace summary (read-back of the pipeline-3 C trace).
func _on_dispatch_state(s: Dictionary) -> void:
	_dispatch_summary = s

func _observe_state(s: Dictionary) -> void:
	state = s
	var now := Time.get_ticks_msec()
	stats.observe(s, now)
	var sn: String = str(s.get("step_name", ""))
	if sn != _prev_step:
		_log_event("step %s -> %s%s" % [_prev_step if not _prev_step.is_empty() else "-", sn,
			"  [pkg %d]" % int(s["pkg"]["id"]) if bool(s["has_current"]) and int(s["pkg"]["id"]) >= 0 else ""])
		_prev_step = sn
	var stop := bool(s.get("protective_stop", false))
	if stop != _prev_stop:
		_log_event("PROTECTIVE STOP " + ("ACTIVE — production motion frozen" if stop else "cleared in state"))
		_prev_stop = stop
	if bool(s.get("has_current", false)) and int(s["pkg"]["id"]) >= 0:
		var pid: int = int(s["pkg"]["id"])
		if not _pkgs.has(pid):
			_pkgs[pid] = {"id": pid, "color": -1, "weight": -1, "dest": -1, "result": "IN PROCESS", "interrupted": false}
			_pkg_order.append(pid)
		var rec: Dictionary = _pkgs[pid]
		rec["color"] = int(s["pkg"]["color"])
		if int(s["pkg"]["weight_g"]) >= 0:
			rec["weight"] = int(s["pkg"]["weight_g"])
		if int(s["pkg"]["dest"]) >= 0:
			rec["dest"] = int(s["pkg"]["dest"])
		if stop:
			rec["interrupted"] = true
		if int(s["step"]) == SortingAdapter.PkgStep.PACKAGE_COMPLETE:
			rec["result"] = "COMPLETED"

func _log_event(text: String) -> void:
	_events.push_front("[%s] %s  (%s)" % [Time.get_time_string_from_system(), text, str(state.get("source", "?"))])
	if _events.size() > EVENT_CAP:
		_events.resize(EVENT_CAP)

## Read-only evidence summary helpers (no writes, no commands, no device access).
func _reload_evidence() -> void:
	_evidence = EvidenceReader.load_latest()
	_evidence_guest = EvidenceReader.load_latest_guest()
	_ev_acc = 0.0

func _refresh_evidence_line() -> void:
	if _ev_acc >= 30.0 or _evidence.is_empty():
		_reload_evidence()
	_ev_acc += 0.1
	var ok := str(_evidence.get("state", "")) == "AVAILABLE"
	var bad: bool = ok and int((_evidence["counts"] as Dictionary).get("FAIL", 0)) > 0
	_ov4.set_evidence(EvidenceReader.one_line(_evidence) + "  |  " + EvidenceReader.guest_line(_evidence_guest), BAD if (bad or not ok) else (WARN if int((_evidence["counts"] as Dictionary).get("BLOCKED", 0)) > 0 else GOOD))

## Effective source label + whether production motion must be frozen.
func source_info() -> Dictionary:
	var now := Time.get_ticks_msec()
	if mode == "FIXTURE":
		return {"label": ProductionAdapter.SRC_FIXTURE, "frozen": false, "age_ms": 0, "detail": "offline C-model trace — NOT LIVE QNX"}
	var age: int = main_page.client.last_message_age_msec() if main_page != null else -1
	if not _live_connected:
		if _ever_live:
			return {"label": ProductionAdapter.SRC_DISCONNECTED, "frozen": true, "age_ms": age, "detail": "link lost — values shown are STALE"}
		return {"label": ProductionAdapter.SRC_UNKNOWN, "frozen": true, "age_ms": -1, "detail": "no live data received yet"}
	if age < 0 or age > LIVE_STALE_MS or bool(_last_live_snap.get("stale", false)):
		return {"label": ProductionAdapter.SRC_STALE, "frozen": true, "age_ms": age, "detail": "no fresh data (age/stale flag)"}
	return {"label": ProductionAdapter.SRC_LIVE, "frozen": false, "age_ms": age, "detail": "bridge supplied"}

# --------------------------------------------------------------- refresh --
func _process(dt: float) -> void:
	_acc += dt
	if _acc < 0.1:
		return
	_acc = 0.0
	_push_live_twin()      # also covers link loss / staleness: the twin then shows NO values instead of the last snapshot
	var si := source_info()
	var shown: Dictionary = state.duplicate(true)
	shown["source"] = si["label"]
	_cell.apply_state(shown, bool(si["frozen"]))
	if str(si["label"]) != _prev_src:
		if not _prev_src.is_empty():
			_log_event("source changed to " + str(si["label"]))
		_prev_src = str(si["label"])
	_refresh_banner(si)
	_refresh_page(si)

func _fmt_age(ms: int) -> String:
	return "n/a" if ms < 0 else ("%d ms" % ms if ms < 10000 else "%.1f s" % (float(ms) / 1000.0))

func _refresh_banner(si: Dictionary) -> void:
	var lab := str(si["label"])
	var col := GOOD
	if lab == ProductionAdapter.SRC_FIXTURE:
		col = WARN
	elif lab != ProductionAdapter.SRC_LIVE:
		col = BAD
	var prot := "STOPPED" if bool(state.get("protective_stop", false)) else "not stopped"
	if int(state.get("step", -1)) < 0:
		prot = "UNKNOWN"
	var motion := "FROZEN" if (bool(si["frozen"]) or bool(state.get("protective_stop", false))) else "running"
	_banner.text = "SOURCE: %s — %s   |   data age: %s   |   protective/production: %s   |   production motion: %s" % [lab, si["detail"], _fmt_age(int(si["age_ms"])), prot, motion]
	_banner.add_theme_color_override("font_color", col)
	_banner_panel.add_theme_stylebox_override("panel", _style(PANEL, col))

func _na(v: int) -> String:
	return str(v) if v >= 0 else ProductionAdapter.NA

func _refresh_page(si: Dictionary) -> void:
	var h: Dictionary = _cell.get_hud_data()
	match _cur_page:
		"overview":
			_lbl["ov_step"].text = "1-CELL STEP: " + str(h["step"])
			_lbl["ov_pkg"].text = "1-CELL PKG: " + (_na(int(h["id"])) if h["has_current"] else "--")
			_lbl["ov_dest"].text = "1-CELL DEST: " + (str(h["destination"]) if h["has_current"] else "--")
			_lbl["ov_cnt"].text = "1-CELL A/B/C/MAN: %s/%s/%s/%s" % [_na(int(h["cnt_A"])), _na(int(h["cnt_B"])), _na(int(h["cnt_C"])), _na(int(h["cnt_manual"]))]
			# protective state card with live dot
			var prot_stop := bool(h["protective_stop"])
			var proc_fault := bool(h["process_fault"])
			var prot_col := BAD if prot_stop or proc_fault else GOOD
			# Never show a green NORMAL when there is no valid data source (UNKNOWN / STALE / DISCONNECTED).
			var _src_known := str(si["label"]) in [ProductionAdapter.SRC_FIXTURE, ProductionAdapter.SRC_LIVE]
			if not _src_known:
				prot_col = WARN
			_ov_prot_dot_sb.bg_color = prot_col
			_lbl["ov_prot"].text = "PROTECTIVE: UNKNOWN (no valid data source)" if not _src_known else ("PROTECTIVE: STOPPED" if prot_stop else ("PROCESS FAULT" if proc_fault else "PROTECTIVE: NORMAL"))
			_lbl["ov_prot"].add_theme_color_override("font_color", prot_col)
			# source card with live dot
			var src_lab := str(si["label"])
			var src_col: Color
			if src_lab == ProductionAdapter.SRC_FIXTURE:
				src_col = WARN
			elif src_lab == ProductionAdapter.SRC_LIVE:
				src_col = GOOD
			else:
				src_col = BAD
			_ov_src_dot_sb.bg_color = src_col
			_lbl["ov_src"].text = "SOURCE: " + src_lab
			_lbl["ov_src"].add_theme_color_override("font_color", src_col)
			# Dispatch (4-zone pipeline-3) summary — same C trace the Dispatch page shows
			if _dispatch != null and is_instance_valid(_dispatch) and _dispatch.has_method("four_arm_mode") and _dispatch.four_arm_mode() != "FIXTURE":
				var twin_s: Dictionary = _dispatch.four_arm_applied()
				_lbl["ov_dispatch"].text = "4-ARM 3D TWIN: " + (str(twin_s.get("banner", "")) if not twin_s.is_empty() else "nothing applied")
			elif _dispatch_summary.is_empty():
				_lbl["ov_dispatch"].text = "DISPATCH (4Z): --"
			else:
				var ds := _dispatch_summary
				var zc: Array = ds.get("zone_cnt", [0, 0, 0, 0])
				var dstatus := "STOPPED" if bool(ds.get("stopped", false)) else ("DONE" if bool(ds.get("replay_done", false)) else "running")
				_lbl["ov_dispatch"].text = "DISPATCH (4Z): %d done · R/B/G/Y %d/%d/%d/%d · MAN %d REJ %d · %s (FIXTURE / REPLAY)" % [
					int(ds.get("completed", 0)), int(zc[0]), int(zc[1]), int(zc[2]), int(zc[3]),
					int(ds.get("manual", 0)), int(ds.get("reject", 0)), dstatus]
			# four-arm view: each value from its own direct source field (never derived)
			var safety_txt := "UNKNOWN"
			if _src_known:
				safety_txt = "STOPPED" if prot_stop else ("PROCESS FAULT" if proc_fault else "NORMAL")
				if src_lab == ProductionAdapter.SRC_FIXTURE:
					safety_txt += " (FIXTURE)"
				elif src_lab == ProductionAdapter.SRC_LIVE and not _last_live_snap.is_empty():
					safety_txt = str(_last_live_snap.get("protective_state", "UNKNOWN"))   # direct bridge field
			var disp_for_view: Dictionary = _dispatch_summary if src_lab == ProductionAdapter.SRC_FIXTURE else {}
			_ov4.set_model(OverviewFourArm.build_model(src_lab, _last_live_snap if mode == "LIVE" else {}, disp_for_view, safety_txt))
			_refresh_evidence_line()
		"sorting":
			_lbl["s_step"].text = str(h["step"])
			_lbl["s_id"].text = _na(int(h["id"])) if h["has_current"] else "--"
			_lbl["s_color"].text = str(h["color"]) if h["has_current"] else "--"
			_lbl["s_weight"].text = str(h["weight_txt"]) if h["has_current"] else "--"
			_lbl["s_dims"].text = str(h["dims_txt"]) if h["has_current"] else "--"
			_lbl["s_class"].text = str(h["classification"]) if h["has_current"] else "--"
			_lbl["s_dest"].text = str(h["destination"]) if h["has_current"] else "--"
			_lbl["s_station"].text = str(h["station"]) if h["has_current"] else "--"
			_lbl["s_cnt"].text = "%s / %s / %s / %s / %s" % [_na(int(h["cnt_A"])), _na(int(h["cnt_B"])), _na(int(h["cnt_C"])), _na(int(h["cnt_manual"])), _na(int(h["cnt_reject"]))]
			_lbl["s_cyc"].text = _na(int(h["completed_cycles"]))
			_lbl["s_na"].text = ", ".join(PackedStringArray(state.get("fields_not_provided", [])))
		"plc":
			var snap := _last_live_snap
			var live_ok := mode == "LIVE" and not snap.is_empty()
			_lbl["p_plc"].text = str(snap.get("plc_state", "UNAVAILABLE")) if live_ok else "NOT_AVAILABLE (LIVE mode only)"
			var fm := int(snap.get("plc_fault_mask", -1)) if live_ok else -1
			_lbl["p_mask"].text = ("none" if fm == 0 else ",".join(PackedStringArray(BridgeSnapshot.plc_fault_names(fm)))) if fm >= 0 else ProductionAdapter.NA
			_lbl["p_prot"].text = str(snap.get("protective_state", ProductionAdapter.NA)) if live_ok else ProductionAdapter.NA
			_lbl["p_act"].text = str(snap.get("actuator_result", ProductionAdapter.NA)) if live_ok else ProductionAdapter.NA
			_lbl["p_pend"].text = str(snap.get("pending_cmd", ProductionAdapter.NA)) if live_ok else ProductionAdapter.NA
			_lbl["p_step"].text = "%s  [%s]" % [str(h["step"]), str(si["label"])]
			var pipe: Dictionary = {}
			if live_ok and snap.get("pipeline3", null) is Dictionary:
				pipe = snap["pipeline3"]
			if pipe.is_empty():
				_lbl["p_pipe"].text = "NOT_AVAILABLE (LIVE mode only)"
			else:
				_lbl["p_pipe"].text = "%s — %s" % [str(pipe.get("status", "UNKNOWN")), str(pipe.get("reason", ""))]
			var stp := int(state.get("step", -1))
			_lbl["p_i1"].text = _yn(stp >= 1 and stp <= 3)
			_lbl["p_i2"].text = _yn(stp == 4 or stp == 5)
			_lbl["p_i3"].text = _yn(stp >= 10 and stp <= 13)
			_lbl["p_i4"].text = _yn(not bool(state.get("protective_stop", false)) and not bool(si["frozen"]) and stp >= 0)
		"iot":
			# Adapter layer: provenance explicit, health observation unchanged.
			# No adapted value can change safety/PLC state (view-model only).
			var raw_devs := health.evaluate(Time.get_ticks_msec())
			var adapted := DeviceAdapter.adapt_all(raw_devs, str(si["label"]))
			for a in adapted:
				var did := str(a["id"])
				if not _iot_cards.has(did):
					continue
				var card_data: Dictionary = _iot_cards[did]
				var hstate := str(a["health_state"])
				var dcol: Color
				match hstate:
					DeviceHealth.STATE_ONLINE:
						dcol = GOOD
					DeviceHealth.STATE_STALE:
						dcol = WARN
					DeviceHealth.STATE_DISCONNECTED:
						dcol = BAD
					_:
						dcol = MUTED
				(card_data["dot_sb"] as StyleBoxFlat).bg_color = dcol
				(card_data["state"] as Label).text = str(a["health"])
				(card_data["state"] as Label).add_theme_color_override("font_color", dcol)
				(card_data["detail"] as Label).text = "%s  |  %s" % [str(a["reason"]), str(a["connection"])]
				var age_txt := "n/a" if int(a["age_ms"]) < 0 else _fmt_age(int(a["age_ms"]))
				(card_data["meta"] as Label).text = "source: %s  |  provenance: %s  |  age: %s  |  quality: %s" % [
					str(a["source"]), str(a["provenance"]), age_txt, str(a["data_quality"])]
		"production":
			_txt["pkgs"].text = _pkg_text()
		"pipeline":
			_refresh_pipeline(si)
		"analytics":
			(_txt["stats"] as RichTextLabel).text = _stats_text()
			var sm := detector.summary()
			(_txt["anom"] as RichTextLabel).text = "Diagnostics baseline (LIVE bridge intervals only; source: %s)\nphase=%s  samples=%d/%d  interval mean=%.1f ms std=%.1f ms\nactive findings: %s\nmethod: %s" % [
				"LIVE_QNX_TELEMETRY" if _ever_live else "none yet", sm["phase"], sm["samples"], sm["warmup_n"],
				sm["interval_mean_ms"], sm["interval_std_ms"], str(sm["active"]), sm["method"]]
		"ai":
			_txt["ai"].text = _ai_text(si)
		"evidence", "scenarios", "library":
			pass   # these pages refresh themselves on entry
		"events":
			_txt["events"].text = "\n".join(PackedStringArray(_events))

## Live 4-Zone Pipeline page refresh.  Shows ONLY direct terminal counters from
## the verdict QNX pipeline-3 block (schema pipeline-3-live).  YELLOW is read
## from its own direct source field — never by subtraction.  No fixture data is
## ever shown as LIVE, and no silent fallback happens on disconnect.
func _refresh_pipeline(si: Dictionary) -> void:
	var lab := str(si["label"])
	var mode_label := "FIXTURE PLAYBACK" if mode == "FIXTURE" else "LIVE · QNX SIMULATION"
	var pipe: Dictionary = {}
	var snap := _last_live_snap
	var live_ok := mode == "LIVE" and not snap.is_empty() and snap.get("pipeline3", null) is Dictionary
	if live_ok:
		var p3: Dictionary = snap.get("pipeline3", {})
		if str(p3.get("status", "")) == BridgeSnapshot.PIPE_LIVE and bool(p3.get("available", false)):
			pipe = p3
	_lbl["plp_mode"].text = "MODE: %s  |  source: %s" % [mode_label, lab]
	if mode == "FIXTURE":
		_lbl["plp_detail"].text = "FIXTURE playback of the offline C-model trace — NOT live QNX. No pipeline data exposed."
	elif not live_ok or pipe.is_empty():
		_lbl["plp_detail"].text = "LIVE QNX pipeline data NOT_AVAILABLE / STALE — no direct terminal counters to show."
	else:
		_lbl["plp_detail"].text = "Direct terminal counters from QNX cell snapshot (source=QNX_SIMULATED, schema pipeline-3-live)."
	var zones: Dictionary = pipe.get("zones", {}) if not pipe.is_empty() else {}
	var pkg: int = int(snap.get("package_id", -1)) if live_ok else -1
	var pkg_color: String = str(snap.get("package_color", "")) if live_ok else ""
	var pkg_dest: String = str(snap.get("package_destination", "")) if live_ok else ""
	for z in ["RED", "BLUE", "GREEN", "YELLOW"]:
		var key: String = "plp_" + str(z).to_lower()
		var cnt: int = -1
		if zones.has(z) and zones[z] is int:
			cnt = zones[z]
		_lbl[key + "_cnt"].text = "terminal counter: " + (_na(cnt) if cnt >= 0 else "NOT EXPOSED")
		if cnt >= 0:
			_lbl[key + "_upd"].text = "last update: %s" % _fmt_age(int(snap.get("timestamp", -1)) if live_ok else -1)
		else:
			_lbl[key + "_upd"].text = "last update: --"
		if live_ok and cnt >= 0:
			_lbl[key + "_pkg"].text = "package: id=%s color=%s dest=%s" % [_na(pkg), pkg_color if not pkg_color.is_empty() else "NOT EXPOSED", pkg_dest if not pkg_dest.is_empty() else "NOT EXPOSED"]
		else:
			_lbl[key + "_pkg"].text = "package: --"
	# only fill the flow line with a live/available indicator
	if live_ok and not pipe.is_empty():
		_lbl["plp_flow"].text = "INFEED → DWS → T-DIVERTER → RED | BLUE | GREEN | YELLOW zones   (LIVE QNX)"
	else:
		_lbl["plp_flow"].text = "INFEED → DWS → T-DIVERTER → RED | BLUE | GREEN | YELLOW zones"

func _yn(b: bool) -> String:
	return "ACTIVE (derived)" if b else "inactive (derived)"

func _pkg_text() -> String:
	var lines: Array = ["id | color | weight | destination | result", "-----"]
	for pid in _pkg_order:
		var r: Dictionary = _pkgs[pid]
		var c := int(r["color"])
		var d := int(r["dest"])
		lines.append("%d | %s | %s | %s | %s%s" % [pid,
			SortingAdapter.COLOR_NAMES[c] if c >= 0 else ProductionAdapter.NA,
			("%d g" % int(r["weight"])) if int(r["weight"]) >= 0 else ProductionAdapter.NA,
			SortingAdapter.DEST_NAMES[d] if d >= 0 else ProductionAdapter.NA,
			r["result"], "  (interrupted by protective stop)" if r["interrupted"] else ""])
	lines.append("")
	lines.append("Counters (source %s): A=%s B=%s C=%s MANUAL=%s REJECT=%s | REJECT is not routed by the current C recipe." % [
		state.get("source", "?"), _na(int(state["cnt"]["A"])), _na(int(state["cnt"]["B"])), _na(int(state["cnt"]["C"])),
		_na(int(state["cnt"]["manual"])), _na(int(state["cnt"]["reject"]))])
	return "\n".join(PackedStringArray(lines))

func _stats_text() -> String:
	var s := stats.summary(Time.get_ticks_msec())
	var w: Dictionary = s["weight"]
	var c: Dictionary = s["cycle_time"]
	return "source: %s\nmethod: %s\n\nweight  n=%d mean=%.1f g std=%.1f g last=%s z=%.2f phase=%s flag=%s\ncycle   n=%d mean=%.0f ms std=%.0f ms last=%s\nthroughput (last 60 s): %d packages\ndata quality: %d states, %d with NOT_AVAILABLE core fields\n\nnote: weights are class-fixed constants in the C demo recipe; cycle timing here is wall-clock of this cockpit session." % [
		s["source"], s["method"], w["n"], w["mean_g"], w["std_g"], _na(int(w["last_g"])), w["z_last"], w["phase"], str(w["flag"]),
		c["n"], c["mean_ms"], c["std_ms"], _na(int(c["last_ms"])), s["throughput_per_min"], s["data_quality"]["states"], s["data_quality"]["not_available"]]

var bundle_advisory_feed: Dictionary = {}
var hv_topo_box: VBoxContainer = null
var hv_run_dir := ""
var hv_run_id := ""
var hv_run_sum: Dictionary = {}

## Called (group "cockpit_shell") by the Evidence Explorer whenever the selected bundle changes.
func set_selected_run(run_dir: String, run_id: String, summary: Dictionary) -> void:
	hv_run_dir = run_dir
	hv_run_id = run_id
	hv_run_sum = summary
	# Recorded advisories of the selected bundle (strictly validated; same association rule as the Hypervisor view).
	bundle_advisory_feed = {}
	if not run_dir.is_empty():
		var raw := EvidenceIndex.load_raw_events(run_dir)
		bundle_advisory_feed = AdvisoryFeed.from_events(raw["events"], run_id)
	_fill_hv_topology()

func _fill_hv_topology() -> void:
	if hv_topo_box == null:
		return
	for c in hv_topo_box.get_children():
		c.queue_free()
	var topo := HvStatus.topology_for_run(hv_run_dir, hv_run_id, hv_run_sum) if not hv_run_dir.is_empty() else HvStatus.topology([])
	if not bool(topo.get("available", false)):
		_label(hv_topo_box, "DEPLOYMENT MODEL: " + str(topo.get("reason", "UNAVAILABLE")), 11, WARN)
		return
	var b: Dictionary = topo.get("bundle", {})
	var src_txt := "no evidence bundle selected — configured model only"
	if not hv_run_dir.is_empty():
		src_txt = "bundle %s · tier claim %s%s · %d HV observation(s)" % [hv_run_id, str(b.get("tier_claim", "?")), " · SYNTHETIC" if bool(b.get("synthetic", false)) else "", int(b.get("hv_events", 0))]
	_label(hv_topo_box, "DEPLOYMENT MODEL (configured) — stage " + str(topo["stage"]) + " (architecture only) · evidence: " + src_txt, 12, ACCENT).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	if not hv_run_dir.is_empty():
		var notes: Array = ["recorded evidence: freshness NOT ASSESSABLE (no shared clock with now); nothing here is LIVE"]
		if str(b.get("events_state", "OK")) != "OK":
			notes.append("events.jsonl MISSING — nothing observed")
		if int(b.get("malformed", 0)) > 0:
			notes.append("%d malformed event line(s) ignored" % int(b["malformed"]))
		if int(b.get("mismatched_run", 0)) > 0:
			notes.append("%d event(s) carry a DIFFERENT run_id and were IGNORED" % int(b["mismatched_run"]))
		if bool(b.get("incomplete", false)):
			notes.append("collection INCOMPLETE — unobserved layers are UNKNOWN, not healthy")
		if int(b.get("unmapped", 0)) > 0:
			notes.append("%d observation(s) name a VM that is not in the deployment model (ignored)" % int(b["unmapped"]))
		if int(b.get("identity_mismatch", 0)) > 0:
			notes.append("%d config/image hash MISMATCH(es) vs the model" % int(b["identity_mismatch"]))
		if int(b.get("non_hypervisor_guest_events", 0)) > 0:
			notes.append("%d guest lifecycle event(s) are NOT Hypervisor-VM events (qnx-qemu/VirtualBox-style guest) and are not mapped to any VM" % int(b["non_hypervisor_guest_events"]))
		if int(b.get("synthetic_observations", 0)) > 0:
			notes.append("%d observation(s) are SYNTHETIC (fixture) — not evidence of any Hypervisor" % int(b["synthetic_observations"]))
		if int(b.get("run_ref_mismatch", 0)) > 0:
			notes.append("%d observation(s) reference a DIFFERENT guest session than this bundle" % int(b["run_ref_mismatch"]))
		if int(b.get("observations_without_clock", 0)) > 0:
			notes.append("%d guest observation(s) have no timestamp (missing, not estimated)" % int(b["observations_without_clock"]))
		if int(b.get("hv_events", 0)) > 0:
			notes.append("observation origin: %s" % str(b.get("origins", "?")))
		if int(b.get("hv_events", 0)) == 0:
			notes.append("no HV_* observations: stage stays H0, every Hypervisor layer is UNKNOWN")
		_label(hv_topo_box, "  ·  ".join(PackedStringArray(notes)), 11, WARN).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_label(hv_topo_box, "hypervisor host layer: " + str(topo["host"]["state"]) + "  [" + str(topo["host"]["basis"]) + "]", 11, MUTED)
	for vm in topo["vms"]:
		var role_txt := str(vm["role"]) + ("  — holds protective authority (safe_state_manager)" if vm["protective_authority"] else "  — observer only, no protective authority")
		_label(hv_topo_box, str(vm["id"]) + (" (disabled)" if not vm["enabled"] else "") + ": " + role_txt, 12, TEXT).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		_label(hv_topo_box, "    guest OS (configured): " + str(vm["guest_os"]), 11, MUTED)
		_label(hv_topo_box, "    VM layer: " + str(vm["vm"]["state"]) + " | guest OS layer: " + str(vm["guest_os_layer"]["state"]), 11, MUTED)
		_label(hv_topo_box, "    process layer: " + str(vm["process"]["state"]) + (" — " + str(vm["process"]["basis"]) if str(vm["process"]["state"]).begins_with("OBSERVED") else ""), 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		_label(hv_topo_box, "    identity: " + str(vm["identity"]), 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_label(hv_topo_box, str(topo["clock_note"]), 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_label(hv_topo_box, "Read-only view: the Cockpit and Observer guest have no control path to the safety guest. Host, VM, guest OS and process layers are separate; none implies another.", 11, MUTED).autowrap_mode = TextServer.AUTOWRAP_WORD_SMART

var tel_recorder: TelemetryRecorder = null

var capture_path := ""

func set_capture_path(p: String) -> void:
	capture_path = p

func _capture_status_text() -> String:
	if tel_recorder == null:
		return "TELEMETRY CAPTURE: no recorder"
	var st := "not yet written"
	if tel_recorder.last_export_error != 0:
		st = "LAST EXPORT FAILED (error %d) — collection state NOT persisted" % tel_recorder.last_export_error
	elif tel_recorder.last_export_ok:
		st = "last export %s (%d export(s))" % ["FINALIZED" if tel_recorder.last_export_finalized else "autosave, NOT finalized (incomplete until a clean shutdown)", tel_recorder.export_count]
	var ls := tel_recorder.link_summary()
	var bo := tel_recorder.latest_bridge_observer()
	var obs_txt := "bridge observer health: NOT REPORTED (older bridge build or no receipt yet)"
	if not bo.is_empty():
		obs_txt = "bridge observer health (reported by the bridge itself, not verified): clients active %s · accepted %s · dropped %s · snapshots skipped %s · partial sends %s" % [str(bo.get("clients_active", "?")), str(bo.get("clients_total", "?")), str(bo.get("clients_dropped", "?")), str(bo.get("snapshots_skipped", "?")), str(bo.get("partial_sends", "?"))]
	var link_txt := "link (counted by this Cockpit): last state %s · disconnects %d · reconnects %d · link sessions %d" % [str(ls["last_state"]), int(ls["disconnects"]), int(ls["reconnects"]), int(ls["link_sessions"])]
	return obs_txt + "\n" + link_txt + "\n" + "TELEMETRY CAPTURE → %s\n  %d record(s) held · %d dropped by the bounded buffer · %d unparsable line(s) · %s · source label %s\n  import: python tool/pulseguard.py bundle <results_dir> --telemetry-capture <file>" % [
		capture_path if not capture_path.is_empty() else "(path not set)", tel_recorder.records.size(), tel_recorder.dropped, tel_recorder.rejected_lines, st, tel_recorder.source_label]

func set_telemetry_recorder(r: TelemetryRecorder) -> void:
	tel_recorder = r

func _ai_text(si: Dictionary) -> String:
	var ctx := {"state": state, "source_label": si["label"], "age_ms": si["age_ms"], "now_ms": Time.get_ticks_msec(), "stats": stats.summary(Time.get_ticks_msec())}
	var out: Array = []
	var findings: Array = ProviderAdapter.evaluate_advisory(ctx)
	if tel_recorder != null:
		findings = findings + TelemetryAdvisor.evaluate(tel_recorder.snapshot(), Time.get_ticks_usec() * 1000, {"dropped": tel_recorder.dropped})
	for f in findings:
		var kind := "[%s · confidence %s · NOT VERIFIED · authority NONE] " % [str(f.get("kind", "OBSERVATION")), str(f.get("confidence", "n/a"))] if f.has("kind") else ""
		out.append(kind + "[%s] %s\n  evidence: %s\n  source: %s  t=%d ms\n  uncertainty: %s\n  inspect: %s\n" % [f["severity"], f["title"],
			"; ".join(PackedStringArray(f["evidence"])), f["source"], int(f["timestamp_ms"]), f["uncertainty"], " | ".join(PackedStringArray(f["inspect"]))])
	out.append("\n" + _capture_status_text())
	if not hv_run_dir.is_empty():
		out.append("\n" + AdvisoryFeed.text(bundle_advisory_feed, hv_run_id))
	return "\n".join(PackedStringArray(out))

func _make_job_draft() -> void:
	var r := OpsAdvisor.draft_job({"recipe_id": "DEMO-ILLUSTRATIVE-1", "package_count": 12, "routes": ["STATION_A", "STATION_B", "STATION_C", "MANUAL_INSPECTION"]})
	_job_out.text = ("VALID DRAFT — NOT SUBMITTED (no submission interface: %s)\n" % OpsAdvisor.SUBMISSION_INTERFACE if r["valid"] else "INVALID: " + str(r["errors"]) + "\n") + str(r["json_text"])
