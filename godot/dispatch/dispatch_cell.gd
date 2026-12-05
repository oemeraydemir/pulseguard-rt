extends Control
## PulseGuard RT — Dispatch Cell view (4-zone autonomous storage cell).
## ============================================================================
## REAL 3D FACTORY CELL. This page renders a perspective, lit 3D production
## cell inside a SubViewport: infeed belt -> DWS weighing portal -> PLC sorter
## -> per-zone buffer lane -> articulated robot -> AMR vehicle -> storage zone.
## All objects are physical 3D meshes (no flat schematic).
##
## DATA HONESTY (unchanged):
##  - FIXTURE playback of the AUTHORITATIVE 4-zone C model trace
##    (src/sorting_pipeline.h -> tool/trace_gen_pipeline.c ->
##    godot/fixtures/pipeline_fixture.jsonl, schema "pipeline-3").
##    Package id/colour/destination, robot ownership and AMR state come straight
##    from that trace. Godot owns no independent production logic.
##  - There is NO live robot/position telemetry. All robot/AMR/package motion
##    is SIMULATED / DERIVED FROM PROCESS STATE (trace stages), never real
##    actuators. AMR vehicles are FIXTURE/SIMULATED (no live interface).
##  - Fixture and live bridge data are never mixed.
##  - No socket writes, no RESET/RESUME, no robot/vehicle commands. Read-only.
##  - Protective stop freezes everything; identity/logical position, robot
##    ownership and AMR cargo are preserved. No operator-approval interface
##    exists -> RECOVERY_REQUIRED banner.

signal state_updated(summary: Dictionary)
## Emitted after a four-arm twin state was applied (NOT after a fixture row).  Payload = the applied canonical state.
signal twin_state_applied(state: Dictionary)

## ---- FOUR-ARM TWIN MODE ----------------------------------------------------------------------------------------------
## The cell can render the canonical four-arm state (FourArmTwinState) instead of the offline fixture.  Modes (never mixed):
##   FIXTURE offline C-trace playback (labelled FIXTURE) | LIVE last live four-arm state (SIMULATED plant)
##   REPLAY a recorded pgrt frame; while replay is locked LIVE states are REFUSED (replay replaces live explicitly) | NONE nothing applied
## The scene keeps NO arm state of its own: `_fa_state` is the last applied dictionary = the readback of what is drawn.
## Poses are STATE-BASED (from the step name) and applied instantly: the movement between two observed states was not observed.
## Arm position/joint angles/velocity are not in the plant model and are never invented.  Lane/cargo cartons are anonymous (depth only).
## Arms without values (missing/invalid/unsupported/not established) get a veil and a NO-DATA label, never idle/stopped/healthy.

const FI_PATH := "res://fixtures/pipeline_fixture.jsonl"
const NZ := 4
const ZONE_CAP := 8
const AMR_CAP := 6
const MANUAL_CAP := 10
const REJECT_CAP := 10

const COLORS := {
	"GREEN": Color(0.25, 0.80, 0.35),
	"BLUE": Color(0.25, 0.45, 0.92),
	"RED": Color(0.92, 0.26, 0.26),
	"YELLOW": Color(0.95, 0.80, 0.20),
}
const ZONE_NAME := ["ZONE_R", "ZONE_B", "ZONE_G", "ZONE_Y"]
const ZONE_CANON := ["RED", "BLUE", "GREEN", "YELLOW"]

const AMR_STATE_LABEL := {
	"NOT_PRESENT": "NOT PRESENT",
	"DOCKING": "DOCKING",
	"DOCKED": "DOCKED",
	"LOADING": "LOADING",
	"READY_TO_DEPART": "READY TO DEPART",
	"DELIVERING": "DELIVERING",
	"RETURNING": "RETURNING",
}
const STAGE_LABEL := {
	"BELT": "INFEED / BELT",
	"DWS": "DWS (measure)",
	"LANE": "ZONE BUFFER LANE",
	"HAND": "ROBOT GRIPPER",
	"CARGO": "AMR CARGO",
	"MANUAL": "MANUAL INSPECTION HOLD",
}

# ---- 3D world geometry (metres) --------------------------------------------
const BELT_TOP := 0.80
# Main PLC conveyor runs VERTICAL along Z at x=MAIN_X (the stem of the T).
# Each robot is served by its own short branch conveyor that joins the main
# line at a right angle (T shape): main line (stem) -> branch -> lane -> robot.
const MAIN_X := 0.0
# Layout v3: main PLC line runs VERTICAL along Z at x=MAIN_X (T stem).
# Feed enters at the +Z end (MAIN_Z1) and flows downward; the DWS scale sits
# right at the entry, then the sorter classification section, then the four
# T-branches. Zone centres are widely spaced (3.2m) so the robot arms have
# real clearance, and the storage racks are pulled well to the right so there
# is a clear aisle between each AMR and its rack.
const MAIN_Z0 := -6.0
const DWS_Z := 5.4
const FEED_BELT_LENGTH_M := 2.0
const BELT_X_MM_MAX := 2000.0
const MAIN_Z1 := DWS_Z + FEED_BELT_LENGTH_M
const SORTER_Z := 4.9             # diverter/classification after the scale
const PKG := 0.34                 # carton cube
const LANE_TOP := 0.66
const LANE_SLOT_STEP_X := 0.56
const LANE_SLOT_STEP_Z := 0.54
const LANE_SLOT_X_BACK := 0.84
const AMR_DECK_TOP := 0.55
const CARGO_SLOT_X_STEP := 0.50
const CARGO_LAYER_STEP := 0.48
const REJECT_BASE_TOP := 0.18
const MANUAL_TABLE_TOP := 0.83
const MANUAL_SLOT_STEP_X := 0.48
const MANUAL_SLOT_STEP_Z := 0.50
const ZONE_Z := [-4.8, -1.6, 1.6, 4.8]
const LANE_XYZ := [Vector3(1.8, 0, -4.8), Vector3(1.8, 0, -1.6),
	Vector3(1.8, 0, 1.6), Vector3(1.8, 0, 4.8)]
const ROBOT_XYZ := [Vector3(3.0, 0, -4.8), Vector3(3.0, 0, -1.6),
	Vector3(3.0, 0, 1.6), Vector3(3.0, 0, 4.8)]
const AMR_XYZ := [Vector3(4.4, 0, -4.8), Vector3(4.4, 0, -1.6),
	Vector3(4.4, 0, 1.6), Vector3(4.4, 0, 4.8)]
const STORE_XYZ := [Vector3(9.0, 0, -4.8), Vector3(9.0, 0, -1.6),
	Vector3(9.0, 0, 1.6), Vector3(9.0, 0, 4.8)]
const REJ_XYZ := Vector3(-4.4, 0, 5.4)
const AMR_LINE_X := 4.4          # yellow route line position (AMR aisle)

# robot kinematics (robot origin at base on floor)
const H0 := 1.05
const L1 := 1.60
const L2 := 1.30
const TOOL_LEN := 0.72
const PICK_R := 1.15                 # lane is at robot local -X
const PLACE_R := 1.40                # AMR dock at robot local +X
const GRAB_Y := 0.90                 # package centre height when grabbed at lane
const DOCK_Y := 1.00                 # package centre height when placed on AMR platform

# Camera presets are framed so the WHOLE line fits in OVERVIEW without the
# cell becoming tiny, and so DWS/transfer/AMR close-ups show the machine and
# its package without the vehicle/rack occluding the robot (or titles clipped).
const VIEWS := {
	"OVERVIEW": {"az": 38.0, "el": 34.0, "dist": 25.5, "tgt": Vector3(2.0, 0.55, 0.0)},
	"OVERVIEW_WIDE": {"az": 38.0, "el": 36.0, "dist": 17.5, "tgt": Vector3(2.6, 0.4, 0.2)},   # compact Cockpit page-1 framing
	"DWS": {"az": -30.0, "el": 13.0, "dist": 4.2, "tgt": Vector3(0.0, 1.35, 5.15)},
	"TRANSFER": {"az": -50.0, "el": 13.0, "dist": 4.2, "tgt": Vector3(3.1, 1.45, -1.6)},
	"AMR": {"az": 0.0, "el": 18.0, "dist": 8.5, "tgt": Vector3(6.8, 0.9, -1.6)},
	"FLEET": {"az": 40.0, "el": 35.0, "dist": 21.0, "tgt": Vector3(6.7, 0.8, 0.0)},
	"REJECT": {"az": 26.0, "el": 27.0, "dist": 6.8, "tgt": Vector3(-3.2, 0.8, 5.4)},
	"SORTER": {"az": 22.0, "el": 43.0, "dist": 13.2, "tgt": Vector3(0.9, 0.75, 0.0)},
	"INFEED": {"az": 24.0, "el": 18.0, "dist": 6.5, "tgt": Vector3(0.0, 0.9, 5.4)},
	"PLC": {"az": 78.0, "el": 10.0, "dist": 4.6, "tgt": Vector3(-2.3, 1.15, -0.8)},
	"MANUAL": {"az": -96.0, "el": 22.0, "dist": 5.2, "tgt": Vector3(-2.2, 0.95, 3.6)},
	"SAFETY": {"az": 58.0, "el": 20.0, "dist": 9.5, "tgt": Vector3(-0.8, 1.0, -1.8)},
	"ZONE_RED": {"az": 28.0, "el": 24.0, "dist": 10.2, "tgt": Vector3(5.5, 1.1, -4.8)},
	"ZONE_BLUE": {"az": 28.0, "el": 24.0, "dist": 10.2, "tgt": Vector3(5.5, 1.1, -1.6)},
	"ZONE_GREEN": {"az": 28.0, "el": 24.0, "dist": 10.2, "tgt": Vector3(5.5, 1.1, 1.6)},
	"ZONE_YELLOW": {"az": 28.0, "el": 24.0, "dist": 10.2, "tgt": Vector3(5.5, 1.1, 4.8)},
	"RECYCLING": {"az": 74.0, "el": 30.0, "dist": 15.5, "tgt": Vector3(5.2, 0.5, 0.4)},
}

var _disp3d: SubViewport
var _world: Node3D
var _cam: Camera3D
var _is_headless := false
var _conveyor_rollers: Array[MeshInstance3D] = []

# robots
var _robots: Array = []              # each: {root,turret,shoulder,elbow,wrist,fL,fR,held}
# AMRs
var _amrs: Array = []
var _amr_body: Array = []          # body mesh per AMR (zone-coloured)
# zones
var _stores: Array = []
var _dws_beam: MeshInstance3D
var _dws_label: Label3D
var _plc_screen: Label3D
var _siren_lamp: MeshInstance3D
var _reject_buffer: Node3D
var _reject_label: Label3D
var _manual_buffer: Node3D
var _manual_label: Label3D
var _anim_t := 0.0
var _sidebar: Control   # right-hand status panels (hidden in compact/overview embedding)
var _bin_labels: Array[Label3D] = []   # proposed recycling-bin tags (shown only in relevant views)
const BIN_LABEL_VIEWS := ["OVERVIEW", "OVERVIEW_WIDE", "FLEET", "RECYCLING", "ZONE_RED", "ZONE_BLUE", "ZONE_GREEN", "ZONE_YELLOW"]

var _pkg_nodes := {}                 # id -> Node3D (carton root)
var _pkg_sizes := {}                 # id -> Vector3 (metres: width, height, length)
var _pkg_meta := {}                  # id -> {zone,loc,color}
var _pkg_mats := {}

# UI references
var _src: Label
var _prot: Label
var _recov: Label
var _ctx: Label
var _dws_step: Label
var _cnt: Label
var _pk_tx: RichTextLabel
var _fleet_tx: RichTextLabel
var _ai: RichTextLabel
var _iot: RichTextLabel

# Cockpit integration context. The Dispatch page is a FIXTURE-only observer of
# the authoritative pipeline-3 C trace; the live bridge (schema v1.1) carries
# only the legacy serial sorting block and has NO pipeline-3 data, so this page
# never shows bridge values as its own state. When the cockpit runs in LIVE
# mode the trace is still shown, explicitly labelled as FIXTURE (not live).
var _cockpit_mode := "FIXTURE"
var _cockpit_protective := "UNKNOWN"

## Called by the Cockpit shell when the cockpit data mode / protective state
## changes. Context only — never alters the fixture playback or cell state.
## Compact mode: used when the Cockpit embeds this cell as its page-1 Overview.
## Hides the right-hand panel; all behaviour/data are unchanged (read-only observer).
func set_compact(on: bool) -> void:
	if _sidebar != null:
		_sidebar.visible = not on
	if _cam != null and VIEWS.has("OVERVIEW_WIDE"):
		_set_view("OVERVIEW_WIDE" if on else "OVERVIEW", true)

func set_cockpit_context(mode: String, protective_state: String = "UNKNOWN") -> void:
	_cockpit_mode = mode
	_cockpit_protective = protective_state
	if _ctx != null:
		if mode == "LIVE":
			_ctx.text = ("Cockpit mode: LIVE (legacy serial model) — pipeline-3 has NO live bridge "
				+ "block; live pipeline data: NOT_AVAILABLE. This page keeps showing the C-trace "
				+ "FIXTURE, clearly labelled, never mixed with live values. Protective (live): "
				+ protective_state)
			_ctx.add_theme_color_override("font_color", Color(0.98, 0.72, 0.22))
		else:
			_ctx.text = "Cockpit mode: FIXTURE — Dispatch trace and cockpit trace are both offline C-model runs."
			_ctx.add_theme_color_override("font_color", Color(0.58, 0.63, 0.70))

## Compact summary of the current trace row for the Cockpit Overview. Pure
## read-back of the applied fixture row — no derived or invented values.
func summary() -> Dictionary:
	var zones: Dictionary = _row.get("zones", {})
	var in_flight := 0
	var on_belt := 0
	for pk in _row.get("packages", []):
		in_flight += 1
		if str(pk.get("loc", "")) in ["BELT", "DWS"]:
			on_belt += 1
	return {
		"source": "FIXTURE", "schema": str(_row.get("schema", "")),
		"t_ms": int(_row.get("t_ms", 0)), "row": _idx, "rows_total": rows.size(),
		"stopped": _stopped, "completed": _completed,
		"manual": int(_row.get("manual", 0)), "reject": int(_row.get("reject", 0)),
		"quality_reject": int(_row.get("quality_reject", 0)),
		"id_quarantine": int(_row.get("id_quarantine", 0)),
		"inspection_hold": int(_row.get("inspection_hold", 0)),
		"sensor_fault": int(_row.get("sensor_fault", 0)),
		"stale_data": int(_row.get("stale_data", 0)),
		"interrupted": int(_row.get("interrupted", 0)),
		"dws_step": str(_row.get("dws_step", "IDLE")),
		"in_flight": in_flight, "on_main_line": on_belt,
		"zone_cnt": zones.get("cnt", [0, 0, 0, 0]),
		"amr": zones.get("amr", []), "rstep": zones.get("rstep", []),
		"packages": _row.get("packages", []).duplicate(true),
		"replay_done": _replay_done,
	}

var rows: Array = []
var _idx := 0
var _clock_ms := 0.0
var _row := {}
var _completed := 0
var _stopped := false
var _replay_done := false
var autoplay := true

# joint interpolation
var _joints := {"yaw": 30.0, "shoulder": 40.0, "elbow": 80.0, "wrist": 60.0, "grip": 0.55}
var _jtarget := _joints.duplicate()
var _arm_move := {}

# ---------------------------------------------------------------------------
# Lifecycle
# ---------------------------------------------------------------------------

func _ready() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	_is_headless = DisplayServer.get_name() == "headless"
	_build_ui()
	_build_3d()
	_load_fixture()
	if rows.is_empty():
		_pk_tx.text = "FIXTURE load failed: %s" % FI_PATH
		return
	apply_row(rows[0])

func _process(dt: float) -> void:
	_anim_t += dt
	_strobe_siren()
	_tick_conveyors(dt)
	_tick_arms(dt)
	if not autoplay or rows.is_empty() or _replay_done:
		return
	_clock_ms += dt * 1000.0
	var advanced := false
	while _idx + 1 < rows.size() and float(rows[_idx + 1]["t_ms"]) <= _clock_ms:
		_idx += 1
		advanced = true
	if advanced:
		apply_row(rows[_idx])
	if _idx + 1 >= rows.size():
		_replay_done = true
		_refresh_ui()

# ---------------------------------------------------------------------------
# UI shell (header + right-hand status panels); the 3D cell occupies the rest
# ---------------------------------------------------------------------------

func _build_ui() -> void:
	var root := VBoxContainer.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.add_theme_constant_override("separation", 4)
	add_child(root)

	var hdr := HBoxContainer.new()
	root.add_child(hdr)
	var title := Label.new()
	title.text = "DISPATCH CELL — 4-zone 3D autonomous storage cell (multi-robot · multi-AMR)"
	title.add_theme_font_size_override("font_size", 15)
	title.add_theme_color_override("font_color", Color(0.28, 0.70, 0.90))
	hdr.add_child(title)
	_src = _mk_label(hdr, "SOURCE: FIXTURE (C pipeline-3 trace · SIMULATED motion)", 12, Color(0.98, 0.78, 0.30))
	_prot = _mk_label(hdr, "PROTECTIVE: NORMAL", 12, Color(0.24, 0.82, 0.52))
	_recov = _mk_label(hdr, "", 12, Color(0.94, 0.32, 0.30))
	_ctx = _mk_label(hdr, "", 10, Color(0.58, 0.63, 0.70))

	var main := HBoxContainer.new()
	main.size_flags_vertical = Control.SIZE_EXPAND_FILL
	root.add_child(main)

	var vp := SubViewportContainer.new()
	vp.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vp.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vp.stretch = true
	vp.stretch_shrink = 1
	vp.custom_minimum_size = Vector2(860, 600)
	main.add_child(vp)
	_disp3d = SubViewport.new()
	_disp3d.size = Vector2i(320, 200) if _is_headless else Vector2i(1280, 740)
	_disp3d.render_target_update_mode = SubViewport.UPDATE_DISABLED if _is_headless else SubViewport.UPDATE_ALWAYS
	_disp3d.msaa_3d = Viewport.MSAA_DISABLED if _is_headless else Viewport.MSAA_4X
	vp.add_child(_disp3d)

	var sidebar := PanelContainer.new()
	sidebar.custom_minimum_size = Vector2(360, 0)
	var sidebar_style := StyleBoxFlat.new()
	sidebar_style.bg_color = Color(0.025, 0.040, 0.058, 0.98)
	sidebar_style.border_color = Color(0.12, 0.22, 0.31, 1.0)
	sidebar_style.set_border_width_all(1)
	sidebar_style.set_corner_radius_all(4)
	sidebar_style.content_margin_left = 12
	sidebar_style.content_margin_right = 12
	sidebar_style.content_margin_top = 10
	sidebar_style.content_margin_bottom = 10
	sidebar.add_theme_stylebox_override("panel", sidebar_style)
	main.add_child(sidebar)
	_sidebar = sidebar
	var right := VBoxContainer.new()
	right.add_theme_constant_override("separation", 8)
	sidebar.add_child(right)

	# camera buttons
	var vb := GridContainer.new()
	vb.columns = 4
	right.add_child(vb)
	for v in ["OVERVIEW", "INFEED", "DWS", "SORTER", "ZONE_RED", "ZONE_BLUE", "ZONE_GREEN",
			"ZONE_YELLOW", "TRANSFER", "AMR", "FLEET", "REJECT", "MANUAL", "PLC", "SAFETY", "RECYCLING"]:
		var b := Button.new()
		b.text = v
		b.focus_mode = Control.FOCUS_NONE
		b.pressed.connect(_set_view.bind(v))
		vb.add_child(b)

	_mk_label(right, "PACKAGES IN FLIGHT (from C-model trace)", 12, Color(0.28, 0.70, 0.90))
	_pk_tx = _mk_rt(right, 150)
	_dws_step = _mk_label(right, "DWS step: IDLE", 11, Color(0.92, 0.94, 0.96))
	_cnt = _mk_label(right, "Counters: ...", 11, Color(0.92, 0.94, 0.96))
	_mk_label(right, "ZONES / AMR FLEET (FIXTURE/SIMULATED)", 12, Color(0.98, 0.78, 0.30))
	_fleet_tx = _mk_rt(right, 190)
	_mk_label(right, "AI/ML ADVISOR (offline rule-based)", 12, Color(0.98, 0.78, 0.30))
	_ai = _mk_rt(right, 80)
	_mk_label(right, "IoT/EDGE MAINTENANCE", 12, Color(0.98, 0.78, 0.30))
	_iot = _mk_rt(right, 90)

func _mk_label(parent: Node, txt: String, size: int, col: Color) -> Label:
	var l := Label.new()
	l.text = txt
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", col)
	l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parent.add_child(l)
	return l

func _mk_rt(parent: Node, min_h: int) -> RichTextLabel:
	var r := RichTextLabel.new()
	r.bbcode_enabled = false
	r.fit_content = false
	r.scroll_active = true
	r.custom_minimum_size = Vector2(0, min_h)
	r.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r.size_flags_vertical = Control.SIZE_EXPAND_FILL
	r.add_theme_font_size_override("normal_font_size", 11)
	parent.add_child(r)
	return r

func _load_fixture() -> void:
	if not FileAccess.file_exists(FI_PATH):
		return
	var f := FileAccess.open(FI_PATH, FileAccess.READ)
	if f == null:
		return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if line.is_empty():
			continue
		var d = JSON.parse_string(line)
		if d is Dictionary and d.has("t_ms") and d.has("packages"):
			rows.append(d)
	f.close()

# ---------------------------------------------------------------------------
# 3D factory construction
# ---------------------------------------------------------------------------

func _pbr(c: Color, metallic: float, rough: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.metallic = metallic
	m.roughness = rough
	m.metallic_specular = 0.6
	return m

func _emit(c: Color, energy: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.emission_enabled = true
	m.emission = c
	m.emission_energy_multiplier = energy
	m.roughness = 0.4
	return m

func _add(parent: Node, mesh: Mesh, pos: Vector3, mat: Material, shadow: bool = true) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.position = pos
	mi.material_override = mat
	if not shadow:
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(mi)
	return mi

func _box(parent: Node, size: Vector3, pos: Vector3, mat: Material, shadow: bool = true) -> MeshInstance3D:
	var bm := BoxMesh.new()
	bm.size = size
	return _add(parent, bm, pos, mat, shadow)

func _cyl(parent: Node, r_bot: float, r_top: float, h: float, pos: Vector3, mat: Material,
		shadow: bool = true, seg: int = 24) -> MeshInstance3D:
	var cm := CylinderMesh.new()
	cm.bottom_radius = r_bot
	cm.top_radius = r_top
	cm.height = h
	cm.radial_segments = seg
	cm.rings = 1
	return _add(parent, cm, pos, mat, shadow)

func _cyl_x(parent: Node, r: float, length: float, pos: Vector3, mat: Material,
		shadow: bool = true) -> MeshInstance3D:
	var mi := _cyl(parent, r, r, length, pos, mat, shadow)
	mi.rotation_degrees = Vector3(0, 0, 90)
	return mi

func _cyl_z(parent: Node, r: float, length: float, pos: Vector3, mat: Material,
		shadow: bool = true) -> MeshInstance3D:
	var mi := _cyl(parent, r, r, length, pos, mat, shadow)
	mi.rotation_degrees = Vector3(90, 0, 0)
	return mi

func _limb(parent: Node, a: Vector3, b: Vector3, r1: float, r2: float, mat: Material,
		shadow: bool = true) -> MeshInstance3D:
	var d: Vector3 = b - a
	var cm := CylinderMesh.new()
	cm.bottom_radius = r1
	cm.top_radius = r2
	cm.height = d.length()
	cm.radial_segments = 14
	var mi := _add(parent, cm, (a + b) * 0.5, mat, shadow)
	mi.quaternion = Quaternion(Vector3.UP, d.normalized())
	return mi

func _label(parent: Node, text: String, pos: Vector3, size: int, px: float, col: Color,
		billboard: bool = true) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.font_size = size
	l.pixel_size = px
	l.modulate = col
	l.outline_size = 4
	l.outline_modulate = Color(0, 0, 0, 0.80)
	l.position = pos
	l.shaded = false
	l.double_sided = false
	if billboard:
		l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	parent.add_child(l)
	return l

func _build_3d() -> void:
	_world = Node3D.new()
	_world.name = "Factory3D"
	_disp3d.add_child(_world)
	if _is_headless:
		# Headless validation only needs the state logic to run; no heavy
		# materials/shaders, no rendering. Minimal placeholder nodes keep
		# apply_row() valid.
		_cam = Camera3D.new()
		_cam.current = true
		_world.add_child(_cam)
		for z in range(NZ):
			var rob := {}
			rob["root"] = Node3D.new(); rob["root"].position = ROBOT_XYZ[z]
			_world.add_child(rob["root"])
			rob["turret"] = Node3D.new(); rob["root"].add_child(rob["turret"])
			rob["shoulder"] = Node3D.new(); rob["turret"].add_child(rob["shoulder"])
			rob["elbow"] = Node3D.new(); rob["shoulder"].add_child(rob["elbow"])
			rob["wrist"] = Node3D.new(); rob["elbow"].add_child(rob["wrist"])
			rob["fL"] = Node3D.new(); rob["wrist"].add_child(rob["fL"])
			rob["fR"] = Node3D.new(); rob["wrist"].add_child(rob["fR"])
			rob["held"] = MeshInstance3D.new(); rob["wrist"].add_child(rob["held"])
			_robots.append(rob)
			var amr := Node3D.new(); amr.position = AMR_XYZ[z]
			_world.add_child(amr); _amrs.append(amr)
			var store := Node3D.new(); _world.add_child(store); _stores.append(store)
		_dws_beam = MeshInstance3D.new(); _world.add_child(_dws_beam)
		_plc_screen = Label3D.new(); _world.add_child(_plc_screen)
		_reject_buffer = Node3D.new(); _reject_buffer.position = REJ_XYZ; _world.add_child(_reject_buffer)
		_reject_label = Label3D.new(); _reject_buffer.add_child(_reject_label)
		_manual_buffer = Node3D.new(); _world.add_child(_manual_buffer)
		_manual_label = Label3D.new(); _manual_buffer.add_child(_manual_label)
		return

	# Night-shift lighting keeps safety markings and equipment readable against
	# a dark industrial environment without making the floor glow white.
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.018, 0.028, 0.045)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.34, 0.42, 0.55)
	env.ambient_light_energy = 0.48
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.tonemap_exposure = 0.90
	env.tonemap_white = 4.0
	env.glow_enabled = true
	env.glow_intensity = 0.08
	env.glow_strength = 0.32
	env.glow_bloom = 0.01
	env.glow_hdr_threshold = 1.4
	env.fog_enabled = false
	env.adjustment_enabled = true
	env.adjustment_contrast = 1.10
	env.adjustment_saturation = 1.04
	var we := WorldEnvironment.new()
	we.environment = env
	_world.add_child(we)

	var key := DirectionalLight3D.new()
	key.light_color = Color(1.0, 0.98, 0.94)
	key.light_energy = 0.82
	key.shadow_enabled = true
	key.shadow_bias = 0.03
	key.shadow_normal_bias = 1.0
	key.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	key.directional_shadow_max_distance = 40.0
	key.rotation_degrees = Vector3(-52.0, -28.0, 0.0)
	_world.add_child(key)

	var fill := OmniLight3D.new()
	fill.light_color = Color(0.86, 0.92, 1.0)
	fill.light_energy = 0.30
	fill.omni_range = 20.0
	fill.position = Vector3(-3.0, 4.6, 5.0)
	_world.add_child(fill)

	var rim := OmniLight3D.new()
	rim.light_color = Color(1.0, 0.94, 0.84)
	rim.light_energy = 0.40
	rim.omni_range = 18.0
	rim.position = Vector3(5.0, 4.0, -5.0)
	_world.add_child(rim)
	for light_pos in [Vector3(-3.0, 4.5, 2.0), Vector3(3.5, 4.5, 0.0),
			Vector3(8.0, 4.5, -2.0)]:
		var work_light := OmniLight3D.new()
		work_light.light_color = Color(0.52, 0.72, 1.0)
		work_light.light_energy = 0.55
		work_light.omni_range = 7.0
		work_light.position = light_pos
		_world.add_child(work_light)

	_cam = Camera3D.new()
	_cam.fov = 44.0
	_cam.near = 0.1
	_cam.far = 100.0
	_cam.current = true
	_world.add_child(_cam)

	_build_ground()
	_build_belt()
	_build_dws()
	_build_sorter()
	_build_lane_paths()
	_build_routes()
	_build_flow_markers()
	_build_rejects()
	_build_recycling_bins()
	for z in range(NZ):
		_build_lane(z)
		_build_robot(z)
		_build_amr(z)
		_build_store(z)
	_build_plc()
	_build_safety()
	_build_manual_station()
	_set_view("OVERVIEW", true)

func _build_ground() -> void:
	# Dark anti-glare plant floor with restrained markings and a controlled
	# industrial backdrop; the work lights define the cell instead of daylight.
	var floor := _pbr(Color(0.10, 0.14, 0.18), 0.05, 0.84)
	var grout := _pbr(Color(0.15, 0.20, 0.25), 0.0, 0.9)
	_box(_world, Vector3(22.0, 0.10, 18.0), Vector3(2.0, -0.06, -0.5), floor, false)
	for gx in range(-8, 13):
		_box(_world, Vector3(0.012, 0.004, 17.0), Vector3(float(gx), 0.0, -0.5), grout, false)
	for gz in range(-8, 9):
		_box(_world, Vector3(21.0, 0.004, 0.012), Vector3(2.0, 0.0, float(gz)), grout, false)

	# Back + side walls (open front/+Z so the camera always sees inside).
	var wall := _pbr(Color(0.055, 0.078, 0.11), 0.12, 0.82)
	var wall_low := _pbr(Color(0.09, 0.13, 0.18), 0.18, 0.78)
	_box(_world, Vector3(20.0, 5.4, 0.18), Vector3(1.0, 2.7, -8.6), wall, false)
	_box(_world, Vector3(20.0, 1.15, 0.22), Vector3(1.0, 0.58, -8.5), wall_low, false)
	_box(_world, Vector3(0.18, 5.4, 18.0), Vector3(-8.0, 2.7, -0.5), wall, false)
	_box(_world, Vector3(0.22, 1.15, 18.0), Vector3(-7.9, 0.58, -0.5), wall_low, false)
	# Tinted observation panels; no bright daylight backdrop.
	var glass := _pbr(Color(0.055, 0.12, 0.19), 0.22, 0.34)
	glass.emission_enabled = true
	glass.emission = Color(0.025, 0.065, 0.11)
	glass.emission_energy_multiplier = 0.35
	for wx in [-5.0, -1.5, 2.0, 5.5]:
		_box(_world, Vector3(2.7, 1.5, 0.06), Vector3(wx, 3.55, -8.46), glass, false)
		_box(_world, Vector3(0.07, 1.55, 0.10), Vector3(wx, 3.55, -8.40), wall, false)
		_box(_world, Vector3(2.75, 0.07, 0.10), Vector3(wx, 3.55, -8.40), wall, false)
	# Structural columns.
	for cx in [-7.4, -3.0, 1.4, 5.8, 9.2]:
		_box(_world, Vector3(0.20, 5.4, 0.20), Vector3(cx, 2.7, -8.35), wall, false)

	# Painted cell outline + extended, colour-coded AMR storage bays.
	var outline := _pbr(Color(0.92, 0.68, 0.12), 0.05, 0.78)
	_box(_world, Vector3(18.0, 0.012, 0.07), Vector3(2.0, 0.006, 6.9), outline, false)
	_box(_world, Vector3(18.0, 0.012, 0.07), Vector3(2.0, 0.006, -6.9), outline, false)
	for z in range(NZ):
		var mg := _pbr(Color(0.38, 0.44, 0.49), 0.05, 0.82)
		_box(_world, Vector3(3.2, 0.012, 2.5), Vector3(9.0, 0.002, ZONE_Z[z]), mg, false)
		var zh := _pbr(COLORS[ZONE_CANON[z]], 0.05, 0.7)
		_box(_world, Vector3(0.07, 0.014, 2.5), Vector3(7.35, 0.006, ZONE_Z[z]), zh, false)

func _conveyor(parent: Node, along_z: bool, length: float, width: float, center: Vector3,
		mframe: Material, mbelt: Material, mroll: Material, mguide: Material) -> void:
	# Physical conveyor section: belt surface at center.y, side frames, rollers,
	# guide rails, support legs and a drive motor. `center` is the belt TOP centre.
	var top: float = center.y
	if along_z:
		_box(parent, Vector3(width, 0.06, length), Vector3(center.x, top - 0.03, center.z), mbelt)
		for s in [-1.0, 1.0]:
			var sx: float = center.x + s * (width * 0.5 + 0.045)
			_box(parent, Vector3(0.09, 0.17, length + 0.06), Vector3(sx, top - 0.10, center.z), mframe)
			_box(parent, Vector3(0.045, 0.07, length), Vector3(center.x + s * (width * 0.5 + 0.012), top + 0.035, center.z), mguide, false)
		var n: int = int(length / 0.45)
		for i in range(n):
			var zz: float = center.z - length * 0.5 + (float(i) + 0.5) * length / float(n)
			var roller := _cyl_x(parent, 0.035, width + 0.02, Vector3(center.x, top - 0.075, zz), mroll, false)
			_conveyor_rollers.append(roller)
		for i in range(4):
			var lz: float = center.z - length * 0.5 + (float(i) + 0.5) * length / 4.0
			for s in [-1.0, 1.0]:
				_box(parent, Vector3(0.07, top - 0.16, 0.07), Vector3(center.x + s * (width * 0.5 + 0.04), (top - 0.16) * 0.5, lz), mframe, false)
		_box(parent, Vector3(width * 0.72, 0.26, 0.36), Vector3(center.x, top - 0.22, center.z - length * 0.5 - 0.19), mframe)
		_cyl_x(parent, 0.07, width * 0.8, Vector3(center.x, top - 0.22, center.z - length * 0.5 - 0.38), mroll, false)
	else:
		_box(parent, Vector3(length, 0.06, width), Vector3(center.x, top - 0.03, center.z), mbelt)
		for s in [-1.0, 1.0]:
			var sz: float = center.z + s * (width * 0.5 + 0.045)
			_box(parent, Vector3(length + 0.06, 0.17, 0.09), Vector3(center.x, top - 0.10, sz), mframe)
			_box(parent, Vector3(length, 0.07, 0.045), Vector3(center.x, top + 0.035, center.z + s * (width * 0.5 + 0.012)), mguide, false)
		var n2: int = int(length / 0.40)
		for i in range(n2):
			var xx: float = center.x - length * 0.5 + (float(i) + 0.5) * length / float(n2)
			var roller := _cyl_z(parent, 0.035, width + 0.02, Vector3(xx, top - 0.075, center.z), mroll, false)
			_conveyor_rollers.append(roller)
		for i in range(3):
			var lx: float = center.x - length * 0.5 + (float(i) + 0.5) * length / 3.0
			for s in [-1.0, 1.0]:
				_box(parent, Vector3(0.07, top - 0.16, 0.07), Vector3(lx, (top - 0.16) * 0.5, center.z + s * (width * 0.5 + 0.04)), mframe, false)
		_box(parent, Vector3(0.36, 0.26, width * 0.72), Vector3(center.x + length * 0.5 + 0.19, top - 0.22, center.z), mframe)
		_cyl_z(parent, 0.07, width * 0.8, Vector3(center.x + length * 0.5 + 0.38, top - 0.22, center.z), mroll, false)

func _build_belt() -> void:
	var msteel := _pbr(Color(0.44, 0.49, 0.54), 0.75, 0.38)
	var mbelts := _pbr(Color(0.10, 0.12, 0.14), 0.05, 0.85)
	var mroll := _pbr(Color(0.66, 0.70, 0.73), 0.85, 0.30)
	var mguide := _pbr(Color(0.90, 0.70, 0.10), 0.25, 0.55)
	# Main PLC conveyor: continuous wide stem along Z, from infeed (+Z) past DWS
	# and all four T-junctions to the far end (-Z).
	_conveyor(_world, true, MAIN_Z1 - MAIN_Z0, 0.90,
		Vector3(MAIN_X, BELT_TOP, (MAIN_Z0 + MAIN_Z1) * 0.5), msteel, mbelts, mroll, mguide)
	# Four T-branches physically joined to the main line (start overlaps its edge).
	for z in range(NZ):
		var zi: float = ZONE_Z[z]
		var x0: float = MAIN_X + 0.30
		var x1: float = LANE_XYZ[z].x + 0.36
		_conveyor(_world, false, x1 - x0, 0.62,
			Vector3((x0 + x1) * 0.5, BELT_TOP, zi), msteel, mbelts, mroll, mguide)

func _build_dws() -> void:
	# Weighing / identification portal that the main belt physically passes through.
	var msteel := _pbr(Color(0.56, 0.61, 0.66), 0.8, 0.34)
	var mdark := _pbr(Color(0.16, 0.19, 0.22), 0.5, 0.5)
	# load-cell platform directly under the belt surface + four load cells
	_box(_world, Vector3(0.86, 0.05, 0.86), Vector3(MAIN_X, BELT_TOP - 0.13, DWS_Z), mdark, false)
	for sx in [-0.32, 0.32]:
		for sz in [-0.32, 0.32]:
			_cyl(_world, 0.045, 0.045, 0.06, Vector3(MAIN_X + sx, BELT_TOP - 0.18, DWS_Z + sz), msteel, false)
	# portal uprights, feet, crossbeam, scanner bars
	for sx in [-0.60, 0.60]:
		_box(_world, Vector3(0.24, 0.06, 0.34), Vector3(MAIN_X + sx, 0.03, DWS_Z), mdark)
		_cyl(_world, 0.075, 0.075, 2.30, Vector3(MAIN_X + sx, 1.18, DWS_Z), msteel)
	_box(_world, Vector3(1.44, 0.16, 0.26), Vector3(MAIN_X, 2.36, DWS_Z), msteel)
	_box(_world, Vector3(1.30, 0.09, 0.16), Vector3(MAIN_X, 1.26, DWS_Z), mdark, false)
	_box(_world, Vector3(1.30, 0.09, 0.16), Vector3(MAIN_X, 1.72, DWS_Z), mdark, false)
	_box(_world, Vector3(0.22, 0.30, 0.18), Vector3(MAIN_X - 0.72, 1.72, DWS_Z), mdark, false)
	_dws_beam = _box(_world, Vector3(0.92, 0.025, 0.06), Vector3(MAIN_X, 1.50, DWS_Z), _emit(Color(0.30, 0.90, 1.0), 2.2), false)
	_dws_beam.visible = false
	_dws_label = _label(_world, "DWS", Vector3(MAIN_X, 2.58, DWS_Z), 22, 0.0022, Color(0.55, 0.85, 1.0), false)

func _build_sorter() -> void:
	# Sensor-backed T-junctions: a diverter paddle on the main belt, a photo-eye
	# pair at each branch mouth, and a short zone letter (no big 3D headline).
	var mdiv := _pbr(Color(0.88, 0.60, 0.12), 0.35, 0.5)
	var mdark := _pbr(Color(0.18, 0.21, 0.24), 0.55, 0.45)
	var mbeam := _emit(Color(0.30, 0.85, 1.0), 1.2)
	_label(_world, "SORT", Vector3(MAIN_X - 0.95, 1.55, SORTER_Z), 18, 0.0020, Color(0.72, 0.82, 0.92), false)
	for z in range(NZ):
		var zi: float = ZONE_Z[z]
		var paddle := _box(_world, Vector3(0.42, 0.14, 0.40), Vector3(MAIN_X + 0.34, BELT_TOP + 0.05, zi), mdiv, false)
		paddle.rotation_degrees = Vector3(0, 0, -28)
		for sx in [-0.56, 0.86]:
			_box(_world, Vector3(0.06, 0.52, 0.06), Vector3(sx, BELT_TOP + 0.26, zi), mdark, false)
			_box(_world, Vector3(0.10, 0.10, 0.08), Vector3(sx, BELT_TOP + 0.50, zi), mbeam, false)
		_label(_world, ZONE_CANON[z].substr(0, 1), Vector3(MAIN_X + 0.02, 1.42, zi), 18, 0.0020,
			COLORS[ZONE_CANON[z]], false)

func _build_lane_paths() -> void:
	for z in range(NZ):
		var mguide := _pbr(COLORS[ZONE_CANON[z]], 0.05, 0.65)
		_box(_world, Vector3(1.55, 0.010, 0.46), Vector3(1.20, 0.003, ZONE_Z[z]), mguide, false)

func _build_routes() -> void:
	# Painted AMR lanes show the longer transfer path without inventing motion
	# progress that is not present in the fixture.
	var myellow := _pbr(Color(0.94, 0.67, 0.12), 0.05, 0.72)
	var lane_mat := _pbr(Color(0.34, 0.40, 0.45), 0.05, 0.88)
	var spine_z := (MAIN_Z0 + MAIN_Z1) * 0.5
	var spine_len := MAIN_Z1 - MAIN_Z0 + 1.2
	_box(_world, Vector3(0.10, 0.018, spine_len), Vector3(AMR_LINE_X, 0.008, spine_z), myellow, false)
	for z in range(NZ):
		var x0: float = AMR_XYZ[z].x
		var x1: float = STORE_XYZ[z].x - 0.9
		var lane_len: float = x1 - x0
		var lane_mid: float = (x0 + x1) * 0.5
		_box(_world, Vector3(lane_len, 0.012, 1.30), Vector3(lane_mid, 0.006, ZONE_Z[z]), lane_mat, false)
		for side in [-0.62, 0.62]:
			_box(_world, Vector3(lane_len, 0.014, 0.045),
				Vector3(lane_mid, 0.016, ZONE_Z[z] + float(side)), myellow, false)
		for mark in range(1, 4):
			var mx := x0 + lane_len * float(mark) / 4.0
			_box(_world, Vector3(0.34, 0.014, 0.035), Vector3(mx, 0.018, ZONE_Z[z]), myellow, false)

func _build_flow_markers() -> void:
	# Directional arrows that make the material flow legible:
	#   main PLC line (feed -> DWS -> down the stem) -> T-branch -> robot -> AMR.
	# These are static FIXTURE/SIMULATED aids, drawn in emissive yellow/blue.
	var mflow := _emit(Color(1.0, 0.82, 0.20), 1.6)
	var mfeed := _emit(Color(0.40, 0.85, 1.0), 1.5)
	# --- main feed arrows (pointing from +Z feed entry down the stem, toward -Z)
	for zi in [4.0, 2.0, 0.0, -2.0, -4.0]:
		_box(_world, Vector3(0.08, 0.012, 1.0), Vector3(MAIN_X, 0.006, zi), mfeed, false)
		var tip := _cyl(_world, 0.12, 0.0, 0.30, Vector3(MAIN_X, 0.006, zi - 0.62), mfeed, false)
		tip.rotation_degrees = Vector3(-90, 0, 0)
	# --- T-branch arrows (feed out of the main line toward each robot)
	for z in range(NZ):
		var zi: float = ZONE_Z[z]
		var bx: float = MAIN_X + 1.0
		_box(_world, Vector3(0.9, 0.012, 0.08), Vector3(bx, 0.006, zi), mflow, false)
		var tip := _cyl(_world, 0.12, 0.0, 0.30, Vector3(bx + 0.55, 0.006, zi), mflow, false)
		tip.rotation_degrees = Vector3(0, 0, -90)
		# T-junction pad where the branch meets the main line (clear physical joint)
		_box(_world, Vector3(0.5, 0.016, 0.5), Vector3(MAIN_X + 0.32, 0.008, zi), _pbr(Color(0.42, 0.46, 0.52), 0.85, 0.34), false)
	# --- robot -> AMR loading arrows (from robot base toward its colour-matched AMR)
	for z in range(NZ):
		var zi: float = ZONE_Z[z]
		var rx: float = ROBOT_XYZ[z].x + 0.65
		_box(_world, Vector3(0.75, 0.012, 0.08), Vector3(rx, 0.006, zi), mflow, false)
		var tip := _cyl(_world, 0.11, 0.0, 0.28, Vector3(rx + 0.52, 0.006, zi), mflow, false)
		tip.rotation_degrees = Vector3(0, 0, -90)

func _build_rejects() -> void:
	# The C model owns one global reject buffer; keep the visual destination
	# shared instead of implying four zone-specific reject routes.
	var bay_mat := _pbr(Color(0.34, 0.18, 0.18), 0.05, 0.88)
	var caution := _pbr(Color(0.95, 0.64, 0.10), 0.12, 0.58)
	var steel := _pbr(Color(0.28, 0.34, 0.40), 0.75, 0.40)
	var crate := _pbr(Color(0.52, 0.22, 0.17), 0.18, 0.56)
	var belt_frame := _pbr(Color(0.36, 0.42, 0.49), 0.72, 0.40)
	var belt_surface := _pbr(Color(0.055, 0.075, 0.095), 0.05, 0.90)
	var rollers := _pbr(Color(0.68, 0.74, 0.80), 0.82, 0.28)
	var guides := _pbr(Color(0.98, 0.66, 0.12), 0.18, 0.48)
	var spur_length := absf(REJ_XYZ.x) - 1.14
	_conveyor(_world, false, spur_length, 0.62,
		Vector3(-spur_length * 0.5, BELT_TOP, DWS_Z),
		belt_frame, belt_surface, rollers, guides)
	_box(_world, Vector3(spur_length, 0.018, 0.05),
		Vector3(-spur_length * 0.5, 0.018, DWS_Z - 0.39), caution, false)
	_box(_world, Vector3(spur_length, 0.018, 0.05),
		Vector3(-spur_length * 0.5, 0.018, DWS_Z + 0.39), caution, false)
	_box(_world, Vector3(3.0, 0.014, 2.0), Vector3(REJ_XYZ.x, 0.006, REJ_XYZ.z), bay_mat, false)
	for side in [-0.94, 0.94]:
		_box(_world, Vector3(2.85, 0.018, 0.06),
			Vector3(REJ_XYZ.x, 0.018, REJ_XYZ.z + float(side)), caution, false)
	_reject_buffer = Node3D.new()
	_reject_buffer.name = "SharedRejectBuffer"
	_reject_buffer.position = REJ_XYZ
	_world.add_child(_reject_buffer)
	_box(_reject_buffer, Vector3(2.36, 0.16, 1.48), Vector3(0, 0.10, 0), steel)
	_box(_reject_buffer, Vector3(0.08, 0.54, 1.48), Vector3(-1.14, 0.42, 0), crate)
	_box(_reject_buffer, Vector3(0.08, 0.54, 0.30), Vector3(1.14, 0.42, -0.57), crate)
	_box(_reject_buffer, Vector3(0.08, 0.54, 0.30), Vector3(1.14, 0.42, 0.57), crate)
	_box(_reject_buffer, Vector3(2.36, 0.54, 0.08), Vector3(0, 0.42, -0.70), crate)
	_box(_reject_buffer, Vector3(2.36, 0.36, 0.08), Vector3(0, 0.33, 0.70), crate)
	_box(_reject_buffer, Vector3(2.80, 0.50, 0.06), Vector3(0, 1.08, 0.78), steel, false)
	for sx in [-1.05, 1.05]:
		_box(_reject_buffer, Vector3(0.06, 0.30, 0.06), Vector3(float(sx), 0.68, 0.76), steel, false)
	for sx in [-1.14, 1.14]:
		for sz in [-0.70, 0.70]:
			_cyl(_reject_buffer, 0.075, 0.075, 0.09, Vector3(float(sx), 0.05, float(sz)), steel, false)
	for divider in [-0.63, -0.21, 0.21, 0.63]:
		_box(_reject_buffer, Vector3(0.025, 0.18, 1.25), Vector3(float(divider), 0.23, 0), caution, false)
	_box(_reject_buffer, Vector3(2.20, 0.18, 0.025), Vector3(0, 0.23, 0), caution, false)
	_box(_reject_buffer, Vector3(2.44, 0.06, 0.06), Vector3(0, 0.72, -0.72), caution, false)
	_reject_label = _label(_reject_buffer, "SHARED REJECT BUFFER · 0",
		Vector3(0, 1.08, 0.83), 34, 0.0032, Color(1.0, 0.82, 0.68), false)
	_reject_label.width = 2.8
	_label(_world, "REJECT DIVERT · SHARED BUFFER",
		Vector3(REJ_XYZ.x, 1.92, REJ_XYZ.z + 1.04), 18, 0.0022,
		Color(1.0, 0.68, 0.30), true)

## Four visually distinct recycling/reject bins, one beside each robot arm.
## DESIGN NOTE (honesty): the C model routes rejects to ONE shared reject
## buffer (REJ_XYZ).  These four bins are a PROPOSED visual design — the
## model does NOT feed them separately, so no package is animated into them.
## They are colour-marked and labelled, and remain empty (a visual proposal).
func _build_recycling_bins() -> void:
	var bin_steel := _pbr(Color(0.30, 0.35, 0.40), 0.7, 0.40)
	var bin_lid := _pbr(Color(0.42, 0.46, 0.52), 0.6, 0.45)
	for z in range(NZ):
		var zcol: Color = COLORS[ZONE_CANON[z]]
		var bin_mark := _pbr(zcol, 0.10, 0.55)
		# Place each bin just beyond the AMR aisle (x ~ 5.2), one per zone,
		# offset slightly in Z so it does not block the AMR travel lane.
		var bpos := Vector3(5.2, 0.0, ZONE_Z[z] + 0.45)
		var bin := Node3D.new()
		bin.name = "RecyclingBin_" + ZONE_CANON[z]
		bin.position = bpos
		_world.add_child(bin)
		# steel body + lid
		_box(bin, Vector3(0.90, 0.72, 0.66), Vector3(0, 0.36, 0), bin_steel)
		_box(bin, Vector3(0.96, 0.08, 0.72), Vector3(0, 0.76, 0), bin_lid)
		# colour band (zone colour) on the front
		_box(bin, Vector3(0.06, 0.40, 0.66), Vector3(0.46, 0.40, 0), bin_mark)
		# label
		# Billboard + larger glyphs so the tag is readable from the OVERVIEW and
		# RECYCLING cameras (the old non-billboard 0.05 m text was edge-on/unreadable).
		_bin_labels.append(_label(bin, "RECYCLING / REJECT · " + ZONE_CANON[z],
			Vector3(0, 1.30, 0), 36, 0.0050, Color(1.0, 0.92, 0.72), true))
		_bin_labels.append(_label(bin, "PROPOSED / SIMULATED ROUTING",
			Vector3(0, 1.08, 0), 26, 0.0042, Color(0.85, 0.65, 0.98), true))

func _build_lane(z: int) -> void:
	# Eight non-overlapping model slots: four along the branch, two across it.
	var p: Vector3 = LANE_XYZ[z]
	var msteel := _pbr(Color(0.46, 0.51, 0.56), 0.8, 0.38)
	var mtop := _pbr(COLORS[ZONE_CANON[z]], 0.12, 0.55)
	for sx in [-1.08, 1.08]:
		for sz in [-0.62, 0.62]:
			_box(_world, Vector3(0.08, 0.58, 0.08), Vector3(p.x + sx, 0.29, p.z + sz), msteel, false)
	_box(_world, Vector3(2.40, 0.08, 1.42), Vector3(p.x, 0.62, p.z), mtop)
	_box(_world, Vector3(2.44, 0.05, 1.46), Vector3(p.x, 0.56, p.z), msteel, false)
	_box(_world, Vector3(2.18, 0.012, 0.025), Vector3(p.x, 0.668, p.z - 0.48), _emit(Color(0.96, 0.78, 0.24), 0.55), false)

func _build_robot(z: int) -> void:
	var base: Vector3 = ROBOT_XYZ[z]
	var r := {}
	r["root"] = Node3D.new()
	r["root"].position = base
	_world.add_child(r["root"])
	var p: Node3D = r["root"]
	var mdark := _pbr(Color(0.13, 0.15, 0.18), 0.55, 0.45)
	var mframe := _pbr(Color(0.50, 0.55, 0.59), 0.8, 0.36)
	var mrobot := _pbr(Color(0.90, 0.36, 0.05), 0.35, 0.34)
	var mrobot_lt := _pbr(Color(0.97, 0.56, 0.10), 0.35, 0.36)
	var malu := _pbr(Color(0.80, 0.83, 0.86), 0.9, 0.26)
	var mhydro := _pbr(Color(0.26, 0.30, 0.34), 0.75, 0.40)
	var mhazard := _pbr(Color(0.96, 0.76, 0.05), 0.05, 0.55)

	# Floor anchor + bolted plinth (keep turret at y=0.38 so IK heights hold).
	var mark := _emit(Color(0.95, 0.72, 0.08), 0.35)
	_cyl(p, 0.64, 0.64, 0.012, Vector3(0, 0.007, 0), mark, false, 32)
	_cyl(p, 0.52, 0.50, 0.16, Vector3(0, 0.08, 0), mdark, true, 32)
	for a in range(6):
		var ang := deg_to_rad(float(a) * 60.0)
		_cyl(p, 0.035, 0.035, 0.04, Vector3(cos(ang) * 0.44, 0.18, sin(ang) * 0.44), malu, false, 8)
	_cyl(p, 0.44, 0.44, 0.05, Vector3(0, 0.20, 0), mrobot, true, 32)
	_cyl(p, 0.34, 0.32, 0.20, Vector3(0, 0.30, 0), mframe, true, 28)

	r["turret"] = Node3D.new()
	r["turret"].position = Vector3(0, 0.38, 0)
	p.add_child(r["turret"])
	var t: Node3D = r["turret"]
	_cyl(t, 0.31, 0.30, 0.24, Vector3(0, 0.12, 0), mdark, true, 28)
	_cyl(t, 0.27, 0.25, 0.20, Vector3(0, 0.34, 0), mrobot, true, 28)      # rotating column
	_box(t, Vector3(0.46, 0.22, 0.36), Vector3(0, 0.50, 0), mrobot_lt)    # shoulder housing
	_cyl_z(t, 0.05, 0.40, Vector3(0, 0.44, 0.20), malu, false)            # cable gland

	# Shoulder axis (local y = H0 - 0.38 => world height H0, IK unchanged).
	r["shoulder"] = Node3D.new()
	r["shoulder"].position = Vector3(0, H0 - 0.38, 0)
	t.add_child(r["shoulder"])
	var sh: Node3D = r["shoulder"]
	_cyl_x(sh, 0.20, 0.62, Vector3.ZERO, mdark)
	for sx in [-0.33, 0.33]:
		_cyl_x(sh, 0.14, 0.06, Vector3(sx, 0, 0), mhazard, false)
	# upper arm: twin side plates + core + hydraulic rod (clear, not a block)
	for sz in [-0.15, 0.15]:
		_box(sh, Vector3(0.16, L1 - 0.10, 0.075), Vector3(0, L1 * 0.5, sz), mrobot)
	_limb(sh, Vector3(0, 0.06, 0), Vector3(0, L1 - 0.06, 0), 0.12, 0.10, mframe)
	_limb(sh, Vector3(0.17, 0.28, 0.20), Vector3(0.17, L1 * 0.74, 0.20), 0.045, 0.045, malu, false)
	_limb(sh, Vector3(0.17, 0.14, 0.20), Vector3(0.17, 0.40, 0.20), 0.075, 0.075, mhydro, false)

	# Elbow joint + tapered forearm with visible joint hardware.
	r["elbow"] = Node3D.new()
	r["elbow"].position = Vector3(0, L1, 0)
	sh.add_child(r["elbow"])
	var eb: Node3D = r["elbow"]
	_cyl_x(eb, 0.19, 0.48, Vector3.ZERO, mdark)
	for sx in [-0.26, 0.26]:
		_cyl_x(eb, 0.13, 0.05, Vector3(sx, 0, 0), mhazard, false)
	_box(eb, Vector3(0.40, 0.20, 0.30), Vector3(0, 0.06, 0), mrobot_lt, false)
	for sz in [-0.12, 0.12]:
		_box(eb, Vector3(0.12, L2 - 0.16, 0.065), Vector3(0, L2 * 0.5, sz), mrobot)
	_limb(eb, Vector3(0, 0.06, 0), Vector3(0, L2 - 0.08, 0), 0.11, 0.08, mframe)
	_limb(eb, Vector3(-0.15, 0.20, 0.17), Vector3(-0.15, L2 * 0.72, 0.17), 0.035, 0.035, malu, false)

	# Wrist: stacked axes, flange, gripper body, two independently moving fingers.
	r["wrist"] = Node3D.new()
	r["wrist"].position = Vector3(0, L2, 0)
	eb.add_child(r["wrist"])
	var wr: Node3D = r["wrist"]
	_cyl(wr, 0.13, 0.13, 0.16, Vector3(0, 0.0, 0), mdark)
	_cyl(wr, 0.11, 0.11, 0.13, Vector3(0, 0.13, 0), mrobot)
	_cyl_x(wr, 0.075, 0.26, Vector3(0, 0.20, 0), malu, false)
	_cyl(wr, 0.15, 0.15, 0.05, Vector3(0, 0.27, 0), mframe)
	_box(wr, Vector3(0.44, 0.14, 0.22), Vector3(0, 0.36, 0), mdark)
	_box(wr, Vector3(0.30, 0.05, 0.16), Vector3(0, 0.45, 0), mhazard, false)

	r["fL"] = Node3D.new()
	r["fL"].position = Vector3(-0.21, 0.0, 0.0)
	wr.add_child(r["fL"])
	r["fR"] = Node3D.new()
	r["fR"].position = Vector3(0.21, 0.0, 0.0)
	wr.add_child(r["fR"])
	for f in [r["fL"], r["fR"]]:
		_box(f, Vector3(0.07, 0.12, 0.18), Vector3(0, 0.45, 0), mframe, false)
		_box(f, Vector3(0.05, 0.24, 0.14), Vector3(0, 0.58, 0), malu, false)
		_box(f, Vector3(0.02, 0.14, 0.13), Vector3(0, 0.62, 0.0), mdark, false)
		_box(f, Vector3(0.03, 0.05, 0.12), Vector3(0, TOOL_LEN - 0.05, 0), mhazard, false)

	# held package rides with the gripper (reference used by apply_row/readback)
	var pm := BoxMesh.new()
	pm.size = Vector3(PKG, PKG, PKG)
	r["held"] = _add(wr, pm, Vector3(0, TOOL_LEN - 0.12, 0), _pkg_mat("GREEN"))
	r["held"].visible = false
	r["held"].cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	_robots.append(r)
	_arm_move[z] = {"yaw": 30.0, "shoulder": 40.0, "elbow": 80.0, "wrist": 60.0, "grip": 0.55}
	_label(t, "R%d" % (z + 1), Vector3(0, 0.48, 0.24), 16, 0.0018, Color(1.0, 0.86, 0.55), false)

func _build_amr(z: int) -> void:
	var p: Vector3 = AMR_XYZ[z]
	var a := Node3D.new()
	a.position = p
	_world.add_child(a)
	# Zone colour = canonical colour of the packages this vehicle receives.
	var zcol: Color = COLORS[ZONE_CANON[z]]
	var mbody := _pbr(zcol, 0.30, 0.42)
	_amr_body.append(mbody)
	var mchassis := _pbr(zcol.darkened(0.28), 0.35, 0.48)
	var mdark := _pbr(Color(0.13, 0.15, 0.18), 0.55, 0.45)
	var malu := _pbr(Color(0.72, 0.76, 0.80), 0.85, 0.32)
	var mtire := _pbr(Color(0.06, 0.07, 0.08), 0.05, 0.9)
	var mled := _emit(Color(0.14, 0.48, 1.0), 3.2)
	# Wheels: tyre + silver hub, four corners, axle along X (travel is +X).
	for w in [[-0.28, -0.36], [0.28, -0.36], [-0.28, 0.36], [0.28, 0.36]]:
		var wx: float = float(w[0]); var wz: float = float(w[1])
		_cyl_x(a, 0.13, 0.12, Vector3(wx, 0.13, wz), mtire)
		_cyl_x(a, 0.065, 0.14, Vector3(wx, 0.13, wz), malu, false)
	# Dark chassis, coloured body panels, top deck.
	_box(a, Vector3(0.82, 0.14, 1.10), Vector3(0, 0.24, 0), mdark)
	_box(a, Vector3(0.84, 0.18, 1.08), Vector3(0, 0.37, 0), mbody)
	_box(a, Vector3(0.98, 0.05, 1.12), Vector3(0, 0.48, 0), mchassis, false)
	# Front bumper + blue LED bar (unmistakable travel direction).
	_box(a, Vector3(0.10, 0.22, 1.04), Vector3(0.48, 0.32, 0), mdark)
	_box(a, Vector3(0.055, 0.09, 0.78), Vector3(0.54, 0.36, 0), mled, false)
	_box(a, Vector3(0.06, 0.06, 0.06), Vector3(0.53, 0.24, -0.46), _emit(Color(1.0, 0.35, 0.10), 1.8), false)
	# Load platform at y=0.55 (cargo placement height in apply_row).
	_box(a, Vector3(1.00, 0.06, 1.14), Vector3(0, 0.52, 0), malu)
	for sz in [-0.56, 0.56]:
		_box(a, Vector3(1.00, 0.05, 0.035), Vector3(0, 0.57, sz), mchassis, false)
	# Direction arrow on the deck + compact controller; short state label.
	var arrow := _cyl(a, 0.09, 0.0, 0.18, Vector3(0.20, 0.57, 0), _emit(Color(1.0, 0.80, 0.12), 1.2), false)
	arrow.rotation_degrees = Vector3(0, 0, -90)   # cone points toward storage (+X)
	_box(a, Vector3(0.16, 0.10, 0.16), Vector3(-0.30, 0.57, -0.38), mdark, false)
	_label(a, "AMR %s" % ZONE_CANON[z].substr(0, 1), Vector3(0, 0.86, 0), 16, 0.0018, Color(0.92, 0.96, 1.0), false)
	_amrs.append(a)

func _build_store(z: int) -> void:
	var p: Vector3 = STORE_XYZ[z]
	var rack := Node3D.new()
	rack.position = p
	_world.add_child(rack)
	var mframe := _pbr(Color(0.22, 0.31, 0.42), 0.75, 0.40)   # industrial blue rack steel
	var mbeam := _pbr(Color(0.86, 0.42, 0.10), 0.55, 0.45)    # orange beams
	var mdeck := _pbr(Color(0.62, 0.66, 0.70), 0.7, 0.55)
	var zcol := _pbr(COLORS[ZONE_CANON[z]], 0.1, 0.6)
	# Four uprights + base plates: real pallet-rack proportions (0.9 deep, 1.6 wide).
	for sx in [-0.40, 0.40]:
		for sz in [-0.72, 0.72]:
			_box(rack, Vector3(0.10, 2.20, 0.10), Vector3(sx, 1.10, sz), mframe)
			_box(rack, Vector3(0.18, 0.03, 0.18), Vector3(sx, 0.02, sz), mdeck, false)
	# Diagonal bracing on the back frame.
	_limb(rack, Vector3(0.40, 0.15, -0.72), Vector3(0.40, 2.05, 0.72), 0.035, 0.035, mframe, false)
	_limb(rack, Vector3(0.40, 0.15, 0.72), Vector3(0.40, 2.05, -0.72), 0.035, 0.035, mframe, false)
	# Three shelf levels with front beams and wire-deck look + stored cartons.
	for sy in [0.32, 0.96, 1.60]:
		for sx in [-0.40, 0.40]:
			_box(rack, Vector3(0.10, 0.10, 1.56), Vector3(sx, sy, 0), mbeam)
		_box(rack, Vector3(0.84, 0.035, 1.50), Vector3(0, sy + 0.04, 0), mdeck, false)
		for sz in [-0.42, 0.36]:
			_box(rack, Vector3(0.52, 0.34, 0.52), Vector3(0, sy + 0.24, sz), zcol, false)
	# Zone marker plate + short label; detailed counts stay in the cockpit panel.
	_box(rack, Vector3(0.06, 0.34, 1.10), Vector3(-0.44, 1.98, 0), zcol, false)
	_label(rack, "STORAGE %s" % ZONE_NAME[z], Vector3(-0.30, 2.30, 0), 16, 0.0018,
		COLORS[ZONE_CANON[z]].lightened(0.30), false)
	_stores.append(rack)

func _build_plc() -> void:
	# Floor-standing cabinet placed beside the feed/main line (operator aisle on
	# the line side), door turned toward the cell so HMI and modules face it.
	var p := Vector3(-2.3, 0, -0.8)
	var cab := Node3D.new()
	cab.position = p
	cab.rotation_degrees = Vector3(0, 90, 0)
	_world.add_child(cab)
	var mcase := _pbr(Color(0.76, 0.79, 0.81), 0.45, 0.48)
	var mdoor := _pbr(Color(0.86, 0.88, 0.89), 0.40, 0.42)
	var mdark := _pbr(Color(0.15, 0.17, 0.20), 0.55, 0.45)
	var mrail := _pbr(Color(0.70, 0.73, 0.76), 0.85, 0.30)
	var mduct := _pbr(Color(0.58, 0.62, 0.66), 0.35, 0.55)
	_box(cab, Vector3(1.12, 2.00, 0.76), Vector3(0, 1.00, 0), mcase)
	_box(cab, Vector3(1.18, 0.08, 0.82), Vector3(0, 2.02, 0), mdark, false)
	# Door: inset panel, frame, handle and hinge pins.
	_box(cab, Vector3(1.00, 1.78, 0.05), Vector3(0, 1.02, 0.40), mdoor, false)
	for s in [-1.0, 1.0]:
		_box(cab, Vector3(0.035, 1.80, 0.07), Vector3(s * 0.51, 1.02, 0.43), mdark, false)
		_box(cab, Vector3(1.04, 0.035, 0.07), Vector3(0, 1.02 + s * 0.89, 0.43), mdark, false)
		for hy in [0.40, 0.90, 1.50]:
			_cyl(cab, 0.025, 0.025, 0.09, Vector3(-0.53, hy, 0.42), mrail, false, 10)
	_cyl(cab, 0.035, 0.035, 0.18, Vector3(0.42, 1.05, 0.45), mdark, false)
	# HMI screen (emissive) with a compact label.
	_box(cab, Vector3(0.70, 0.44, 0.045), Vector3(0, 1.52, 0.44), _emit(Color(0.04, 0.14, 0.19), 1.8), false)
	_box(cab, Vector3(0.76, 0.50, 0.03), Vector3(0, 1.52, 0.41), mdark, false)
	_plc_screen = _label(cab, "PLC", Vector3(0, 1.52, 0.48), 18, 0.0018, Color(0.55, 0.95, 1.0), false)
	# DIN rails with PLC modules, cable ducts and status LEDs.
	for ry in [1.02, 0.66]:
		_box(cab, Vector3(0.80, 0.035, 0.05), Vector3(0.05, ry, 0.45), mrail, false)
		for i in range(5):
			var mx: float = -0.30 + float(i) * 0.17
			_box(cab, Vector3(0.14, 0.20, 0.11), Vector3(mx, ry + 0.13, 0.47), mdark, false)
			_box(cab, Vector3(0.10, 0.03, 0.02), Vector3(mx, ry + 0.19, 0.535), mrail, false)
	_box(cab, Vector3(0.08, 1.20, 0.10), Vector3(-0.44, 0.95, 0.46), mduct, false)
	_box(cab, Vector3(0.92, 0.08, 0.10), Vector3(0, 0.32, 0.46), mduct, false)
	for i in range(4):
		var col: Color = [Color(0.20, 0.95, 0.35), Color(0.20, 0.95, 0.35),
			Color(1.0, 0.78, 0.12), Color(0.25, 0.55, 1.0)][i]
		_cyl(cab, 0.022, 0.022, 0.02, Vector3(-0.30 + float(i) * 0.12, 1.80, 0.47), _emit(col, 2.0), false, 10)
	# Siren stack (strobe material reference is animated by _strobe_siren).
	_cyl(cab, 0.025, 0.025, 0.42, Vector3(0.36, 2.26, 0), mrail, false)
	_siren_lamp = _cyl(cab, 0.11, 0.11, 0.16, Vector3(0.36, 2.53, 0), _emit(Color(1.0, 0.25, 0.10), 3.0), false)
	_cyl(cab, 0.09, 0.09, 0.08, Vector3(0.36, 2.66, 0), mduct, false)
	_label(cab, "PLC", Vector3(0, 1.91, 0.44), 16, 0.0018, Color(0.86, 0.92, 0.96), false)

func _build_safety() -> void:
	# Visual representation of the cell guarding: rail fence on the east/back/west
	# sides, an operator gate with E-stop and signage, and a light-curtain pair at
	# the infeed. NOT a certified safety function (see sign text); the real
	# protective authority remains the QNX protective core.
	var yel := _pbr(Color(0.95, 0.75, 0.08), 0.2, 0.5)
	var blk := _pbr(Color(0.10, 0.11, 0.12), 0.3, 0.5)
	var runs: Array = [[10.8, -7.2, 10.8, 7.0], [-0.9, -7.2, 10.8, -7.2], [-1.0, -7.2, -1.0, -2.6]]
	for r in runs:
		var x0: float = float(r[0])
		var z0: float = float(r[1])
		var x1: float = float(r[2])
		var z1: float = float(r[3])
		var run_len: float = Vector2(x1 - x0, z1 - z0).length()
		var n: int = maxi(1, int(ceil(run_len / 2.0)))
		var along_x: bool = absf(x1 - x0) > absf(z1 - z0)
		var cx: float = (x0 + x1) * 0.5
		var cz: float = (z0 + z1) * 0.5
		for i in range(n + 1):
			var t: float = float(i) / float(n)
			_box(_world, Vector3(0.08, 1.30, 0.08), Vector3(lerpf(x0, x1, t), 0.65, lerpf(z0, z1, t)), yel, false)
		for ry in [0.45, 0.90, 1.25]:
			var y: float = float(ry)
			if along_x:
				_box(_world, Vector3(run_len, 0.045, 0.045), Vector3(cx, y, cz), blk if y < 0.5 else yel, false)
			else:
				_box(_world, Vector3(0.045, 0.045, run_len), Vector3(cx, y, cz), blk if y < 0.5 else yel, false)

	# Operator gate (west side, opening between z=-2.6 and z=-1.0) with E-stop.
	for gz in [-2.6, -1.0]:
		var gzf: float = float(gz)
		_box(_world, Vector3(0.12, 1.9, 0.12), Vector3(-1.0, 0.95, gzf), yel, false)
	_box(_world, Vector3(0.10, 0.10, 1.72), Vector3(-1.0, 1.90, -1.8), yel, false)
	_box(_world, Vector3(0.10, 0.18, 0.12), Vector3(-1.10, 1.25, -1.0), blk, false)
	_cyl(_world, 0.055, 0.055, 0.05, Vector3(-1.10, 1.37, -1.0), _emit(Color(0.95, 0.10, 0.08), 1.2), false, 16)
	var sign_bg := _pbr(Color(0.95, 0.75, 0.08), 0.0, 0.7)
	var west := Node3D.new()
	west.position = Vector3(-1.04, 1.62, -1.8)
	west.rotation_degrees = Vector3(0, -90, 0)
	_world.add_child(west)
	_box(west, Vector3(1.50, 0.34, 0.02), Vector3(0, 0, 0), sign_bg, false)
	_label(west, "SAFETY AREA - AUTHORIZED PERSONNEL ONLY", Vector3(0, 0.05, 0.016), 14, 0.0017, Color(0.05, 0.05, 0.05), false)
	_label(west, "VISUAL REPRESENTATION - NOT A CERTIFIED SAFETY FUNCTION", Vector3(0, -0.08, 0.016), 10, 0.0017, Color(0.30, 0.10, 0.05), false)
	var east := Node3D.new()
	east.position = Vector3(10.72, 1.55, 0.0)
	east.rotation_degrees = Vector3(0, 90, 0)
	_world.add_child(east)
	_box(east, Vector3(1.50, 0.30, 0.02), Vector3(0, 0, 0), sign_bg, false)
	_label(east, "CAUTION - AUTOMATED ROBOT / AMR AREA", Vector3(0, 0, 0.016), 14, 0.0017, Color(0.05, 0.05, 0.05), false)

	# Light curtain pair across the infeed (visual only; no live signal).
	var lc := _emit(Color(0.95, 0.15, 0.10), 1.6)
	for lx in [-1.0, 1.0]:
		var lxf: float = float(lx)
		_box(_world, Vector3(0.07, 1.45, 0.07), Vector3(lxf, 0.80, 6.45), blk, false)
		_box(_world, Vector3(0.02, 1.25, 0.02), Vector3(lxf * 0.96, 0.80, 6.45), lc, false)
	_label(_world, "LIGHT CURTAIN (visual)", Vector3(0, 1.62, 6.45), 10, 0.0017, Color(1.0, 0.82, 0.30), true)

func _build_manual_station() -> void:
	# Separate Manual Inspection station: table, monitor, inspection tray and a
	# floor mat. Representation only; routing to MANUAL comes from the C trace.
	var st := Node3D.new()
	st.position = Vector3(-2.2, 0, 3.6)
	st.rotation_degrees = Vector3(0, 90, 0)
	_world.add_child(st)
	_manual_buffer = st
	var top := _pbr(Color(0.80, 0.82, 0.84), 0.4, 0.45)
	var leg := _pbr(Color(0.25, 0.28, 0.32), 0.6, 0.45)
	var mat := _pbr(Color(0.18, 0.30, 0.50), 0.0, 0.85)
	var edge := _emit(Color(0.95, 0.75, 0.08), 0.5)
	_box(st, Vector3(2.4, 0.012, 1.7), Vector3(0, 0.006, 0), mat, false)
	_box(st, Vector3(2.4, 0.014, 0.05), Vector3(0, 0.008, 0.85), edge, false)
	_box(st, Vector3(2.4, 0.014, 0.05), Vector3(0, 0.008, -0.85), edge, false)
	_box(st, Vector3(2.40, 0.06, 1.30), Vector3(0, 0.80, 0), top)
	for lx in [-1.08, 1.08]:
		for lz in [-0.54, 0.54]:
			_box(st, Vector3(0.06, 0.78, 0.06), Vector3(float(lx), 0.39, float(lz)), leg, false)
	_box(st, Vector3(0.50, 0.32, 0.03), Vector3(-0.58, 1.20, -0.92), _emit(Color(0.05, 0.16, 0.22), 1.6), false)
	_box(st, Vector3(0.06, 0.32, 0.06), Vector3(-0.58, 1.02, -0.92), leg, false)
	_box(st, Vector3(0.60, 0.05, 0.40), Vector3(0.30, 0.86, 0.05), _pbr(Color(0.35, 0.40, 0.46), 0.3, 0.5), false)
	_manual_label = _label(st, "MANUAL HOLD · visible 0/10\nMODEL COUNT 0 · positions not exported",
		Vector3(0, 1.75, 0), 16, 0.0022, Color(1.0, 0.82, 0.30), false)
	_manual_label.width = 3.0

# ---------------------------------------------------------------------------
# Package cartons
# ---------------------------------------------------------------------------

func _pkg_mat(color: String) -> Material:
	if not _pkg_mats.has(color):
		var m := _pbr(COLORS.get(color, Color(0.6, 0.7, 0.8)), 0.25, 0.28)
		m.clearcoat_enabled = true
		m.clearcoat = 0.5
		_pkg_mats[color] = m
	return _pkg_mats[color]

func _carton(id: int, package: Dictionary) -> Node3D:
	if _pkg_nodes.has(id):
		return _pkg_nodes[id]
	var c := Node3D.new()
	c.name = "pkg_%d" % id
	_world.add_child(c)
	var size := _package_visual_size(package)
	_pkg_sizes[id] = size
	var pm := BoxMesh.new()
	pm.size = size
	var body := _add(c, pm, Vector3.ZERO, _pkg_mat("GREEN"))
	body.name = "PackageBody"
	body.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	var top := _box(c, Vector3(size.x + 0.006, 0.018, size.z + 0.006),
		Vector3(0, size.y * 0.5, 0), _pbr(Color(0.74, 0.67, 0.52), 0.05, 0.72), false)
	top.name = "PackageTop"
	var label := _label(c, "#%d" % id, Vector3(0, size.y * 0.5 + 0.022, 0),
		18, 0.0020, Color(0.96, 0.97, 0.99, 0.98))
	label.name = "PackageLabel"
	_pkg_nodes[id] = c
	return c

func _package_visual_size(package: Dictionary) -> Vector3:
	var length_m := clampf(float(package.get("l_cm", 30)) * 0.01, 0.12, 0.46)
	var width_m := clampf(float(package.get("w_cm", 30)) * 0.01, 0.10, 0.42)
	var height_m := clampf(float(package.get("h_cm", 24)) * 0.01, 0.08, 0.36)
	return Vector3(width_m, height_m, length_m)

func _set_carton_size(carton: Node3D, size: Vector3) -> void:
	var body := carton.get_node_or_null("PackageBody") as MeshInstance3D
	if body != null and body.mesh is BoxMesh:
		var body_mesh := body.mesh as BoxMesh
		body_mesh.size = size
	var top := carton.get_node_or_null("PackageTop") as MeshInstance3D
	if top != null and top.mesh is BoxMesh:
		var top_mesh := top.mesh as BoxMesh
		top_mesh.size = Vector3(size.x + 0.006, 0.018, size.z + 0.006)
		top.position.y = size.y * 0.5
	var label := carton.get_node_or_null("PackageLabel") as Label3D
	if label != null:
		label.position.y = size.y * 0.5 + 0.022

func _lane_slot_position(slot: int, center: Vector3, size: Vector3) -> Vector3:
	var row := floori(float(slot) / 2.0)
	var col := slot % 2
	return Vector3(
		center.x + LANE_SLOT_X_BACK - float(row) * LANE_SLOT_STEP_X,
		LANE_TOP + size.y * 0.5,
		center.z - LANE_SLOT_STEP_Z * 0.5 + float(col) * LANE_SLOT_STEP_Z
	)

func _cargo_slot_position(slot: int, size: Vector3) -> Vector3:
	var layer := floori(float(slot) / 2.0)
	var col := slot % 2
	return Vector3(
		-0.25 + float(col) * CARGO_SLOT_X_STEP,
		AMR_DECK_TOP + size.y * 0.5 + float(layer) * CARGO_LAYER_STEP,
		0.0
	)

func _reject_slot_position(slot: int, size: Vector3) -> Vector3:
	var row := floori(float(slot) / 5.0)
	var col := slot % 5
	return Vector3(
		-0.88 + float(col) * 0.44,
		REJECT_BASE_TOP + size.y * 0.5,
		-0.25 + float(row) * 0.50
	)

func _manual_slot_position(slot: int, size: Vector3) -> Vector3:
	var row := floori(float(slot) / 5.0)
	var col := slot % 5
	return Vector3(
		-0.96 + float(col) * MANUAL_SLOT_STEP_X,
		MANUAL_TABLE_TOP + size.y * 0.5,
		-0.25 + float(row) * MANUAL_SLOT_STEP_Z
	)

func _belt_z_from_x_mm(x_mm: float) -> float:
	return MAIN_Z1 - clampf(x_mm, 0.0, BELT_X_MM_MAX) / BELT_X_MM_MAX * FEED_BELT_LENGTH_M

# ---------------------------------------------------------------------------
# State application (C-model row -> 3D objects)
# ---------------------------------------------------------------------------

func apply_row(r: Dictionary, idx: int = -1) -> void:
	if _fa_active:
		return   # fixture rows never reach the scene while the four-arm twin owns it
	_row = r
	if idx >= 0:
		_idx = idx   # display/summary row index only; no model/safety effect
	_stopped = bool(r.get("stopped", false))
	_completed = int(r.get("completed", 0))
	var zones: Dictionary = r.get("zones", {})
	_pkg_meta.clear()
	var reject_ids: Array[int] = []
	var manual_ids: Array[int] = []
	var reject_reason_counts := {"QUALITY_REJECT": 0, "ID_TRACEABILITY_QUARANTINE": 0,
		"INSPECTION_HOLD": 0, "SENSOR_FAULT_HOLD": 0, "STALE_DATA_HOLD": 0}

	# colour cartons by fixture data
	for pk in r.get("packages", []):
		var id := int(pk["id"])
		var size := _package_visual_size(pk)
		var c := _carton(id, pk)
		_pkg_sizes[id] = size
		_set_carton_size(c, size)
		var colr: String = str(pk.get("color", "GREEN"))
		_pkg_meta[id] = {
			"zone": int(pk.get("zone", -1)), "loc": str(pk.get("loc", "BELT")),
			"color": colr, "decision": str(pk.get("decision", "PENDING")),
			"reason": str(pk.get("reason", "NONE")),
			"sensor_source": str(pk.get("sensor_source", "UNSPECIFIED")),
			"sensors": pk.get("sensors", {}).duplicate(true), "size": size,
		}
		if str(pk.get("loc", "")) == "REJECT":
			reject_ids.append(id)
			var reason := str(pk.get("reason", ""))
			if reject_reason_counts.has(reason):
				reject_reason_counts[reason] += 1
		elif str(pk.get("loc", "")) == "MANUAL":
			manual_ids.append(id)
		# colour the body
		for child in c.get_children():
			if child is MeshInstance3D and child.name.begins_with("pkg") == false and child is Label3D == false:
				child.material_override = _pkg_mat(colr)
				break
	reject_ids.sort()
	manual_ids.sort()
	if _reject_label != null:
		_reject_label.text = "SHARED REJECT BUFFER · %d/%d\nQUALITY %d · ID %d · HOLD %d" % [
			reject_ids.size(), REJECT_CAP, reject_reason_counts["QUALITY_REJECT"],
			reject_reason_counts["ID_TRACEABILITY_QUARANTINE"],
			reject_reason_counts["INSPECTION_HOLD"] + reject_reason_counts["SENSOR_FAULT_HOLD"]
				+ reject_reason_counts["STALE_DATA_HOLD"]]
	if _manual_label != null:
		var model_manual_count := int(r.get("manual", 0))
		var position_status := "FIXTURE LOCATIONS" if not manual_ids.is_empty() else (
			"positions not exported" if model_manual_count > 0 else "no routed packages")
		_manual_label.text = "MANUAL HOLD · visible %d/%d\nMODEL COUNT %d · %s" % [
			mini(manual_ids.size(), MANUAL_CAP), MANUAL_CAP, model_manual_count, position_status]
	# hide all held packages, then place them
	var c: Node3D
	for id in _pkg_nodes:
		c = _pkg_nodes[id]
		# detach from any gripper/amr back to the world root
		_reparent(c, _world)
		c.visible = false
	for rob in _robots:
		var held: MeshInstance3D = rob["held"]
		held.visible = false

	# handle each package's physical placement
	for id in _pkg_nodes:
		if not _pkg_meta.has(id):
			continue
		var meta = _pkg_meta[id]
		var loc: String = meta["loc"]
		var z: int = meta["zone"]
		c = _pkg_nodes[id]
		c.visible = true
		if loc == "HAND" and z >= 0 and z < NZ:
			var rob: Dictionary = _robots[z]
			var held: MeshInstance3D = rob["held"]
			held.visible = true
			held.material_override = _pkg_mat(meta["color"])
			if held.mesh is BoxMesh:
				var held_mesh := held.mesh as BoxMesh
				held_mesh.size = meta["size"]
			c.visible = false
		elif loc == "CARGO" and z >= 0 and z < NZ:
			var slots: Array = []
			for id2 in _pkg_nodes:
				if _pkg_meta.has(id2) and _pkg_meta[id2]["loc"] == "CARGO" and _pkg_meta[id2]["zone"] == z:
					slots.append(id2)
			slots.sort()
			var k := slots.find(id)
			var amr: Node3D = _amrs[z]
			_reparent(c, amr)
			c.rotation = Vector3.ZERO
			c.position = _cargo_slot_position(k, meta["size"])
			c.visible = true
		elif loc == "LANE" and z >= 0 and z < NZ:
			var slots2: Array = []
			for id2 in _pkg_nodes:
				if _pkg_meta.has(id2) and _pkg_meta[id2]["loc"] == "LANE" and _pkg_meta[id2]["zone"] == z:
					slots2.append(id2)
			slots2.sort()
			var k2 := slots2.find(id)
			var lp: Vector3 = LANE_XYZ[z]
			c.rotation = Vector3(0, PI * 0.5, 0)
			c.position = _lane_slot_position(k2, lp, meta["size"])
			c.visible = true
		elif loc == "REJECT":
			var slot: int = reject_ids.find(id)
			if _reject_buffer != null and slot >= 0:
				_reparent(c, _reject_buffer)
				c.rotation = Vector3.ZERO
				c.position = _reject_slot_position(slot, meta["size"])
				c.visible = true
			else:
				c.visible = false
		elif loc == "MANUAL":
			var manual_slot: int = manual_ids.find(id)
			if _manual_buffer != null and manual_slot >= 0 and manual_slot < MANUAL_CAP:
				_reparent(c, _manual_buffer)
				c.rotation = Vector3.ZERO
				c.position = _manual_slot_position(manual_slot, meta["size"])
				c.visible = true
			else:
				c.visible = false
		else:
			# BELT / DWS on the main PLC line (vertical along Z)
			var xm: float = float(pk_x(id))
			c.rotation = Vector3.ZERO
			if loc == "DWS":
				c.position = Vector3(MAIN_X, BELT_TOP + meta["size"].y * 0.5, DWS_Z)
			else:
				var zz := _belt_z_from_x_mm(xm)
				c.position = Vector3(MAIN_X, BELT_TOP + meta["size"].y * 0.5, zz)
			c.visible = true

	# robot poses
	var rsteps: Array = zones.get("rstep", ["IDLE", "IDLE", "IDLE", "IDLE"])
	for z in range(NZ):
		var step: String = str(rsteps[z])
		var holding := false
		for id in _pkg_nodes:
			if _pkg_meta.has(id) and _pkg_meta[id]["loc"] == "HAND" and _pkg_meta[id]["zone"] == z:
				holding = true
		_set_robot_target(z, step, holding)

	# DWS beam
	var dws_step: String = str(r.get("dws_step", "IDLE"))
	_dws_beam.visible = dws_step != "IDLE"
	if _dws_beam.visible:
		var tint := Color(0.30, 0.90, 1.0)
		if dws_step in ["WEIGHING", "WEIGHT_STABLE"]:
			tint = Color(0.3, 1.0, 0.6)
		_dws_beam.material_override = _emit(tint, 3.0)
	if _plc_screen != null:
		_plc_screen.text = "VIRTUAL PLC\n%s · FIXTURE" % ("SIMULATED SAFE_STOP" if _stopped else "SIMULATED RUN")

	# AMR state labels reflect fixture state
	var amr_states: Array = zones.get("amr", ["DOCKED", "DOCKED", "DOCKED", "DOCKED"])
	for z in range(NZ):
		var st: String = str(amr_states[z])
		# AMR body colour is the zone/box colour (set at build time, req. 5).
		# The fixture provides categorical state, not vehicle coordinates. Keep
		# the small offset as a state cue; do not imply measured route progress.
		var amr: Node3D = _amrs[z]
		amr.position = AMR_XYZ[z] + Vector3(_amr_offset(st), 0, 0)
		_update_amr_label(amr, st)

	# storage zone delivered counts
	var delivered: Array = zones.get("delivered", [0, 0, 0, 0])
	for z in range(NZ):
		_update_store_label(z, int(delivered[z]))

	_refresh_ui()

func _reparent(n: Node, p: Node) -> void:
	if n.get_parent() != null and n.get_parent() != p:
		n.get_parent().remove_child(n)
	if n.get_parent() != p:
		p.add_child(n)

func pk_x(id: int) -> float:
	for pk in _row.get("packages", []):
		if int(pk["id"]) == id:
			return float(pk.get("x_mm", 0.0))
	return 0.0

func _set_robot_target(z: int, step: String, holding: bool) -> void:
	var pose := _pose_for(step, holding)
	_arm_move[z] = pose["t"]
	# if holding, show the package
	var rob: Dictionary = _robots[z]

func _pose_for(step: String, holding: bool) -> Dictionary:
	if holding:
		if step in ["ROBOT_PLACE", "DESTINATION_VERIFY"]:
			return _pose(0.0, PLACE_R, DOCK_Y, 0.97)
		return _pose(0.0, PLACE_R, 1.45, 0.97)   # transfer toward dock holding the carton
	match step:
		"IDLE":
			return _pose(30.0, 0.9, 1.55, 0.55)
		"ROBOT_APPROACH":
			return _pose(180.0, PICK_R, 1.15, 0.12)
		"ROBOT_GRIP":
			return _pose(180.0, PICK_R, GRAB_Y, 0.97)
		"ROBOT_LIFT":
			return _pose(180.0, PICK_R, 1.55, 0.97)
		"ROBOT_TRANSFER":
			return _pose(0.0, PLACE_R, 1.45, 0.97)
		"ROBOT_PLACE":
			return _pose(0.0, PLACE_R, DOCK_Y, 0.97)
		"DESTINATION_VERIFY":
			return _pose(0.0, PLACE_R, DOCK_Y, 0.97)
		_:
			return _pose(30.0, 0.9, 1.55, 0.55)

func _pose(yaw: float, r: float, tip_y: float, grip: float) -> Dictionary:
	var s := _ik(r, tip_y)
	return {"t": {"yaw": yaw, "shoulder": s[0], "elbow": s[1], "wrist": s[2], "grip": grip}}

func _ik(r: float, tip_y: float) -> Array:
	var dy := (tip_y + TOOL_LEN) - H0
	var d := clampf(sqrt(r * r + dy * dy), absf(L1 - L2) + 0.02, L1 + L2 - 0.02)
	var phi := atan2(r, dy)
	var alpha := acos(clampf((L1 * L1 + d * d - L2 * L2) / (2.0 * L1 * d), -1.0, 1.0))
	var beta := acos(clampf((L1 * L1 + L2 * L2 - d * d) / (2.0 * L1 * L2), -1.0, 1.0))
	var a1 := rad_to_deg(phi - alpha)
	var e := rad_to_deg(PI - beta)
	return [a1, e, 180.0 - a1 - e]

func _tick_arms(dt: float) -> void:
	if _fa_active or _stopped:
		return   # four-arm mode applies poses instantly (no tween over unobserved movement)
	var spd := 8.0
	var snap := not autoplay
	for z in range(NZ):
		if not _robots.size() > z:
			continue
		var rob: Dictionary = _robots[z]
		var tgt: Dictionary = _arm_move.get(z, {"yaw": 30.0, "shoulder": 40.0, "elbow": 80.0, "wrist": 60.0, "grip": 0.55})
		var t: Node3D = rob["turret"]
		var sh: Node3D = rob["shoulder"]
		var eb: Node3D = rob["elbow"]
		var w: Node3D = rob["wrist"]
		if snap:
			t.rotation_degrees.y = tgt["yaw"]
			sh.rotation_degrees.x = tgt["shoulder"]
			eb.rotation_degrees.x = tgt["elbow"]
			w.rotation_degrees.x = tgt["wrist"]
			var gripc: float = -0.21 - tgt["grip"] * 0.30
			rob["fL"].position.x = gripc
			rob["fR"].position.x = -gripc
			continue
		t.rotation_degrees.y = _toward(t.rotation_degrees.y, tgt["yaw"], spd * dt)
		sh.rotation_degrees.x = _toward(sh.rotation_degrees.x, tgt["shoulder"], spd * dt)
		eb.rotation_degrees.x = _toward(eb.rotation_degrees.x, tgt["elbow"], spd * dt)
		w.rotation_degrees.x = _toward(w.rotation_degrees.x, tgt["wrist"], spd * dt)
		var grip: float = _toward(rob["fL"].position.x, -0.21 - tgt["grip"] * 0.30, spd * dt * 0.5)
		rob["fL"].position.x = grip
		rob["fR"].position.x = -grip

func _tick_conveyors(dt: float) -> void:
	if _fa_active or not autoplay or _stopped or _replay_done:
		return
	var has_belt_load := false
	for pk in _row.get("packages", []):
		if str(pk.get("loc", "")) in ["BELT", "DWS", "LANE"]:
			has_belt_load = true
			break
	if not has_belt_load:
		return
	for i in range(_conveyor_rollers.size()):
		var roller := _conveyor_rollers[i]
		if is_instance_valid(roller):
			roller.rotate_object_local(Vector3.UP, dt * 8.0)

func _toward(cur: float, tgt: float, max_d: float) -> float:
	var d := tgt - cur
	if absf(d) <= max_d:
		return tgt
	return cur + signf(d) * max_d

func _amr_offset(st: String) -> float:
	# Categorical-state cue only; pipeline-3 does not expose AMR position.
	match st:
		"DELIVERING":
			return 0.60
		"RETURNING":
			return -0.12
		_:
			return 0.0

func _update_amr_label(amr: Node3D, st: String) -> void:
	for child in amr.get_children():
		if child is Label3D and child.text.begins_with("AMR"):
			child.text = "AMR — %s" % AMR_STATE_LABEL.get(st, st)
			if st == "DELIVERING" or st == "RETURNING":
				child.modulate = Color(1.0, 0.85, 0.4)
			else:
				child.modulate = Color(0.9, 0.95, 1.0)

func _update_store_label(z: int, delivered: int) -> void:
	if z < _stores.size():
		var rack: Node3D = _stores[z]
		for child in rack.get_children():
			if child is Label3D and child.text.begins_with("STORAGE"):
				# Short zone marker only; the delivered count lives in the
				# cockpit panel. Rebuild from a stable prefix (no growth).
				child.text = "STORAGE %s" % ZONE_NAME[z]
				break

# ---------------------------------------------------------------------------
# UI refresh
# ---------------------------------------------------------------------------

func _refresh_ui() -> void:
	# Current fixture row/time is shown in the cockpit panel (never invented).
	_src.text = "SOURCE: FIXTURE (pipeline-3 · SIMULATED) | row=%d t=%dms" % [
		_idx, int(_row.get("t_ms", 0))]
	if _stopped:
		_prot.text = "PROTECTIVE: SIMULATED SAFE_STOP (frozen)"
		_prot.add_theme_color_override("font_color", Color(0.94, 0.32, 0.30))
		_recov.text = "  RECOVERY_REQUIRED — operator approval interface does not exist"
	else:
		if _cockpit_mode == "FIXTURE":
			_prot.text = "PROTECTIVE: NORMAL"
			_prot.add_theme_color_override("font_color", Color(0.24, 0.82, 0.52))
		else:
			# Cockpit is in LIVE mode: this page only plays the FIXTURE trace, so its
			# simulated state must not look like the live protective state.
			_prot.text = "PROTECTIVE (FIXTURE SIM): NORMAL · live: " + _cockpit_protective
			_prot.add_theme_color_override("font_color", Color(0.98, 0.72, 0.22))
		_recov.text = ""

	_dws_step.text = "DWS step: " + str(_row.get("dws_step", "IDLE"))
	var zones: Dictionary = _row.get("zones", {})
	var c: Array = zones.get("cnt", [0, 0, 0, 0])
	_cnt.text = "Zones R/B/G/Y: %s/%s/%s/%s · MAN=%s REJ=%s INT=%s | completed=%d | ids=%d" % [
		c[0], c[1], c[2], c[3],
		_row.get("manual", 0), _row.get("reject", 0), _row.get("interrupted", 0),
		_completed, int(_row.get("ids", 0))]

	var lines: Array = ["id | loc | zone | color | dest | ID / weight / deformation | decision reason | source"]
	var ids := []
	for pk in _row.get("packages", []):
		ids.append(int(pk["id"]))
	ids.sort()
	for id in ids:
		for pk in _row.get("packages", []):
			if int(pk["id"]) == id:
				var zlab = ZONE_NAME[int(pk["zone"])] if int(pk.get("zone", -1)) >= 0 else "—"
				var sensors: Dictionary = pk.get("sensors", {})
				var id_sample: Dictionary = sensors.get("id", {})
				var weight_sample: Dictionary = sensors.get("weight", {})
				var deformation_sample: Dictionary = sensors.get("deformation", {})
				var checks := "ID:%s W:%s D:%s" % [
					str(id_sample.get("status", "MISSING")),
					str(weight_sample.get("status", "MISSING")),
					str(deformation_sample.get("status", "MISSING")),
				]
				lines.append("%d | %s | %s | %s | %s | %s | %s | %s" % [
					id, STAGE_LABEL.get(str(pk["loc"]), pk["loc"]), zlab,
					pk["color"], pk["dest"], checks, str(pk.get("reason", "NONE")),
					str(pk.get("sensor_source", "UNSPECIFIED")),
				])
	if lines.size() == 1:
		lines.append("(none — cell empty)")
	lines.append("")
	lines.append("All motion = SIMULATED / DERIVED FROM PROCESS STATE (C trace).")
	_pk_tx.text = "\n".join(lines)

	var zl: Array = []
	var amr_states: Array = zones.get("amr", ["DOCKED", "DOCKED", "DOCKED", "DOCKED"])
	var rsteps: Array = zones.get("rstep", ["IDLE", "IDLE", "IDLE", "IDLE"])
	for z in range(NZ):
		zl.append("%s  robot=%s  AMR=%s" % [ZONE_NAME[z], rsteps[z], AMR_STATE_LABEL.get(str(amr_states[z]), amr_states[z])])
	zl.append("")
	zl.append("AMR vehicles are FIXTURE/SIMULATED (no live interface).")
	_fleet_tx.text = "\n".join(zl)

	var ai: Array = []
	ai.append("[INFO] Provider: NOT_CONFIGURED — offline rule-based advisory, no trained ML.")
	if int(_row.get("interrupted", 0)) > 0:
		ai.append("[RECOVERY] %d package(s) interrupted by protective stop → manual inspection required." % int(_row.get("interrupted", 0)))
	if _stopped:
		ai.append("[BLOCKER] Cell frozen. Real QNX recovery + operator-approval interface does not exist.")
	if _replay_done:
		ai.append("[OK] Batch complete: %d packages routed to 4 zones / manual / reject." % _completed)
	_ai.text = "\n".join(ai)

	var manual_visible := 0
	for pk in _row.get("packages", []):
		if str(pk.get("loc", "")) == "MANUAL":
			manual_visible += 1
	_iot.text = ("pipeline3: NOT_CONFIGURED | Dispatch source: FIXTURE\n"
		+ "Device / PLC / sensor I/O: NOT_CONFIGURED · no live telemetry\n"
		+ "QNX Hypervisor: NOT_CONFIGURED\n"
		+ "Motion: SIMULATED / fixture-derived; no physical control path\n"
		+ "Manual model count: %d · fixture package positions: %d" % [
			int(_row.get("manual", 0)), manual_visible])

	state_updated.emit(summary())

func _set_view(name: String, instant: bool = false) -> void:
	if not VIEWS.has(name):
		return
	var v: Dictionary = VIEWS[name]
	var az := deg_to_rad(v["az"])
	var el := deg_to_rad(v["el"])
	var dist: float = v["dist"]
	var tgt: Vector3 = v["tgt"]
	var off := Vector3(cos(el) * sin(az), sin(el), cos(el) * cos(az)) * dist
	_cam.position = tgt + off
	_cam.look_at(tgt, Vector3.UP)
	var show_bins := BIN_LABEL_VIEWS.has(name)
	# In a ZONE_* view only that zone's bin tag is shown (labels are 2 per bin, zone order).
	var only_zone := {"ZONE_RED": 0, "ZONE_BLUE": 1, "ZONE_GREEN": 2, "ZONE_YELLOW": 3}
	for i in range(_bin_labels.size()):
		_bin_labels[i].visible = show_bins and (not only_zone.has(name) or (i >> 1) == int(only_zone[name]))

func _strobe_siren() -> void:
	if _is_headless or _siren_lamp == null or not _siren_lamp.is_inside_tree():
		return
	var ph := (sin(_anim_t * 10.0) + 1.0) * 0.5
	var hot := Color(1.0, 0.15 + 0.50 * ph, 0.10)
	_siren_lamp.material_override = _emit(hot, 2.0 + 4.0 * ph)


# ---------------------------------------------------------------------------
# Four-arm twin mode (live + replay share ONE canonical state: FourArmTwinState)
# ---------------------------------------------------------------------------
const FA_NEUTRAL_COL := Color(0.62, 0.66, 0.72, 0.92)
const FA_ID_COL := Color(0.96, 0.97, 0.99, 0.98)
const FA_TONE := {
	"OBSERVED": Color(0.40, 0.72, 1.00), "RECORDED": Color(0.40, 0.72, 1.00), "HELD": Color(0.55, 0.78, 0.95),
	"STALE": Color(0.98, 0.72, 0.22), "HELD_BOUNDARY": Color(0.98, 0.72, 0.22),
	"INVALID": Color(0.94, 0.32, 0.30), "UNSUPPORTED": Color(0.94, 0.32, 0.30),
	"UNAVAILABLE": Color(0.62, 0.66, 0.72), "NOT_AVAILABLE": Color(0.62, 0.66, 0.72), "NOT_RECORDED": Color(0.62, 0.66, 0.72),
}
var _fa_active := false
var _fa_mode := "FIXTURE"                 # FIXTURE | LIVE | REPLAY | NONE
var _fa_replay_lock := false
var _fa_state: Dictionary = {}            # last applied canonical state = readback
var _fa_root: Node3D
var _fa_labels: Array = []                # Label3D per zone (status)
var _fa_veils: Array = []                 # MeshInstance3D per zone (no values / stale / boundary)
var _fa_lane: Array = []                  # per zone: carton POOL for the buffer lane (identity-keyed, see _fa_set_stack)
var _fa_cargo: Array = []                 # per zone: carton POOL for the AMR cargo bay (identity-keyed)
var _fa_id_plans: Array = [{}, {}, {}, {}]  # per zone: {lane: plan, cargo: plan} last applied (FourArmTwinState.identity_plan)
var _fa_banner: Label3D
var _fa_held_label: Array = []            # per zone Label3D child of the held carton
var _fa_mat_anon: StandardMaterial3D
var _fa_rejected := 0                     # live updates refused while replay-locked

func four_arm_mode() -> String:
	return _fa_mode if _fa_active else "FIXTURE"

func four_arm_applied() -> Dictionary:
	return _fa_state

func four_arm_rejected_live_updates() -> int:
	return _fa_rejected

func _fa_ensure_nodes() -> void:
	if _fa_root != null or _world == null or _robots.size() < NZ:
		return
	_fa_root = Node3D.new()
	_fa_root.name = "FourArmTwin"
	_world.add_child(_fa_root)
	_fa_mat_anon = _pbr(Color(0.60, 0.62, 0.66), 0.05, 0.75)
	for z in range(NZ):
		var lab := _label(_fa_root, "", Vector3(ROBOT_XYZ[z].x, 2.95, ROBOT_XYZ[z].z), 26, 0.0032, FA_NEUTRAL_COL, true)
		_fa_labels.append(lab)
		var veil := MeshInstance3D.new()
		var vm := BoxMesh.new()
		vm.size = Vector3(4.2, 2.6, 2.7)
		veil.mesh = vm
		var vmat := StandardMaterial3D.new()
		vmat.albedo_color = Color(0.55, 0.58, 0.64, 0.22)
		vmat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		vmat.cull_mode = BaseMaterial3D.CULL_DISABLED
		veil.material_override = vmat
		veil.position = Vector3(ROBOT_XYZ[z].x + 0.9, 1.3, ROBOT_XYZ[z].z)
		veil.visible = false
		veil.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_fa_root.add_child(veil)
		_fa_veils.append(veil)
		_fa_lane.append([])
		_fa_cargo.append([])
		var hl := _label(_robots[z]["held"], "", Vector3(0, 0.30, 0), 18, 0.0020, Color(0.96, 0.97, 0.99, 0.98), true)
		_fa_held_label.append(hl)
	_fa_banner = _label(_fa_root, "", Vector3(3.0, 4.1, 0.0), 30, 0.0040, Color(0.98, 0.78, 0.30), true)

func _fa_anon_box(parent: Node, size: Vector3) -> MeshInstance3D:
	var m := BoxMesh.new()
	m.size = size
	var mi := MeshInstance3D.new()
	mi.mesh = m
	mi.material_override = _fa_mat_anon
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	parent.add_child(mi)
	return mi

## A pooled four-arm carton: box + compact id label ("PackageLabel", same name/style as the fixture cartons).  Created FREE (hidden, no identity).
func _fa_new_carton(parent: Node, kind: String, z: int, pool_idx: int, size: Vector3) -> MeshInstance3D:
	var mi := _fa_anon_box(parent, size)
	mi.name = "FACarton_%s_%s_%d" % [kind, FourArmTwinState.ZONES[z], pool_idx]
	var lab := _label(mi, "", Vector3(0, size.y * 0.5 + 0.05, 0), 14, 0.0016, FA_ID_COL, true)
	lab.name = "PackageLabel"
	mi.set_meta("fa_kind", kind)
	mi.set_meta("fa_zone", FourArmTwinState.ZONES[z])
	mi.set_meta("fa_zone_index", z)
	_fa_release_carton(mi)
	return mi

## FREE state: hidden, no key, no identity, no label text.  A released carton can never leak its old id into the next assignment.
func _fa_release_carton(b: MeshInstance3D) -> void:
	b.visible = false
	b.set_meta("fa_key", "")
	b.set_meta("fa_slot", -1)
	b.set_meta("fa_package_id", -1)
	b.set_meta("fa_identity", "FREE")
	b.set_meta("fa_flag", "")
	var l := b.get_node_or_null("PackageLabel") as Label3D
	if l != null:
		l.text = ""

func _fa_assign_carton(b: MeshInstance3D, slot: int, key: String, pid: int, dup: bool) -> void:
	b.set_meta("fa_slot", slot)
	b.set_meta("fa_key", key)
	b.set_meta("fa_package_id", pid)                                   # -1 = identity unavailable (never a guessed id)
	b.set_meta("fa_identity", "KNOWN" if pid >= 0 else "UNAVAILABLE")
	b.set_meta("fa_flag", "DUPLICATE" if (dup and pid >= 0) else "")
	var l := b.get_node_or_null("PackageLabel") as Label3D
	if l != null:
		if pid < 0:
			l.text = "ID n/a"
			l.modulate = FA_NEUTRAL_COL
		elif dup:
			l.text = "#%d dup" % pid
			l.modulate = Color(0.98, 0.72, 0.22)
		else:
			l.text = "#%d" % pid
			l.modulate = FA_ID_COL

func _fa_hide_fixture_objects() -> void:
	for id in _pkg_nodes:
		(_pkg_nodes[id] as Node3D).visible = false
	for rob in _robots:
		(rob["held"] as MeshInstance3D).visible = false
	if _dws_beam != null:
		_dws_beam.visible = false
	if _reject_label != null:
		_reject_label.text = "SHARED REJECT BUFFER · not part of the four-arm contract"
	if _manual_label != null:
		_manual_label.text = "MANUAL HOLD · not part of the four-arm contract"
	if _plc_screen != null:
		_plc_screen.text = "VIRTUAL PLC\nFOUR-ARM TWIN · SIMULATED"

## Switch to four-arm mode: fixture playback stops and its objects are hidden (never mixed with live/replay data).
func enter_four_arm_mode() -> void:
	if _world == null or _robots.size() < NZ:
		return
	_fa_ensure_nodes()
	_fa_active = true
	autoplay = false
	if _fa_mode == "FIXTURE":
		_fa_mode = "NONE"
	_fa_hide_fixture_objects()
	if _fa_state.is_empty():
		_fa_apply(FourArmTwinState.none_state(FourArmTwinState.MODE_LIVE, "NOT_POLLED", "no four-arm state received yet"), "NONE")

## Back to the offline fixture playback (labelled FIXTURE; the applied four-arm state is dropped, not kept in the background).
func leave_four_arm_mode() -> void:
	_fa_active = false
	_fa_mode = "FIXTURE"
	_fa_replay_lock = false
	_fa_state = {}
	_fa_clear_cartons()                        # cargo cartons are children of the shared AMR nodes: hiding _fa_root alone leaves them visible
	if _fa_root != null:
		_fa_root.visible = false
	autoplay = true
	if not rows.is_empty():
		apply_row(rows[_idx])

## Explicit ownership.  begin_replay(): replay REPLACES live; live updates are refused until end_replay().
func begin_replay() -> void:
	enter_four_arm_mode()
	_fa_replay_lock = true
	_fa_mode = "REPLAY"

func end_replay() -> void:
	_fa_replay_lock = false
	_fa_mode = "NONE"
	_fa_state = {}
	_fa_apply(FourArmTwinState.none_state(FourArmTwinState.MODE_LIVE, "NOT_POLLED", "replay ended: waiting for the next live four-arm state"), "NONE")

## The ONLY entry for four-arm data.  `state` must be a FourArmTwinState dictionary.  Returns false if it was refused.
func apply_four_arm_state(state: Dictionary) -> bool:
	if str(state.get("schema", "")) != FourArmTwinState.SCHEMA or not (state.get("arms", null) is Array) or (state["arms"] as Array).size() != 4:
		return false      # not the canonical contract: refused, nothing drawn
	var mode := str(state.get("mode", ""))
	if mode != FourArmTwinState.MODE_LIVE and mode != FourArmTwinState.MODE_REPLAY:
		return false
	if mode == FourArmTwinState.MODE_LIVE and _fa_replay_lock:
		_fa_rejected += 1
		return false      # replay owns the scene: live data must not leak into a historical view
	if mode == FourArmTwinState.MODE_REPLAY and not _fa_replay_lock:
		return false      # a replay state is accepted only after begin_replay()
	if not _fa_active:
		enter_four_arm_mode()
	if not _fa_state.is_empty() and str(state.get("key", "")) == str(_fa_state.get("key", "#")) and str(_fa_state.get("mode", "")) == mode:
		return true       # identical content: nothing to redraw
	_fa_apply(state, mode)
	return true

func _fa_apply(state: Dictionary, mode: String) -> void:
	_fa_ensure_nodes()
	if _fa_root == null:
		return
	_fa_root.visible = true
	_fa_mode = mode
	_fa_state = state
	_fa_hide_fixture_objects()
	var arms: Array = state.get("arms", [])
	for z in range(NZ):
		var a: Dictionary = arms[z]
		var cls := str(a.get("state_class", "NOT_RECORDED"))
		var has_v := bool(a.get("has_values", false))
		var tone: Color = FA_TONE.get(cls, FA_NEUTRAL_COL)
		var rob: Dictionary = _robots[z]
		var held: MeshInstance3D = rob["held"]
		held.visible = false
		(_fa_held_label[z] as Label3D).text = ""
		if has_v:
			_fa_set_pose_now(z, _pose_for(str(a.get("step", "IDLE")), a.get("hand_package_id", null) != null)["t"])
			if a.get("hand_package_id", null) != null:
				held.visible = true
				held.material_override = _fa_mat_anon
				if held.mesh is BoxMesh:
					(held.mesh as BoxMesh).size = Vector3(PKG, 0.30, PKG)
				(_fa_held_label[z] as Label3D).text = "#%d (colour not carried)" % int(a["hand_package_id"])
			var lane_plan := FourArmTwinState.identity_plan(a.get("lane_ids", null), int(a.get("lane_len", 0)))
			var cargo_plan := FourArmTwinState.identity_plan(a.get("cargo_ids", null), int(a.get("amr_cargo", 0)))
			_fa_id_plans[z] = {"lane": lane_plan, "cargo": cargo_plan}
			_fa_set_stack(_fa_lane[z], _fa_root, lane_plan, true, z)
			_fa_set_stack(_fa_cargo[z], _amrs[z], cargo_plan, false, z)
			var amr: Node3D = _amrs[z]
			amr.position = AMR_XYZ[z]            # categorical state only: no vehicle position exists in the model
			_update_amr_label(amr, str(a.get("amr_state", "NOT_PRESENT")))
			_update_store_label(z, int(a.get("delivered", 0)))
		else:
			# no values: neutral rest pose carries NO meaning (veil + label say so); no cartons, no held package
			_fa_set_pose_now(z, _pose_for("IDLE", false)["t"])
			_fa_id_plans[z] = {}
			_fa_set_stack(_fa_lane[z], _fa_root, FourArmTwinState.identity_plan(null, 0), true, z)
			_fa_set_stack(_fa_cargo[z], _amrs[z], FourArmTwinState.identity_plan(null, 0), false, z)
		(_fa_veils[z] as MeshInstance3D).visible = (not has_v) or cls in ["STALE", "HELD_BOUNDARY"]
		var lab: Label3D = _fa_labels[z]
		lab.modulate = tone
		lab.text = _fa_arm_text(z, a, cls, has_v)
	_fa_banner.text = str(state.get("banner", ""))
	_fa_banner.modulate = Color(0.98, 0.72, 0.22) if mode == "REPLAY" else Color(0.40, 0.72, 1.00)
	_fa_update_ui(state)
	twin_state_applied.emit(state)

func _fa_arm_text(z: int, a: Dictionary, cls: String, has_v: bool) -> String:
	var head := "%s ARM · %s" % [FourArmTwinState.ZONES[z], cls.replace("_", " ")]
	if not has_v:
		return head + "\nNO DATA — %s\n(pose neutral, no meaning)" % str(a.get("why", "not established"))
	var hand := "none" if a.get("hand_package_id", null) == null else "#%d" % int(a["hand_package_id"])
	var txt := "%s\nstep %s (pose derived from step)\nhand %s · AMR %s\nlane %d · cargo %d · delivered %d" % [head, str(a.get("step", "?")), hand,
		str(a.get("amr_state", "?")).replace("_", " "), int(a.get("lane_len", 0)), int(a.get("amr_cargo", 0)), int(a.get("delivered", 0))]
	var diag: PackedStringArray = []
	for pair in [["lane", "lane_ids", "lane_len"], ["cargo", "cargo_ids", "amr_cargo"]]:
		var pl := FourArmTwinState.identity_plan(a.get(pair[1], null), int(a.get(pair[2], 0)))
		if not (str(pl["status"]) in ["EMPTY", "COMPLETE"]):
			diag.append("%s %s" % [pair[0], str(pl["status"])])
	if diag.size() > 0:
		txt += "\nPACKAGE IDs: " + ", ".join(diag)
	return txt

## Instant pose (no tween): the movement between two observed states was not observed.
func _fa_set_pose_now(z: int, tgt: Dictionary) -> void:
	var rob: Dictionary = _robots[z]
	(rob["turret"] as Node3D).rotation_degrees.y = tgt["yaw"]
	(rob["shoulder"] as Node3D).rotation_degrees.x = tgt["shoulder"]
	(rob["elbow"] as Node3D).rotation_degrees.x = tgt["elbow"]
	(rob["wrist"] as Node3D).rotation_degrees.x = tgt["wrist"]
	var gripc: float = -0.21 - float(tgt["grip"]) * 0.30
	(rob["fL"] as Node3D).position.x = gripc
	(rob["fR"] as Node3D).position.x = -gripc

## Identity-keyed cartons.  `plan` = FourArmTwinState.identity_plan(): exactly plan.count cartons are visible (the COUNT is authoritative);
## slot k carries plan.ids[k] (-1 = identity unavailable, labelled "ID n/a", never a guessed id).
## A carton is matched to a package by KEY ("id:<id>#<n-th occurrence>"), not by slot, so:
##   * an unchanged package keeps the same carton instance (stable identity across repeated updates / queue shifts),
##   * a removed package's carton is RELEASED (hidden, id + label cleared) - its id is never transferred to another carton,
##   * an id change releases the old carton and takes a free one for the new id (only the intended carton changes).
## Unavailable-identity cartons have no id to keep and are keyed by slot ("na:<slot>").  Positions come from the slot only.
func _fa_set_stack(pool: Array, parent: Node, plan: Dictionary, is_lane: bool, z: int) -> void:
	var kind := "lane" if is_lane else "cargo"
	var size := Vector3(PKG, 0.30, PKG)
	var n := int(plan.get("count", 0))
	var ids: Array = plan.get("ids", [])
	var dups: Array = plan.get("dup", [])
	var keys: Array = []
	var occ := {}
	for k in range(n):
		var pid := int(ids[k])
		if pid >= 0:
			var o := int(occ.get(pid, 0))
			occ[pid] = o + 1
			keys.append("id:%d#%d" % [pid, o])
		else:
			keys.append("na:%d" % k)
	var in_use := {}                                  # key -> carton currently showing that key
	for b in pool:
		var bk := str((b as MeshInstance3D).get_meta("fa_key", ""))
		if bk != "" and (b as MeshInstance3D).visible:
			in_use[bk] = b
	var assigned: Array = []
	var taken := {}                                   # instance_id -> true
	for k in range(n):
		var m = in_use.get(keys[k], null)
		assigned.append(m)
		if m != null:
			taken[(m as Node).get_instance_id()] = true
	for b in pool:                                    # every carton not kept for a wanted key is released (identity cleared)
		if not taken.has((b as Node).get_instance_id()):
			_fa_release_carton(b)
	for k in range(n):                                # unmatched slots take the first FREE carton (pool order), else a new one
		if assigned[k] != null:
			continue
		var pick = null
		for b in pool:
			if not taken.has((b as Node).get_instance_id()):
				pick = b
				break
		if pick == null:
			pick = _fa_new_carton(parent, kind, z, pool.size(), size)
			pool.append(pick)
		taken[(pick as Node).get_instance_id()] = true
		assigned[k] = pick
	for k in range(n):
		var c: MeshInstance3D = assigned[k]
		if c.get_parent() != parent:
			_reparent(c, parent)
		c.visible = true
		if is_lane:
			c.rotation = Vector3(0, PI * 0.5, 0)
			c.position = _lane_slot_position(k, LANE_XYZ[z], size)
		else:
			c.rotation = Vector3.ZERO
			c.position = _cargo_slot_position(k, size)
		_fa_assign_carton(c, k, str(keys[k]), int(ids[k]), bool(dups[k]))

## Release every four-arm carton and the held-package label (used when the twin hands the scene back to the fixture playback).
func _fa_clear_cartons() -> void:
	for z in range(_fa_lane.size()):
		for b in (_fa_lane[z] as Array):
			_fa_release_carton(b)
		for b in (_fa_cargo[z] as Array):
			_fa_release_carton(b)
	for hl in _fa_held_label:
		(hl as Label3D).text = ""
	_fa_id_plans = [{}, {}, {}, {}]

## READBACK of what the scene actually shows, taken from the live carton nodes (not from the applied state):
## [{kind, zone, zone_index, slot, package_id (-1 = unavailable), identity (KNOWN|UNAVAILABLE), flag, label, node}], visible cartons only,
## ordered zone -> kind(lane, cargo) -> slot.
func four_arm_cartons() -> Array:
	var out: Array = []
	for z in range(_fa_lane.size()):
		for pool in [_fa_lane[z], _fa_cargo[z]]:
			var rows: Array = []
			for b in (pool as Array):
				var c := b as MeshInstance3D
				if not c.visible:
					continue
				var l := c.get_node_or_null("PackageLabel") as Label3D
				rows.append({"kind": str(c.get_meta("fa_kind", "")), "zone": str(c.get_meta("fa_zone", "")), "zone_index": int(c.get_meta("fa_zone_index", -1)),
					"slot": int(c.get_meta("fa_slot", -1)), "package_id": int(c.get_meta("fa_package_id", -1)), "identity": str(c.get_meta("fa_identity", "")),
					"flag": str(c.get_meta("fa_flag", "")), "label": "" if l == null else l.text, "node": c})
			rows.sort_custom(func(x, y): return int(x["slot"]) < int(y["slot"]))
			out.append_array(rows)
	return out

func _fa_update_ui(state: Dictionary) -> void:
	var rp: Dictionary = state.get("replay", {}) if state.get("replay", null) is Dictionary else {}
	if _src != null:
		_src.text = "SOURCE: " + str(state.get("banner", ""))
		_src.add_theme_color_override("font_color", Color(0.98, 0.72, 0.22) if str(state.get("mode", "")) == "REPLAY" else Color(0.40, 0.72, 1.00))
	if _prot != null:
		_prot.text = "PROTECTIVE: not shown here (the twin has no protective authority)"
		_prot.add_theme_color_override("font_color", Color(0.58, 0.63, 0.70))
	if _recov != null:
		_recov.text = ""
	if _dws_step != null:
		_dws_step.text = "DWS step: %s" % (str(state.get("dws_step", "")) if str(state.get("dws_step", "")) != "" else "NOT AVAILABLE")
	if _cnt != null:
		var parts: PackedStringArray = []
		for a in state.get("arms", []):
			parts.append(str((a as Dictionary).get("delivered", "n/a")) if bool((a as Dictionary).get("has_values", false)) else "n/a")
		_cnt.text = "Delivered R/B/G/Y: %s · position/motion: NOT AVAILABLE (state-based pose)" % " / ".join(parts)
	if _pk_tx != null:
		var lines: Array = ["Four-arm state (lane/cargo package ids are labelled on each carton; \"ID n/a\" = identity unavailable):"]
		for a in state.get("arms", []):
			var ad: Dictionary = a
			lines.append(_fa_arm_text(FourArmTwinState.ZONES.find(str(ad.get("zone", ""))), ad, str(ad.get("state_class", "")), bool(ad.get("has_values", false))).replace("\n", " | "))
		var cons: Dictionary = state.get("legacy_consistency", {}) if state.get("legacy_consistency", null) is Dictionary else {}
		lines.append("")
		lines.append("Scalar-vs-arm check (same snapshot only): %s — %s" % [str(cons.get("status", "UNAVAILABLE")), str(cons.get("reason", ""))])
		if not rp.is_empty():
			lines.append("Replay frame %d/%d · segment %d · held %d frame(s)" % [int(rp.get("frame", 0)), int(rp.get("total", 0)), int(rp.get("segment", 0)), maxi(int(rp.get("frames_since_held", 0)), 0)])
		_pk_tx.text = "\n".join(lines)
	if _fleet_tx != null:
		_fleet_tx.text = "All four arms are rendered from the canonical four-arm state (%s). SIMULATED plant; not a physical robot observation." % str(state.get("mode", ""))
	if _iot != null:
		_iot.text = "Device / PLC / sensor I/O: NOT_CONFIGURED\nProvenance: SIMULATED (native plant via the SIMULATED PLC adapter)\nArm position / motion: NOT AVAILABLE (not in the plant model)"
