extends Node3D

## PulseGuard RT — Phase 2.0 Task 3
## ============================================================================
## Smart Sorting Cell — 3D digital twin (Godot 4.7.2, GL Compatibility).
##
## DATA HONESTY: the motion shown here is driven by a LOCAL deterministic
## production state delivered via apply_state() (C model: src/sorting_plc.h; NO local state machine).  This is a
## MODEL / FIXTURE-driven visual, NOT live QNX telemetry.  No bridge, no
## virtual_cell, no claim of live integration (that is Task 8).
##
## The scene renders one moving package through the real model stages:
## infeed -> detect -> weigh(settle) -> classify -> route -> (robot pick &
## place to A/B/C, or manual inspection lane, or reject chute).  It honours
## SS_SAFE_STOPPED (freeze, no auto-reset) and distinguishes it visually from
## SS_PROCESS_FAULT.

const GOOD := Color(0.240, 0.820, 0.520)
const BAD := Color(0.940, 0.320, 0.300)
const WARN := Color(0.980, 0.720, 0.220)
const NEUTRAL := Color(0.550, 0.600, 0.660)

const C_ROBOT := Color(0.93, 0.36, 0.05)
const C_ROBOT_DK := Color(0.16, 0.17, 0.19)
const C_ALU := Color(0.74, 0.77, 0.80)
const C_STEEL_DK := Color(0.12, 0.14, 0.17)
const C_CAB := Color(0.78, 0.80, 0.82)
const C_HAZARD := Color(0.96, 0.76, 0.05)

# --- conveyor geometry -----------------------------------------------------
const BELT_Z := 1.8
const BELT_Y := 0.82
const BELT_W := 0.70
# belt anchors (x along the line; Y/Z fixed)
const X_ENTRY := -6.2
const X_DETECT := -4.0
const X_WEIGH := -2.0
const X_CLASSIFY := -0.9
const X_TRANSFER := 1.4

# --- destination anchors (3D) ----------------------------------------------
const A_ANCHOR := Vector3(1.5, 0.5, -1.0)
const B_ANCHOR := Vector3(0.25, 0.5, -1.85)
const C_ANCHOR := Vector3(-1.4, 0.5, -1.7)
const MANUAL_ANCHOR := Vector3(2.9, 1.05, 3.35)
const REJECT_ANCHOR := Vector3(4.9, 0.55, 1.8)

const ROBOT_H0 := 0.80
const ROBOT_L1 := 1.05
const ROBOT_L2 := 0.90
const ROBOT_TOOL := 0.55

var _g: Node3D
var _cam: Camera3D
var _key: DirectionalLight3D
var _fill: OmniLight3D
var _wenv: WorldEnvironment

var _m_floor: StandardMaterial3D
var _m_floor_paint: StandardMaterial3D
var _m_robot: StandardMaterial3D
var _m_robot_dk: StandardMaterial3D
var _m_alu: StandardMaterial3D
var _m_black: StandardMaterial3D
var _m_steel: StandardMaterial3D
var _m_steel_dk: StandardMaterial3D
var _m_hazard: StandardMaterial3D
var _m_belt: StandardMaterial3D
var _m_roller: StandardMaterial3D
var _m_cab: StandardMaterial3D
var _m_module: StandardMaterial3D
var _m_module_lt: StandardMaterial3D
var _m_led_off: StandardMaterial3D
var _m_fence_mesh: StandardMaterial3D
var _m_post: StandardMaterial3D
var _m_cable: StandardMaterial3D
var _m_screen: StandardMaterial3D
var _m_plate: StandardMaterial3D
var _m_duct: StandardMaterial3D

var _safety_mat: StandardMaterial3D
var _curtain_mat: StandardMaterial3D
var _lamp_mats: Array = []
var _lamp_cols: Array = [BAD, WARN, GOOD]
var _andon_light: OmniLight3D

# robot chain
var _arm_root: Node3D
var _turret: Node3D
var _shoulder: Node3D
var _elbow: Node3D
var _wrist: Node3D
var _finger_l: Node3D
var _finger_r: Node3D
var _carried: MeshInstance3D

var _joints := {"yaw": 30.0, "shoulder": 45.0, "elbow": 75.0, "wrist": 60.0, "grip": 0.55}
var _jtarget := _joints.duplicate()

# PLC cabinet
var _plc_root: Node3D
var _plc_leds := {}
var _plc_led_cols := {
	"RUN": GOOD, "COMM": Color(0.3, 0.7, 0.98), "IO0": WARN, "IO1": WARN,
	"FAULT": BAD, "SAFESTOP": BAD, "PWR": Color(0.3, 0.7, 0.98),
}
var _plc_step_label: Label3D
var _plc_cycles_label: Label3D
var _plc_dest_label: Label3D

# packages
var _pkg_active: MeshInstance3D
var _pkg_mats := {}
var _delivered := {}          # dest -> MeshInstance3D
var _delivered_count := {}    # dest -> int
var _pkg_pos := Vector3(X_ENTRY, BELT_Y + 0.12, BELT_Z)
var _pkg_target := _pkg_pos
var _pkg_visible := false
var _weigh_beam := {}         # settle progress UI

# model and run
var run: ProductionMirror = ProductionMirror.new()   # READ-ONLY mirror; no local production model
var _data_frozen := false                              # STALE / DISCONNECTED / UNKNOWN: production motion frozen
var _source_label := "UNKNOWN"
var _seed := 20261115
var _dt_acc := 0.0
var _pending_protective := false
var _scenario := "auto"

# safety visual state
var _show_safe := false
var _show_fault := false
var _belt_speed := 0.0

func _ready() -> void:
	_g = get_node("Geometry")
	_cam = get_node("Camera3D")
	_key = get_node("KeyLight")
	_fill = get_node("FillLight")
	_wenv = get_node("WorldEnvironment")
	_make_materials()
	_setup_environment()
	_setup_lights()
	_setup_camera()
	_build_floor()
	_build_conveyor()
	_build_conveyor_extras()
	_build_weighing()
	_build_classification()
	_build_sensor()
	_build_destinations()
	_build_robot()
	_build_plc()
	_build_fence()
	_build_andon()
	_apply_joints()
	_refresh_safety()

# ---------------------------------------------------------------------------
# Environment / lights / camera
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

func _dim(c: Color) -> Color:
	return Color(c.r * 0.22 + 0.04, c.g * 0.22 + 0.04, c.b * 0.22 + 0.04)

func _make_materials():
	_m_floor = _pbr(Color(0.30, 0.32, 0.35), 0.15, 0.5)
	_m_floor_paint = _pbr(Color(0.20, 0.30, 0.38), 0.05, 0.45)
	_m_robot = _pbr(C_ROBOT, 0.30, 0.34)
	_m_robot_dk = _pbr(C_ROBOT_DK, 0.55, 0.38)
	_m_alu = _pbr(C_ALU, 0.90, 0.28)
	_m_black = _pbr(Color(0.03, 0.03, 0.035), 0.1, 0.55)
	_m_steel = _pbr(Color(0.42, 0.46, 0.52), 0.85, 0.34)
	_m_steel_dk = _pbr(C_STEEL_DK, 0.75, 0.42)
	_m_hazard = _pbr(C_HAZARD, 0.05, 0.55)
	_m_belt = _pbr(Color(0.045, 0.05, 0.055), 0.0, 0.90)
	_m_roller = _pbr(Color(0.55, 0.58, 0.62), 0.9, 0.3)
	_m_cab = _pbr(C_CAB, 0.45, 0.45)
	_m_plate = _pbr(Color(0.80, 0.56, 0.22), 0.35, 0.55)
	_m_duct = _pbr(Color(0.58, 0.62, 0.66), 0.05, 0.65)
	_m_screen = _pbr(Color(0.02, 0.04, 0.05), 0.0, 0.15)
	_m_module = _pbr(Color(0.16, 0.18, 0.21), 0.1, 0.55)
	_m_module_lt = _pbr(Color(0.58, 0.61, 0.65), 0.1, 0.50)
	_m_led_off = _pbr(Color(0.06, 0.07, 0.08), 0.0, 0.5)
	_m_post = _pbr(Color(0.95, 0.80, 0.10), 0.35, 0.45)
	_m_cable = _pbr(Color(0.025, 0.028, 0.032), 0.0, 0.75)
	_safety_mat = _emit(NEUTRAL, 0.0)
	_curtain_mat = _emit(Color(0.15, 0.18, 0.22, 0.10), 0.0)
	_curtain_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_curtain_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	for i in 3:
		_lamp_mats.append(_emit(_dim(_lamp_cols[i]), 0.0))

func _setup_environment():
	var env := Environment.new()
	var sky := Sky.new()
	var psm := ProceduralSkyMaterial.new()
	psm.sky_top_color = Color(0.10, 0.14, 0.22)
	psm.sky_horizon_color = Color(0.42, 0.50, 0.60)
	psm.ground_horizon_color = Color(0.30, 0.34, 0.40)
	psm.ground_bottom_color = Color(0.06, 0.07, 0.09)
	sky.sky_material = psm
	env.sky = sky
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.045, 0.055, 0.075)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 1.15
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.tonemap_exposure = 1.18
	env.tonemap_white = 6.0
	env.glow_enabled = true
	env.glow_intensity = 0.5
	env.glow_strength = 1.0
	env.glow_bloom = 0.05
	env.glow_hdr_threshold = 1.0
	env.fog_enabled = true
	env.fog_light_color = Color(0.045, 0.055, 0.075)
	env.fog_density = 0.010
	env.adjustment_enabled = true
	env.adjustment_contrast = 1.08
	env.adjustment_saturation = 1.10
	_wenv.environment = env

func _setup_lights():
	_key.light_color = Color(1.0, 0.95, 0.88)
	_key.light_energy = 2.1
	_key.shadow_enabled = true
	_key.shadow_bias = 0.03
	_key.shadow_normal_bias = 1.0
	_key.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	_key.directional_shadow_max_distance = 30.0
	_key.rotation_degrees = Vector3(-52.0, -28.0, 0.0)
	_fill.light_color = Color(0.55, 0.70, 1.00)
	_fill.light_energy = 1.0
	_fill.omni_range = 18.0
	_fill.position = Vector3(-4.2, 3.6, 5.2)

func _setup_camera():
	_cam.fov = 42.0
	_cam.near = 0.1
	_cam.far = 80.0
	_cam.current = true
	var az := deg_to_rad(-24.0)
	var el := deg_to_rad(24.0)
	var dist := 9.5
	var tgt := Vector3(0.2, 1.0, 0.2)
	var off := Vector3(cos(el) * sin(az), sin(el), cos(el) * cos(az)) * dist
	_cam.position = tgt + off
	_cam.look_at(tgt, Vector3.UP)

func set_camera_preset(name: String) -> void:
	match name:
		"OVERVIEW":
			_cam.position = Vector3(-3.6, 4.6, 8.6)
			_cam.look_at(Vector3(0.2, 0.9, 0.2), Vector3.UP)
		"ROBOT":
			_cam.position = Vector3(2.4, 2.8, 4.4)
			_cam.look_at(Vector3(0.4, 1.0, 0.4), Vector3.UP)
		"PLC":
			_cam.position = Vector3(7.2, 2.6, -3.6)
			_cam.look_at(Vector3(5.6, 1.2, -2.2), Vector3.UP)
		"WEIGH":
			_cam.position = Vector3(-3.0, 2.2, 5.6)
			_cam.look_at(Vector3(-2.2, 0.9, 1.8), Vector3.UP)
		"CONVEYOR":
			_cam.position = Vector3(-3.6, 1.5, 3.6)
			_cam.look_at(Vector3(-3.0, 0.8, 1.8), Vector3.UP)
		"MANUAL":
			_cam.position = Vector3(1.2, 2.2, 5.6)
			_cam.look_at(Vector3(2.9, 0.9, 3.35), Vector3.UP)

# ---------------------------------------------------------------------------
# Geometry helpers
# ---------------------------------------------------------------------------

func _box(parent: Node, size: Vector3, pos: Vector3, mat: Material, shadow: bool = true) -> MeshInstance3D:
	var bm := BoxMesh.new()
	bm.size = size
	var mi := MeshInstance3D.new()
	mi.mesh = bm
	mi.position = pos
	mi.material_override = mat
	if not shadow:
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(mi)
	return mi

func _cyl(parent: Node, r_bot: float, r_top: float, h: float, pos: Vector3, mat: Material,
		shadow: bool = true, seg: int = 28) -> MeshInstance3D:
	var cm := CylinderMesh.new()
	cm.bottom_radius = r_bot
	cm.top_radius = r_top
	cm.height = h
	cm.radial_segments = seg
	cm.rings = 1
	var mi := MeshInstance3D.new()
	mi.mesh = cm
	mi.position = pos
	mi.material_override = mat
	if not shadow:
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(mi)
	return mi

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
	cm.radial_segments = 16
	var mi := MeshInstance3D.new()
	mi.mesh = cm
	mi.position = (a + b) * 0.5
	mi.material_override = mat
	if not shadow:
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.quaternion = Quaternion(Vector3.UP, d.normalized())
	parent.add_child(mi)
	return mi

func _label(parent: Node, text: String, pos: Vector3, size: int, px: float, col: Color,
		rot_y: float = 0.0) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.font_size = size
	l.pixel_size = px
	l.modulate = col
	l.outline_size = 5
	l.outline_modulate = Color(0, 0, 0, 0.85)
	l.position = pos
	l.rotation_degrees = Vector3(0, rot_y, 0)
	l.shaded = false
	l.double_sided = false
	parent.add_child(l)
	return l

# ---------------------------------------------------------------------------
# Floor / fence
# ---------------------------------------------------------------------------

func _build_floor():
	_box(_g, Vector3(14.0, 0.10, 12.0), Vector3(0, -0.06, 0), _m_floor, false)
	_box(_g, Vector3(50.0, 0.10, 50.0), Vector3(0, -0.12, 0), _m_black, false)
	_box(_g, Vector3(10.0, 0.012, 7.0), Vector3(0.5, 0.002, 0.3), _m_floor_paint, false)
	for z in [-3.5, 3.5]:
		_box(_g, Vector3(10.0, 0.016, 0.07), Vector3(0.5, 0.006, z), _m_hazard, false)
	for x in [-4.5, 5.5]:
		_box(_g, Vector3(0.07, 0.016, 7.0), Vector3(x, 0.006, 0.3), _m_hazard, false)
	var ring := TorusMesh.new()
	ring.inner_radius = 0.9
	ring.outer_radius = 0.96
	ring.rings = 48
	ring.ring_segments = 6
	var mr := MeshInstance3D.new()
	mr.mesh = ring
	mr.position = Vector3(0, 0.03, 0)
	mr.material_override = _safety_mat
	mr.scale = Vector3(1, 0.12, 1)
	mr.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_g.add_child(mr)

func _post(x: float, z: float, h: float):
	_box(_g, Vector3(0.09, h, 0.09), Vector3(x, h * 0.5, z), _m_post)
	_box(_g, Vector3(0.16, 0.03, 0.16), Vector3(x, 0.015, z), _m_steel_dk, false)

func _mesh_tex() -> ImageTexture:
	var img := Image.create(64, 64, true, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	for i in 64:
		for t in 3:
			img.set_pixel(i, t, Color(0.70, 0.75, 0.80, 1.0))
			img.set_pixel(t, i, Color(0.70, 0.75, 0.80, 1.0))
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)

func _panel(x: float, z: float, w: float, h: float, rot_y: float, y0: float = 0.22):
	var q := QuadMesh.new()
	q.size = Vector2(w, h)
	var mi := MeshInstance3D.new()
	mi.mesh = q
	mi.position = Vector3(x, y0 + h * 0.5, z)
	mi.material_override = _m_fence_mesh
	mi.rotation_degrees = Vector3(0, rot_y, 0)
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_g.add_child(mi)

func _build_fence():
	_m_fence_mesh = _pbr(Color(1, 1, 1, 1), 0.7, 0.4)
	_m_fence_mesh.albedo_texture = _mesh_tex()
	_m_fence_mesh.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS
	_m_fence_mesh.cull_mode = BaseMaterial3D.CULL_DISABLED
	var h := 2.1
	var x0 := -4.4
	var x1 := 5.4
	var zb := -3.4
	var zf := 3.4
	for x in [x0, -2.2, 0.0, 2.2, x1]:
		_post(x, zb, h)
	for z in [0.0, zf]:
		_post(x0, z, h)
	_panel((x0 + x1) * 0.5, zb, x1 - x0, h - 0.25, 0.0)
	_panel(x0, -1.7, 3.4, h - 0.25, 90.0)
	_panel(x0, 1.7, 3.4, h - 0.25, 90.0)
	_panel(x1, -1.7, 3.0, h - 0.25, 90.0)
	_box(_g, Vector3(x1 - x0, 0.06, 0.06), Vector3((x0 + x1) * 0.5, h, zb), _m_post, false)
	_box(_g, Vector3(0.06, 0.06, zf - zb), Vector3(x0, h, 0), _m_post, false)
	# Protective curtain: confined to the physical safety perimeter (the fence
	# lines) as a slim translucent frame — never a full-screen sheet covering
	# the cell.  Robot / package / conveyor / PLC / fence stay fully visible.
	var cg := Node3D.new()
	cg.name = "ProtectiveCurtain"
	_g.add_child(cg)
	var cw := (x1 - x0) - 0.5
	var cht := h * 0.55
	var czm := (zb + zf) * 0.5
	var s1 := _box(cg, Vector3(cw, cht, 0.03), Vector3((x0 + x1) * 0.5, h * 0.5, zb - 0.05), _curtain_mat, false)   # back side
	var s2 := _box(cg, Vector3(0.03, cht, (zf - zb) - 0.5), Vector3(x0 - 0.05, h * 0.5, czm), _curtain_mat, false)   # left side
	s2.rotation_degrees = Vector3(0, 90, 0)
	var s3 := _box(cg, Vector3(0.03, cht, (zf - zb) - 0.5), Vector3(x1 + 0.05, h * 0.5, czm), _curtain_mat, false)   # right side
	s3.rotation_degrees = Vector3(0, 90, 0)
	var s4 := _box(cg, Vector3(0.7, h * 0.5, 0.03), Vector3(x0 + 0.35, h * 0.5, zf + 0.05), _curtain_mat, false)     # front-left corner
	var s5 := _box(cg, Vector3(0.7, h * 0.5, 0.03), Vector3(x1 - 0.35, h * 0.5, zf + 0.05), _curtain_mat, false)     # front-right corner

func _build_andon():
	var ax := 5.9
	var az := -3.7
	_cyl(_g, 0.18, 0.18, 0.06, Vector3(ax, 0.03, az), _m_steel_dk, false)
	_cyl(_g, 0.045, 0.045, 1.9, Vector3(ax, 0.98, az), _m_alu)
	var ys := [2.30, 2.08, 1.86]
	for i in 3:
		_cyl(_g, 0.12, 0.12, 0.19, Vector3(ax, ys[i], az), _lamp_mats[i], false)
		_cyl(_g, 0.135, 0.135, 0.025, Vector3(ax, ys[i] - 0.105, az), _m_black, false)
	_andon_light = OmniLight3D.new()
	_andon_light.position = Vector3(ax, 2.1, az)
	_andon_light.omni_range = 3.5
	_andon_light.light_energy = 0.0
	add_child(_andon_light)

# ---------------------------------------------------------------------------
# Conveyor / stations
# ---------------------------------------------------------------------------

func _build_conveyor():
	var rail_h := BELT_Y - 0.05
	var L := X_TRANSFER - X_ENTRY + 1.2
	var cx := (X_ENTRY + X_TRANSFER) * 0.5
	var cz := BELT_Z
	_box(_g, Vector3(BELT_W + 0.14, 0.07, L), Vector3(cx, rail_h - 0.04, cz), _m_steel_dk)
	_box(_g, Vector3(BELT_W, 0.05, L), Vector3(cx, BELT_Y - 0.03, cz), _m_belt)
	for s in [-BELT_W * 0.5 - 0.05, BELT_W * 0.5 + 0.05]:
		_box(_g, Vector3(0.05, 0.12, L), Vector3(cx + s, BELT_Y - 0.02, cz), _m_steel)
	var n := int(L / 0.42)
	for i in n:
		var x := X_ENTRY + 0.2 + float(i) * 0.42
		_cyl_x(_g, 0.045, BELT_W, Vector3(x, BELT_Y - 0.065, cz), _m_roller, false)
	# infeed arrow markings
	for i in range(0, 8):
		_box(_g, Vector3(0.18, 0.006, 0.05), Vector3(X_ENTRY + 0.6 + i * 1.0, BELT_Y - 0.001, cz), _m_hazard, false)
	# transfer pad marking (robot pickup)
	_box(_g, Vector3(0.7, 0.006, 0.7), Vector3(X_TRANSFER, BELT_Y - 0.001, cz), _m_hazard, false)
	_label(_g, "INFEED", Vector3(X_ENTRY, BELT_Y + 0.6, cz), 44, 0.0022, Color(0.85, 0.9, 1.0), 90.0)
	_label(_g, "TRANSFER (ROBOT)", Vector3(X_TRANSFER, BELT_Y + 0.6, cz), 40, 0.0020, Color(1.0, 0.75, 0.4), 90.0)

var _belt_marks: Array = []
var _belt_phase := 0.0
const BELT_MARK_PITCH := 0.60

## Industrial belt-conveyor details: support legs + cross-members, drive / tail /
## return rollers, motor + gearbox, taller side guides, belt marks used as a
## motion cue (their motion is DERIVED from the reported step, not measured).
func _build_conveyor_extras():
	var cz := BELT_Z
	var x0 := X_ENTRY - 0.6
	var x1 := X_TRANSFER + 0.6
	var lx := x0 + 0.3
	while lx <= x1 - 0.2:
		for sgn in [-1.0, 1.0]:
			_box(_g, Vector3(0.07, BELT_Y - 0.12, 0.07), Vector3(lx, (BELT_Y - 0.12) * 0.5, cz + sgn * (BELT_W * 0.5 + 0.02)), _m_steel_dk)
		_box(_g, Vector3(0.05, 0.05, BELT_W + 0.10), Vector3(lx, 0.30, cz), _m_steel_dk)
		lx += 1.2
	_cyl_x(_g, 0.09, BELT_W + 0.04, Vector3(x1, BELT_Y - 0.07, cz), _m_alu, false)
	_cyl_x(_g, 0.09, BELT_W + 0.04, Vector3(x0 + 0.3, BELT_Y - 0.07, cz), _m_alu, false)
	var rx := x0 + 1.0
	while rx < x1:
		_cyl_x(_g, 0.04, BELT_W, Vector3(rx, BELT_Y - 0.20, cz), _m_roller, false)
		rx += 1.1
	_box(_g, Vector3(0.34, 0.20, 0.22), Vector3(x1 + 0.28, BELT_Y - 0.12, cz + BELT_W * 0.5 + 0.20), _m_module)
	_cyl_x(_g, 0.07, 0.22, Vector3(x1 + 0.12, BELT_Y - 0.12, cz + BELT_W * 0.5 + 0.20), _m_steel, false)
	_label(_g, "DRIVE MOTOR + GEARBOX (illustrative)", Vector3(x1 + 0.3, BELT_Y + 0.12, cz + BELT_W * 0.5 + 0.20), 28, 0.0016, Color(0.7, 0.78, 0.9), 90.0)
	var gl := x1 - x0
	for sgn2 in [-1.0, 1.0]:
		_box(_g, Vector3(gl, 0.16, 0.025), Vector3((x0 + x1) * 0.5, BELT_Y + 0.07, cz + sgn2 * (BELT_W * 0.5 + 0.09)), _m_alu)
	var n := int((x1 - x0) / BELT_MARK_PITCH)
	for i in n:
		var mk := _box(_g, Vector3(0.05, 0.004, BELT_W * 0.9), Vector3(x0 + float(i) * BELT_MARK_PITCH, BELT_Y - 0.003, cz), _m_steel, false)
		_belt_marks.append(mk)

func _update_belt(dt: float) -> void:
	var moving := (not _data_frozen) and (not _pending_protective) and \
		(run.step == SortingAdapter.PkgStep.INFEED or run.step == SortingAdapter.PkgStep.CONVEYOR_INDEXING)
	_belt_speed = 0.35 if moving else 0.0
	if _belt_marks.is_empty():
		return
	_belt_phase = fmod(_belt_phase + _belt_speed * dt, BELT_MARK_PITCH)
	var x0 := X_ENTRY - 0.6
	var span := float(_belt_marks.size()) * BELT_MARK_PITCH
	for i in _belt_marks.size():
		var mk: MeshInstance3D = _belt_marks[i]
		var x := x0 + fmod(float(i) * BELT_MARK_PITCH + _belt_phase, span)
		mk.position.x = x

func _build_sensor():
	# through-beam sensor at detection
	var sx := X_DETECT
	var emitter := _box(_g, Vector3(0.12, 0.5, 0.10), Vector3(sx, BELT_Y + 0.35, BELT_Z - BELT_W * 0.5 - 0.12), _m_module)
	var beam := _box(_g, Vector3(0.02, 0.02, BELT_W + 0.24), Vector3(sx, BELT_Y + 0.35, BELT_Z), _emit(Color(0.9, 0.2, 0.2), 0.0), false)
	beam.name = "DetectBeam"
	var recv := _box(_g, Vector3(0.12, 0.5, 0.10), Vector3(sx, BELT_Y + 0.35, BELT_Z + BELT_W * 0.5 + 0.12), _m_module)
	_label(_g, "DETECT", Vector3(sx, BELT_Y + 0.8, BELT_Z), 40, 0.0020, Color(0.85, 0.9, 1.0), 90.0)
	_rec = {"beam": beam, "emitter": emitter, "recv": recv, "on": false}

var _rec := {}

func _build_weighing():
	var wx := X_WEIGH
	var table := _box(_g, Vector3(1.0, 0.06, 0.9), Vector3(wx, BELT_Y - 0.06, BELT_Z), _m_steel_dk)
	_box(_g, Vector3(0.7, 0.05, 0.6), Vector3(wx, BELT_Y - 0.035, BELT_Z), _m_steel)
	# digital display + settle bar
	var disp := _box(_g, Vector3(0.34, 0.22, 0.05), Vector3(wx, BELT_Y + 0.85, BELT_Z), _m_screen)
	var bar := _box(_g, Vector3(0.30, 0.03, 0.03), Vector3(wx, BELT_Y + 0.70, BELT_Z), _emit(GOOD, 0.0), false)
	bar.name = "SettleBar"
	var scale_label := _label(_g, "0 g", Vector3(wx, BELT_Y + 0.98, BELT_Z), 40, 0.0020, Color(0.35, 0.95, 0.65), 90.0)
	scale_label.name = "WeighReadout"
	_label(_g, "WEIGHING", Vector3(wx, BELT_Y + 1.25, BELT_Z), 42, 0.0020, Color(0.85, 0.9, 1.0), 90.0)
	_weigh = {"bar": bar, "readout": scale_label, "value": 0}

var _weigh := {}

func _build_classification():
	var cxx := X_CLASSIFY
	_box(_g, Vector3(0.10, 1.2, 0.10), Vector3(cxx, BELT_Y + 0.05, BELT_Z - BELT_W * 0.5 - 0.25), _m_steel_dk)
	_box(_g, Vector3(0.10, 1.2, 0.10), Vector3(cxx, BELT_Y + 0.05, BELT_Z + BELT_W * 0.5 + 0.25), _m_steel_dk)
	_box(_g, Vector3(0.80, 0.10, 0.10), Vector3(cxx, BELT_Y + 1.25, BELT_Z), _m_steel_dk)
	var scanbeam := _box(_g, Vector3(0.02, 0.02, BELT_W + 0.5), Vector3(cxx, BELT_Y + 0.6, BELT_Z), _emit(Color(0.2, 0.6, 1.0), 0.0), false)
	scanbeam.name = "ClassifyBeam"
	_label(_g, "CLASSIFY", Vector3(cxx, BELT_Y + 1.6, BELT_Z), 42, 0.0020, Color(0.85, 0.9, 1.0), 90.0)
	_classify_beam = scanbeam

var _classify_beam: MeshInstance3D

func _build_destinations():
	# relatively A/B/C bins
	_build_bin("STATION A", A_ANCHOR, GOOD)
	_build_bin("STATION B", B_ANCHOR, Color(0.3, 0.6, 1.0))
	_build_bin("STATION C", C_ANCHOR, BAD)
	# manual inspection table
	var mt := _box(_g, Vector3(1.2, 0.06, 1.0), Vector3(MANUAL_ANCHOR.x, MANUAL_ANCHOR.y - 0.30, MANUAL_ANCHOR.z), _m_steel_dk)
	_box(_g, Vector3(0.05, 0.9, 0.05), Vector3(MANUAL_ANCHOR.x - 0.5, 0.45, MANUAL_ANCHOR.z - 0.4), _m_steel)
	_box(_g, Vector3(0.05, 0.9, 0.05), Vector3(MANUAL_ANCHOR.x + 0.5, 0.45, MANUAL_ANCHOR.z - 0.4), _m_steel)
	_label(_g, "MANUAL INSPECTION", Vector3(MANUAL_ANCHOR.x, MANUAL_ANCHOR.y + 0.4, MANUAL_ANCHOR.z), 40, 0.0020, Color(0.98, 0.72, 0.22), 90.0)
	# reject chute bin
	var rb := _box(_g, Vector3(1.0, 0.5, 0.9), Vector3(REJECT_ANCHOR.x, 0.25, REJECT_ANCHOR.z), _m_steel_dk)
	_box(_g, Vector3(0.9, 0.04, 0.8), Vector3(REJECT_ANCHOR.x, 0.5, REJECT_ANCHOR.z), _m_steel)
	_label(_g, "REJECT", Vector3(REJECT_ANCHOR.x, 1.05, REJECT_ANCHOR.z), 40, 0.0020, Color(0.94, 0.32, 0.30), 90.0)
	_label(_g, "no route in current C recipe", Vector3(REJECT_ANCHOR.x, 0.88, REJECT_ANCHOR.z), 24, 0.0016, Color(0.75, 0.75, 0.78), 90.0)
	# delivered/visible package meshes per station (created lazily)
	for k in ["A", "B", "C", "MANUAL", "REJECT"]:
		_delivered[k] = null
		_delivered_count[k] = 0

func _build_bin(name: String, anchor: Vector3, col: Color):
	var box := _box(_g, Vector3(0.95, 0.5, 0.9), Vector3(anchor.x, 0.25, anchor.z), _m_steel_dk)
	box.rotation_degrees = Vector3(0, 45, 0)
	_box(_g, Vector3(0.85, 0.04, 0.8), Vector3(anchor.x, 0.52, anchor.z), _m_steel)
	_label(_g, name, Vector3(anchor.x, 0.85, anchor.z), 42, 0.0020, col, 0.0)

# ---------------------------------------------------------------------------
# Robot (articulate 6-axis-like pick & place)
# ---------------------------------------------------------------------------

func _ik(r: float, tip_y: float) -> Array:
	var dy := (tip_y + ROBOT_TOOL) - ROBOT_H0
	var d := clampf(sqrt(r * r + dy * dy), absf(ROBOT_L1 - ROBOT_L2) + 0.02, ROBOT_L1 + ROBOT_L2 - 0.02)
	var phi := atan2(r, dy)
	var alpha := acos(clampf((ROBOT_L1 * ROBOT_L1 + d * d - ROBOT_L2 * ROBOT_L2) / (2.0 * ROBOT_L1 * d), -1.0, 1.0))
	var beta := acos(clampf((ROBOT_L1 * ROBOT_L1 + ROBOT_L2 * ROBOT_L2 - d * d) / (2.0 * ROBOT_L1 * ROBOT_L2), -1.0, 1.0))
	var a1 := rad_to_deg(phi - alpha)
	var e := rad_to_deg(PI - beta)
	return [a1, e, 180.0 - a1 - e]

func _pose(yaw: float, r: float, tip_y: float, grip: float) -> Dictionary:
	var s: Array = _ik(r, tip_y)
	return {"yaw": yaw, "shoulder": s[0], "elbow": s[1], "wrist": s[2], "grip": grip}

func _build_robot():
	_arm_root = Node3D.new()
	_arm_root.name = "ArmRoot"
	_g.add_child(_arm_root)
	var p := _arm_root
	_cyl(p, 0.8, 0.9, 0.14, Vector3(0, 0.07, 0), _m_steel_dk, true, 40)
	for i in 18:
		var a := TAU * float(i) / 18.0
		var seg := _box(p, Vector3(0.18, 0.05, 0.07),
			Vector3(sin(a) * 0.78, 0.16, cos(a) * 0.78), _m_hazard if i % 2 == 0 else _m_black, false)
		seg.rotation.y = a + PI * 0.5
	_cyl(p, 0.5, 0.46, 0.22, Vector3(0, 0.25, 0), _m_steel, true, 36)
	_turret = Node3D.new()
	_turret.name = "Turret"
	_turret.position = Vector3(0, 0.36, 0)
	p.add_child(_turret)
	_cyl(_turret, 0.40, 0.36, 0.16, Vector3(0, 0.08, 0), _m_robot_dk)
	_cyl(_turret, 0.36, 0.33, 0.50, Vector3(0, 0.40, 0), _m_robot)
	_box(_turret, Vector3(0.56, 0.46, 0.46), Vector3(0, 0.55, -0.04), _m_robot)
	_shoulder = Node3D.new()
	_shoulder.name = "Shoulder"
	_shoulder.position = Vector3(0, ROBOT_H0 - 0.36, 0)
	_turret.add_child(_shoulder)
	_cyl_x(_shoulder, 0.26, 0.66, Vector3.ZERO, _m_robot_dk)
	_cyl_x(_shoulder, 0.20, 0.72, Vector3.ZERO, _m_alu, false)
	for sx in [-0.33, 0.33]:
		_cyl_x(_shoulder, 0.23, 0.05, Vector3(sx, 0, 0), _m_hazard, false)
	var ua := _limb(_shoulder, Vector3(0, 0.04, 0), Vector3(0, ROBOT_L1 - 0.04, 0), 0.24, 0.18, _m_robot)
	ua.scale = Vector3(1.0, 1.0, 0.85)
	_elbow = Node3D.new()
	_elbow.name = "Elbow"
	_elbow.position = Vector3(0, ROBOT_L1, 0)
	_shoulder.add_child(_elbow)
	_cyl_x(_elbow, 0.22, 0.52, Vector3.ZERO, _m_robot_dk)
	_cyl_x(_elbow, 0.16, 0.58, Vector3.ZERO, _m_alu, false)
	var fa := _limb(_elbow, Vector3(0, 0.03, 0), Vector3(0, ROBOT_L2 - 0.08, 0), 0.19, 0.13, _m_robot)
	fa.scale = Vector3(0.95, 1.0, 0.85)
	_wrist = Node3D.new()
	_wrist.name = "Wrist"
	_wrist.position = Vector3(0, ROBOT_L2, 0)
	_elbow.add_child(_wrist)
	_cyl(_wrist, 0.13, 0.11, 0.20, Vector3(0, -0.02, 0), _m_robot_dk)
	_cyl_x(_wrist, 0.12, 0.28, Vector3(0, 0.08, 0), _m_robot)
	_cyl_x(_wrist, 0.08, 0.34, Vector3(0, 0.08, 0), _m_alu, false)
	_cyl(_wrist, 0.09, 0.09, 0.10, Vector3(0, 0.20, 0), _m_alu)
	_box(_wrist, Vector3(0.40, 0.15, 0.16), Vector3(0, 0.34, 0), _m_robot_dk)
	_box(_wrist, Vector3(0.36, 0.03, 0.12), Vector3(0, 0.43, 0), _m_alu, false)
	_box(_wrist, Vector3(0.10, 0.04, 0.04), Vector3(0.0, 0.29, 0.09), _m_hazard, false)
	_finger_l = Node3D.new()
	_finger_l.position = Vector3(-0.20, 0.0, 0.0)
	_wrist.add_child(_finger_l)
	_finger_r = Node3D.new()
	_finger_r.position = Vector3(0.20, 0.0, 0.0)
	_wrist.add_child(_finger_r)
	for f in [_finger_l, _finger_r]:
		_box(f, Vector3(0.05, 0.10, 0.14), Vector3(0, 0.45, 0), _m_steel_dk)
		_box(f, Vector3(0.03, 0.22, 0.13), Vector3(0, 0.53, 0), _m_alu)
		_box(f, Vector3(0.012, 0.10, 0.10), Vector3(0.0, ROBOT_TOOL - 0.04, 0), _m_black, false)
	var pm := BoxMesh.new()
	pm.size = Vector3(0.30, 0.24, 0.24)
	_carried = MeshInstance3D.new()
	_carried.mesh = pm
	_carried.position = Vector3(0, ROBOT_TOOL - 0.08, 0)
	_carried.material_override = _pkg_material(SortingAdapter.PkgColor.GREEN)
	_carried.visible = false
	_wrist.add_child(_carried)
	_label(_turret, "PG-SORT-6", Vector3(0, 0.40, 0.33), 40, 0.0028, Color(1, 1, 1, 0.9))

func _apply_joints():
	if _turret == null:
		return
	_turret.rotation_degrees = Vector3(0, _joints["yaw"], 0)
	_shoulder.rotation_degrees = Vector3(_joints["shoulder"], 0, 0)
	_elbow.rotation_degrees = Vector3(_joints["elbow"], 0, 0)
	_wrist.rotation_degrees = Vector3(_joints["wrist"], 0, 0)
	var grip := clampf(_joints["grip"], 0.0, 1.0)
	var cx := lerpf(0.26, 0.15, grip)
	if _finger_l:
		_finger_l.position.x = -cx
	if _finger_r:
		_finger_r.position.x = cx

func _pose_for_step(step: int, dest: int) -> Dictionary:
	var pickup_dir := Vector3(X_TRANSFER, 0, BELT_Z)
	var yaw_pick := rad_to_deg(atan2(pickup_dir.x, pickup_dir.z))
	match step:
		SortingAdapter.PkgStep.ROBOT_APPROACH:
			return _pose(yaw_pick, pickup_dir.length(), BELT_Y + 0.5, 0.25)
		SortingAdapter.PkgStep.ROBOT_GRIP:
			return _pose(yaw_pick, pickup_dir.length(), BELT_Y + 0.12, 0.98)
		SortingAdapter.PkgStep.ROBOT_LIFT:
			return _pose(yaw_pick, pickup_dir.length(), BELT_Y + 1.1, 0.98)
		SortingAdapter.PkgStep.ROBOT_TRANSFER:
			return _pose(20.0, 1.1, 1.5, 0.98)
		SortingAdapter.PkgStep.ROBOT_PLACE, SortingAdapter.PkgStep.DESTINATION_VERIFY:
			var a := _anchor_for_dest(dest)
			var dir := Vector3(a.x, 0, a.z)
			return _pose(rad_to_deg(atan2(dir.x, dir.z)), dir.length(), a.y + 0.12, 0.98)
		SortingAdapter.PkgStep.PACKAGE_COMPLETE:
			var a2 := _anchor_for_dest(dest)
			var d2 := Vector3(a2.x, 0, a2.z)
			return _pose(rad_to_deg(atan2(d2.x, d2.z)), d2.length(), a2.y + 0.12, 0.35)
		_:
			# Parked pose used during infeed / detect / weigh / classify / route:
			# retracted high and tucked toward the base, clear of the weigh scale
			# and the moving belt, so the robot never hovers over the package.
			return _pose(0.0, 0.6, 1.9, 0.5)

func _anchor_for_dest(dest: int) -> Vector3:
	match dest:
		SortingAdapter.PkgDest.STATION_A:
			return A_ANCHOR
		SortingAdapter.PkgDest.STATION_B:
			return B_ANCHOR
		SortingAdapter.PkgDest.STATION_C:
			return C_ANCHOR
		SortingAdapter.PkgDest.MANUAL_INSPECTION:
			return MANUAL_ANCHOR
		SortingAdapter.PkgDest.REJECT:
			return REJECT_ANCHOR
		_:
			# destination unknown (not provided / not yet routed): stay at the transfer pad
			return Vector3(X_TRANSFER, BELT_Y + 0.12, BELT_Z)

# ---------------------------------------------------------------------------
# PLC cabinet
# ---------------------------------------------------------------------------

func _led(parent: Node, name: String, pos: Vector3, size: float = 0.02) -> MeshInstance3D:
	var mat: StandardMaterial3D
	if name == "":
		mat = _m_led_off
	else:
		if not _plc_leds.has(name):
			_plc_leds[name] = _emit(_dim(_plc_led_cols[name]), 0.0)
		mat = _plc_leds[name]
	return _box(parent, Vector3(size, size * 0.7, 0.012), pos, mat, false)

func _din_module(parent: Node, w: float, h: float, x: float, y: float, body: Material,
		tag: String, col: Color = Color(1, 1, 1, 0.85)) -> Node3D:
	var m := Node3D.new()
	m.position = Vector3(x, y, 0)
	parent.add_child(m)
	_box(m, Vector3(w, h, 0.10), Vector3(0, 0, 0.05), body)
	_box(m, Vector3(w * 0.92, 0.012, 0.11), Vector3(0, h * 0.5 - 0.02, 0.05), _m_black, false)
	_box(m, Vector3(w * 0.92, 0.012, 0.11), Vector3(0, -h * 0.5 + 0.02, 0.05), _m_black, false)
	if tag != "":
		_label(m, tag, Vector3(0, -h * 0.5 + 0.04, 0.106), 46, 0.0016, col)
	return m

func _build_plc():
	_plc_root = Node3D.new()
	_plc_root.name = "PLCCabinet"
	_plc_root.position = Vector3(5.8, 0, -2.3)
	_plc_root.rotation_degrees = Vector3(0, -40, 0)
	_g.add_child(_plc_root)
	var c := _plc_root
	var W := 1.10
	var H := 1.90
	var D := 0.50
	_box(c, Vector3(W + 0.08, 0.12, D + 0.06), Vector3(0, 0.06, 0), _m_steel_dk)
	_box(c, Vector3(W, H, 0.03), Vector3(0, 0.12 + H * 0.5, -D * 0.5), _m_cab)
	_box(c, Vector3(0.03, H, D), Vector3(-W * 0.5, 0.12 + H * 0.5, 0), _m_cab)
	_box(c, Vector3(0.03, H, D), Vector3(W * 0.5, 0.12 + H * 0.5, 0), _m_cab)
	_box(c, Vector3(W + 0.04, 0.04, D + 0.04), Vector3(0, 0.12 + H, 0), _m_cab)
	_box(c, Vector3(W, 0.03, D), Vector3(0, 0.13, 0), _m_cab)
	var plate_z := -D * 0.5 + 0.03
	_box(c, Vector3(W - 0.10, H - 0.16, 0.012), Vector3(0, 0.12 + H * 0.5, plate_z), _m_plate)
	var pl := Node3D.new()
	pl.position = Vector3(0, 0.12, plate_z + 0.007)
	c.add_child(pl)
	for y in [1.50, 1.10, 0.70, 0.34]:
		_box(pl, Vector3(W - 0.14, 0.06, 0.05), Vector3(0, y, 0.025), _m_duct, false)
	var mods := [["PSU", 0.13], ["CPU", 0.22], ["DI", 0.12], ["DO", 0.12], ["COMM", 0.12], ["SAFE", 0.15]]
	var total := 0.0
	for m in mods:
		total += float(m[1]) + 0.012
	var cx0 := -total * 0.5
	var row_y := 1.10
	var rowh := 0.30
	var nodes := {}
	for m in mods:
		var w: float = m[1]
		var body: Material = _m_module_lt if m[0] == "SAFE" else _m_module
		var col := Color(0.1, 0.1, 0.1, 0.95) if m[0] == "SAFE" else Color(1, 1, 1, 0.9)
		nodes[m[0]] = _din_module(pl, w, rowh, cx0 + w * 0.5, row_y, body, m[0], col)
		cx0 += w + 0.012
	var cpu: Node3D = nodes["CPU"]
	_box(cpu, Vector3(0.18, 0.08, 0.012), Vector3(0, 0.08, 0.106), _m_screen, false)
	_plc_step_label = _label(cpu, "SORT --", Vector3(0, 0.10, 0.114), 40, 0.0014, Color(0.35, 0.95, 0.65))
	_plc_cycles_label = _label(cpu, "CY 0", Vector3(0, 0.055, 0.114), 34, 0.0013, Color(0.6, 0.8, 0.9))
	var cnames := ["PWR", "RUN", "COMM", "FAULT", "SAFESTOP"]
	var ltxt := ["PWR", "RUN", "COMM", "FAULT", "SAFE"]
	for i in cnames.size():
		_led(cpu, cnames[i], Vector3(-0.07, 0.012 - i * 0.026, 0.106), 0.024)
		var lb := _label(cpu, ltxt[i], Vector3(-0.052, 0.012 - i * 0.026, 0.108), 28, 0.0012, Color(0.90, 0.90, 0.95))
		lb.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	for key in ["DI", "DO"]:
		var mod: Node3D = nodes[key]
		for r in 4:
			_led(mod, "", Vector3(-0.028, 0.085 - r * 0.030, 0.106), 0.018)
			_led(mod, "", Vector3(0.028, 0.085 - r * 0.030, 0.106), 0.018)
		if key == "DI":
			_led(nodes[key], "IO0", Vector3(-0.028, 0.085, 0.108), 0.018)
		else:
			_led(nodes[key], "IO1", Vector3(-0.028, 0.085, 0.108), 0.018)
	var comm: Node3D = nodes["COMM"]
	_box(comm, Vector3(0.07, 0.05, 0.02), Vector3(0, 0.08, 0.106), _m_black, false)
	_plc_dest_label = _label(comm, "--", Vector3(0, 0.03, 0.106), 34, 0.0016, Color(0.55, 0.80, 1.0))
	_box(nodes["SAFE"], Vector3(0.11, 0.06, 0.015), Vector3(0, 0.08, 0.106), _m_hazard, false)
	for i in 16:
		_box(pl, Vector3(0.026, 0.08, 0.05), Vector3(-0.46 + i * 0.031, 0.34, 0.03), _m_module_lt if i % 5 == 4 else _m_module, false)
	_label(c, "SORTING PLC", Vector3(0, 0.12 + H + 0.20, D * 0.5 + 0.02), 56, 0.0032, Color(0.85, 0.92, 1.0))

# ---------------------------------------------------------------------------
# Public API (used by the panel and capture tooling)
# ---------------------------------------------------------------------------

## Single entry point: feed the display state built by ProductionAdapter.
## `frozen` = the data is STALE / DISCONNECTED / UNKNOWN, so production motion
## is frozen and the last values are shown as stale (never as live motion).
func apply_state(state: Dictionary, frozen: bool = false) -> void:
	var prev_step := run.step
	run.apply(state)
	_source_label = str(state.get("source", "UNKNOWN"))
	_data_frozen = frozen
	_pending_protective = bool(state.get("protective_stop", false))
	if run.step != prev_step and run.step == SortingAdapter.PkgStep.PACKAGE_COMPLETE:
		_deliver_current()

func set_data_frozen(frozen: bool, label: String) -> void:
	_data_frozen = frozen
	_source_label = label

func _pkg_material(color: int) -> StandardMaterial3D:
	if not _pkg_mats.has(color):
		var col: Color
		match color:
			SortingAdapter.PkgColor.GREEN: col = Color(0.25, 0.78, 0.40)
			SortingAdapter.PkgColor.BLUE: col = Color(0.25, 0.50, 0.95)
			SortingAdapter.PkgColor.RED: col = Color(0.90, 0.25, 0.20)
			_: col = Color(0.95, 0.82, 0.15)
		var m := _pbr(col, 0.15, 0.42)
		m.clearcoat_enabled = true
		m.clearcoat = 0.5
		_pkg_mats[color] = m
	return _pkg_mats[color]

func _spawn_active_package() -> void:
	if not _pkg_visible:
		_pkg_pos = Vector3(X_ENTRY, BELT_Y + 0.12, BELT_Z)
	if _pkg_active == null:
		var pm := BoxMesh.new()
		pm.size = Vector3(0.30, 0.24, 0.24)
		_pkg_active = MeshInstance3D.new()
		_pkg_active.mesh = pm
		_pkg_active.position = _pkg_pos
		_g.add_child(_pkg_active)
	_pkg_active.material_override = _pkg_material(int(run.current["color"]))
	_pkg_active.visible = true
	_pkg_visible = true

func _deliver_current() -> void:
	var dest: int = int(run.current.get("destination", -1))
	if dest < 0:
		return   # destination not known from the model/telemetry: do not place anything
	var key := "REJECT"
	if dest == SortingAdapter.PkgDest.STATION_A:
		key = "A"
	elif dest == SortingAdapter.PkgDest.STATION_B:
		key = "B"
	elif dest == SortingAdapter.PkgDest.STATION_C:
		key = "C"
	elif dest == SortingAdapter.PkgDest.MANUAL_INSPECTION:
		key = "MANUAL"
	var anchor := _anchor_for_dest(dest)
	var count: int = _delivered_count.get(key, 0)
	_delivered_count[key] = count + 1
	var stack_off := Vector3(0, float(count % 3) * 0.20, 0)
	if _delivered[key] == null:
		var pm := BoxMesh.new()
		pm.size = Vector3(0.30, 0.24, 0.24)
		var mi := MeshInstance3D.new()
		mi.mesh = pm
		mi.position = anchor + stack_off
		mi.material_override = _pkg_material(int(run.current["color"]))
		_g.add_child(mi)
		_delivered[key] = mi
	else:
		_delivered[key].position = anchor + stack_off
		_delivered[key].material_override = _pkg_material(int(run.current["color"]))
		_delivered[key].visible = true
	_pkg_visible = false
	if _pkg_active:
		_pkg_active.visible = false

func _belt_target_for_step() -> Vector3:
	var x: float = X_CLASSIFY
	match run.step:
		SortingAdapter.PkgStep.INFEED, SortingAdapter.PkgStep.PACKAGE_DETECTED, SortingAdapter.PkgStep.IDENTIFICATION:
			x = X_DETECT
		SortingAdapter.PkgStep.WEIGHING, SortingAdapter.PkgStep.WEIGHT_STABLE:
			x = X_WEIGH
		SortingAdapter.PkgStep.CLASSIFICATION, SortingAdapter.PkgStep.ROUTE_SELECTION:
			x = X_CLASSIFY
		SortingAdapter.PkgStep.CONVEYOR_INDEXING:
			x = X_TRANSFER
		SortingAdapter.PkgStep.MANUAL_INSPECTION:
			return MANUAL_ANCHOR + Vector3(0, - (MANUAL_ANCHOR.y - (BELT_Y + 0.12)), 0)
		SortingAdapter.PkgStep.REJECT_ROUTE:
			return REJECT_ANCHOR + Vector3(0, 0, 0)
		_:
			x = X_CLASSIFY
	return Vector3(x, BELT_Y + 0.12, BELT_Z)

# ---------------------------------------------------------------------------
# Per-frame update
# ---------------------------------------------------------------------------

func _process(dt: float) -> void:
	# NO local scan: the production state is owned by the C model and arrives via
	# apply_state().  _process only animates toward the reported state.
	_update_visuals(dt)
	_update_belt(dt)
	_update_robot(dt)
	_update_plc_leds()
	_refresh_safety()

func _update_visuals(dt: float) -> void:
	if run.has_current and run.step != SortingAdapter.PkgStep.PACKAGE_COMPLETE:
		_spawn_active_package()
		# decide target
		var target := _belt_target_for_step()
		if run.step >= SortingAdapter.PkgStep.ROBOT_APPROACH and run.step <= SortingAdapter.PkgStep.DESTINATION_VERIFY:
			# package rides the gripper until it is placed
			target = _gripper_tip()
		if _pending_protective or _data_frozen or run.step == SortingAdapter.PkgStep.PROCESS_FAULT or run.step == SortingAdapter.PkgStep.SAFE_STOPPED:
			# freeze the visual position (production motion only; UI keeps running)
			_pkg_target = _pkg_pos
		else:
			_pkg_target = target
		_pkg_pos = _pkg_pos.lerp(_pkg_target, 1.0 - exp(-dt * 10.0))
		if _pkg_active:
			_pkg_active.position = _pkg_pos
		# show in the destination stack once completed
		pass
	else:
		if _pkg_active and _pkg_visible:
			_pkg_active.visible = false
			_pkg_visible = false
	# weighing settle UI
	_update_weigh_ui()
	_update_sensor_ui()

func _gripper_tip() -> Vector3:
	# approximate world tip of the tool (under the wrist)
	if _wrist == null:
		return _pkg_pos
	return _wrist.global_transform.origin + _wrist.global_transform.basis.y * ROBOT_TOOL

func _update_weigh_ui() -> void:
	if _weigh.is_empty():
		return
	var bar: MeshInstance3D = _weigh["bar"]
	var readout: Label3D = _weigh["readout"]
	var fraction := 0.0
	var weight_txt := "--"
	if run.step == SortingAdapter.PkgStep.WEIGHING:
		fraction = 0.5
		weight_txt = "SETTLING"
	elif run.step >= SortingAdapter.PkgStep.WEIGHT_STABLE and run.step < SortingAdapter.PkgStep.PACKAGE_COMPLETE and int(run.current.get("weight_g", -1)) >= 0:
		fraction = 1.0
		weight_txt = str(int(run.current["weight_g"]))
	bar.scale = Vector3(0.30 * fraction, 0.03, 0.03)
	bar.position.x = X_WEIGH - (0.15 - 0.15 * fraction)
	var m: StandardMaterial3D = bar.material_override
	m.emission_energy_multiplier = 3.0 if fraction >= 1.0 else 1.5
	m.albedo_color = GOOD if fraction >= 1.0 else WARN
	m.emission = m.albedo_color
	readout.text = weight_txt if weight_txt in ["--", "SETTLING"] else (weight_txt + " g")

func _update_sensor_ui() -> void:
	if _rec.is_empty():
		return
	var beam: MeshInstance3D = _rec["beam"]
	var on := run.step in [SortingAdapter.PkgStep.PACKAGE_DETECTED, SortingAdapter.PkgStep.IDENTIFICATION]
	var m: StandardMaterial3D = beam.material_override
	m.emission_energy_multiplier = 2.5 if on else 0.0
	m.albedo_color = Color(0.9, 0.2, 0.2) if on else Color(0.3, 0.1, 0.1)
	m.emission = m.albedo_color

func _update_robot(dt: float) -> void:
	var frozen := _pending_protective or _data_frozen or run.step == SortingAdapter.PkgStep.PROCESS_FAULT or run.step == SortingAdapter.PkgStep.SAFE_STOPPED
	if frozen:
		return
	if run.step >= SortingAdapter.PkgStep.ROBOT_APPROACH and run.step <= SortingAdapter.PkgStep.PACKAGE_COMPLETE:
		_jtarget = _pose_for_step(run.step, int(run.current["destination"]))
	elif run.step == SortingAdapter.PkgStep.IDLE:
		_jtarget = _pose_for_step(-1, 0)
	var t := minf(1.0, dt * 9.0)
	for k in ["yaw", "shoulder", "elbow", "wrist", "grip"]:
		_joints[k] = lerpf(_joints[k], _jtarget[k], t)
	_apply_joints()
	# carried package visibility
	var carrying := run.step >= SortingAdapter.PkgStep.ROBOT_GRIP and run.step < SortingAdapter.PkgStep.DESTINATION_VERIFY and not frozen
	if _carried:
		_carried.visible = carrying
		if carrying:
			_carried.material_override = _pkg_material(int(run.current["color"]))

func _update_plc_leds() -> void:
	var in_cycle := run.step > SortingAdapter.PkgStep.IDLE and run.step < SortingAdapter.PkgStep.PACKAGE_COMPLETE
	var fault := run.step == SortingAdapter.PkgStep.PROCESS_FAULT
	var safe := _pending_protective or run.step == SortingAdapter.PkgStep.SAFE_STOPPED
	var comm := true
	var io_a := run.step in [SortingAdapter.PkgStep.INFEED, SortingAdapter.PkgStep.PACKAGE_DETECTED,
		SortingAdapter.PkgStep.IDENTIFICATION, SortingAdapter.PkgStep.WEIGHING]
	var io_b := run.step in [SortingAdapter.PkgStep.ROUTE_SELECTION, SortingAdapter.PkgStep.CONVEYOR_INDEXING,
		SortingAdapter.PkgStep.ROBOT_APPROACH, SortingAdapter.PkgStep.ROBOT_GRIP]
	_set_plc_led("RUN", in_cycle)
	_set_plc_led("COMM", comm)
	_set_plc_led("IO0", io_a)
	_set_plc_led("IO1", io_b)
	_set_plc_led("FAULT", fault)
	_set_plc_led("SAFESTOP", safe)
	_set_plc_led("PWR", true)
	if _plc_step_label:
		_plc_step_label.text = "SORT " + run.step_name()
	if _plc_cycles_label:
		_plc_cycles_label.text = ("CY %d" % run.completed_cycles) if run.completed_cycles >= 0 else "CY --"
	if _plc_dest_label:
		var d := "--"
		if run.has_current and int(run.current.get("destination", -1)) >= 0:
			d = SortingAdapter.DEST_NAMES[int(run.current["destination"])]
		_plc_dest_label.text = d

func _set_plc_led(name: String, on: bool) -> void:
	var lm: StandardMaterial3D = _plc_leds.get(name)
	if lm == null:
		return
	if on:
		lm.emission_energy_multiplier = 3.0
		lm.albedo_color = _plc_led_cols[name]
		lm.emission = _plc_led_cols[name]
	else:
		lm.emission_energy_multiplier = 0.0
		lm.albedo_color = _dim(_plc_led_cols[name])
		lm.emission = _dim(_plc_led_cols[name])

func _refresh_safety() -> void:
	var safe := _pending_protective or run.step == SortingAdapter.PkgStep.SAFE_STOPPED
	var fault := run.step == SortingAdapter.PkgStep.PROCESS_FAULT
	_show_safe = safe
	_show_fault = fault
	var accent: Color = NEUTRAL
	var lamp: int = -1
	if safe:
		accent = BAD
		lamp = 0
	elif fault:
		accent = WARN
		lamp = 1
	elif run.step > SortingAdapter.PkgStep.IDLE and run.step < SortingAdapter.PkgStep.PACKAGE_COMPLETE:
		accent = GOOD
		lamp = 2
	_safety_mat.albedo_color = accent
	_safety_mat.emission = accent
	_safety_mat.emission_energy_multiplier = 2.5 if (safe or fault) else 1.2
	for i in 3:
		var lm: StandardMaterial3D = _lamp_mats[i]
		if i == lamp:
			lm.albedo_color = _lamp_cols[i]
			lm.emission = _lamp_cols[i]
			lm.emission_energy_multiplier = 3.2
		else:
			lm.albedo_color = _dim(_lamp_cols[i])
			lm.emission = _dim(_lamp_cols[i])
			lm.emission_energy_multiplier = 0.0
	if _andon_light:
		if lamp >= 0:
			_andon_light.light_color = _lamp_cols[lamp]
			_andon_light.light_energy = 0.9
		else:
			_andon_light.light_energy = 0.0
	if safe:
		_curtain_mat.albedo_color = Color(BAD.r, BAD.g, BAD.b, 0.30)
		_curtain_mat.emission = BAD
		_curtain_mat.emission_energy_multiplier = 1.1
	elif fault:
		_curtain_mat.albedo_color = Color(WARN.r, WARN.g, WARN.b, 0.26)
		_curtain_mat.emission = WARN
		_curtain_mat.emission_energy_multiplier = 0.9
	else:
		_curtain_mat.albedo_color = Color(0.15, 0.18, 0.22, 0.06)
		_curtain_mat.emission = Color(0, 0, 0)
		_curtain_mat.emission_energy_multiplier = 0.0

func get_hud_data() -> Dictionary:
	var NA := ProductionAdapter.NA
	var cur: Dictionary = run.current if run.has_current else {}
	var wg: int = int(cur.get("weight_g", -1))
	var wcm: int = int(cur.get("width_cm", -1))
	var ci: int = int(cur.get("color", -1))
	var cl: int = int(cur.get("classification", -1))
	var de: int = int(cur.get("destination", -1))
	var st: int = int(cur.get("current_station", -1))
	var me: int = int(cur.get("measurement_status", -1))
	var dims := NA
	if wcm >= 0:
		dims = "%d x %d x %d cm" % [int(cur.get("length_cm", 0)), wcm, int(cur.get("height_cm", 0))]
	var weight := NA
	if run.step == SortingAdapter.PkgStep.WEIGHING:
		weight = "SETTLING"
	elif wg >= 0:
		weight = "%d g" % wg
	return {
		"mode": _source_label,
		"source": _source_label,
		"data_frozen": _data_frozen,
		"step": run.step_name(),
		"step_ms": run.step_ms,
		"has_current": run.has_current,
		"completed_cycles": run.completed_cycles,
		"cnt_A": run.cnt_A, "cnt_B": run.cnt_B, "cnt_C": run.cnt_C,
		"cnt_manual": run.cnt_manual, "cnt_reject": run.cnt_reject,
		"protective_stop": _show_safe,
		"process_fault": _show_fault,
		"fault_flags": run.fault_flags,
		"id": int(cur.get("id", -1)),
		"color": SortingAdapter.COLOR_NAMES[ci] if ci >= 0 and ci < SortingAdapter.COLOR_NAMES.size() else NA,
		"weight_txt": weight,
		"dims_txt": dims,
		"meas": (["MEASURED", "UNKNOWN"][me]) if me >= 0 and me < 2 else NA,
		"classification": SortingAdapter.CLASS_NAMES[cl] if cl >= 0 and cl < SortingAdapter.CLASS_NAMES.size() else NA,
		"destination": SortingAdapter.DEST_NAMES[de] if de >= 0 and de < SortingAdapter.DEST_NAMES.size() else NA,
		"station": SortingAdapter.STATION_NAMES[st] if st >= 0 and st < SortingAdapter.STATION_NAMES.size() else NA,
	}

func is_animating() -> bool:
	return _pkg_visible or _show_safe or _show_fault or absf(_joints["yaw"] - _jtarget["yaw"]) > 0.5
