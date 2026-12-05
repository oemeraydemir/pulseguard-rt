extends Node3D

## PulseGuard RT — 3D robotic cell (v2 "Showcase" renderer).
##
## DATA HONESTY (mandatory, unchanged from earlier tasks): this is a hand-authored
## visualisation built from Godot procedural primitives. It does NOT represent a
## real actuator's measured position and does NOT prove physical stopping.
##
## Everything that MOVES or LIGHTS UP is driven ONLY by verified bridge fields:
##   * arm pose            <- plc_state (virtual_cell)
##   * workpiece visibility <- plc_state
##   * PLC LEDs             <- plc_available / protective_state / fault / actuator
##   * andon + safety light <- protective_state
## No timer-driven fake cycle, no invented I/O. Unused I/O channels stay dark.
## The camera (orbit / presets / auto-orbit) is purely a viewer convenience.

const GOOD := Color(0.240, 0.820, 0.520)
const BAD := Color(0.940, 0.320, 0.300)
const WARN := Color(0.980, 0.720, 0.220)
const NEUTRAL := Color(0.550, 0.600, 0.660)

# --- Industrial palette ------------------------------------------------------
const C_ROBOT := Color(0.93, 0.36, 0.05)        # KUKA-style safety orange
const C_ROBOT_DK := Color(0.16, 0.17, 0.19)     # joint caps / covers
const C_ALU := Color(0.74, 0.77, 0.80)          # machined aluminium
const C_STEEL_DK := Color(0.12, 0.14, 0.17)
const C_CAB := Color(0.78, 0.80, 0.82)          # RAL 7035 light grey
const C_PLATE := Color(0.90, 0.62, 0.20)        # orange mounting plate
const C_DUCT := Color(0.58, 0.62, 0.66)
const C_HAZARD := Color(0.96, 0.76, 0.05)
const C_PART := Color(0.12, 0.78, 0.40)

# --- Robot kinematics (metres, robot origin at the platform top) --------------
const H0 := 1.05          # shoulder pivot height above the robot origin
const L1 := 1.60          # upper arm length
const L2 := 1.30          # forearm length
const TOOL_LEN := 0.72    # wrist pivot -> finger tips

# --- Cell layout ---------------------------------------------------------------
const PICK_R := 2.10      # radius of the pickup point (belt), turret yaw +90
const PICK_YAW := 90.0
const PLACE_R := 1.90     # radius of the pallet place point
const PLACE_YAW := -50.0
const BELT_TOP := 0.82
const PALLET_TOP := 0.45
const PLC_POS := Vector3(-5.3, 0.0, 1.3)
const PLC_YAW := 28.0

var _g: Node3D
var _cam: Camera3D
var _key: DirectionalLight3D
var _fill: OmniLight3D
var _rim: OmniLight3D
var _wenv: WorldEnvironment

# materials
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
var _m_part: StandardMaterial3D
var _m_cab: StandardMaterial3D
var _m_plate: StandardMaterial3D
var _m_duct: StandardMaterial3D
var _m_screen: StandardMaterial3D
var _m_module: StandardMaterial3D
var _m_module_lt: StandardMaterial3D
var _m_led_off: StandardMaterial3D
var _m_fence_mesh: StandardMaterial3D
var _m_post: StandardMaterial3D
var _m_cable: StandardMaterial3D
var _m_wire := {}

## Shared, state-driven materials. Changing them recolours every instance.
var _safety_mat: StandardMaterial3D
var _curtain_mat: StandardMaterial3D
var _lamp_mats: Array = []
var _lamp_cols: Array = [
	Color(0.940, 0.280, 0.260),   # 0 red
	Color(0.980, 0.720, 0.200),   # 1 amber
	Color(0.240, 0.850, 0.500),   # 2 green
]

# PLC cabinet
var _plc_root: Node3D
var _plc_leds := {}                        # logical name -> StandardMaterial3D
var _plc_led_cols := {
	"RUN": Color(0.240, 0.850, 0.500),
	"COMM": Color(0.300, 0.700, 0.980),
	"IO0": Color(0.980, 0.720, 0.200),
	"IO1": Color(0.980, 0.720, 0.200),
	"FAULT": Color(0.940, 0.280, 0.260),
	"SAFESTOP": Color(0.940, 0.280, 0.260),
	"PWR": Color(0.300, 0.700, 0.980),
}
var _plc_step_label: Label3D
var _plc_cycles_label: Label3D
var _plc_link_label: Label3D
var _andon_light: OmniLight3D

var _state: String = "UNKNOWN"
var _state_col: Color = NEUTRAL
var _linked: bool = false
var _stale: bool = false
var _mesh_count := 0

# robot chain
var _arm_root: Node3D
var _turret: Node3D
var _shoulder: Node3D
var _elbow: Node3D
var _wrist: Node3D
var _finger_l: Node3D
var _finger_r: Node3D
var _carried_part: MeshInstance3D
var _pickup_part: MeshInstance3D
var _placed_part: MeshInstance3D

## Joint targets per verified PLC state. Built from inverse kinematics in
## _build_poses() so the gripper really reaches the belt / pallet points.
var POSE_TABLE := {}
const JOINT_KEYS := ["yaw", "shoulder", "elbow", "wrist", "grip"]
const ANIM_SPEED := 40.0   # settle well inside the ~0.5 s PLC dwell per state

var _joints := {"yaw": 30.0, "shoulder": 40.0, "elbow": 80.0, "wrist": 60.0, "grip": 0.55}
var _jtarget := _joints.duplicate()
var _plc_state: String = "UNAVAILABLE"
var _plc_available := false
var _frozen := true

# camera (viewer-only convenience; never touches telemetry)
const VIEWS := {
	"OVERVIEW": {"az": -20.0, "el": 21.0, "dist": 8.4, "tgt": Vector3(-0.9, 1.15, 0.2)},
	"ROBOT": {"az": 14.0, "el": 15.0, "dist": 4.8, "tgt": Vector3(0.9, 1.15, 0.3)},
	"PLC": {"az": 22.0, "el": 9.0, "dist": 4.0, "tgt": Vector3(-5.3, 1.05, 1.3)},
	"TOP": {"az": 0.0, "el": 78.0, "dist": 9.0, "tgt": Vector3(-0.6, 0.0, 0.2)},
}
var _cam_az := -22.0
var _cam_el := 21.0
var _cam_dist := 9.6
var _cam_tgt := Vector3(-0.7, 1.15, 0.5)
var _tgt_az := -22.0
var _tgt_el := 21.0
var _tgt_dist := 9.6
var _tgt_tgt := Vector3(-0.7, 1.15, 0.5)
var _auto_orbit := false
var _view_name := "OVERVIEW"

# ---------------------------------------------------------------------------
# Lifecycle
# ---------------------------------------------------------------------------

func _ready():
	_g = get_node("Geometry")
	_cam = get_node("Camera3D")
	_key = get_node("KeyLight")
	_fill = get_node("FillLight")
	_wenv = get_node("WorldEnvironment")
	_build_poses()
	_make_materials()
	_setup_environment()
	_setup_lights()
	_setup_camera()
	_build_cell()
	_apply_joints()
	set_safety(_state, _state_col, _linked, _stale)

# ---------------------------------------------------------------------------
# Kinematics: 2-link IK in the arm's vertical plane + wrist that keeps the
# tool pointing straight down (like a real palletising / pick-and-place robot).
# ---------------------------------------------------------------------------

func _ik(r: float, tip_y: float) -> Array:
	var dy := (tip_y + TOOL_LEN) - H0
	var d := clampf(sqrt(r * r + dy * dy), absf(L1 - L2) + 0.02, L1 + L2 - 0.02)
	var phi := atan2(r, dy)
	var alpha := acos(clampf((L1 * L1 + d * d - L2 * L2) / (2.0 * L1 * d), -1.0, 1.0))
	var beta := acos(clampf((L1 * L1 + L2 * L2 - d * d) / (2.0 * L1 * L2), -1.0, 1.0))
	var a1 := rad_to_deg(phi - alpha)
	var e := rad_to_deg(PI - beta)
	return [a1, e, 180.0 - a1 - e]

func _pose(yaw: float, r: float, tip_y: float, grip: float) -> Dictionary:
	var s: Array = _ik(r, tip_y)
	return {"yaw": yaw, "shoulder": s[0], "elbow": s[1], "wrist": s[2], "grip": grip}

func _build_poses():
	POSE_TABLE = {
		"IDLE":     _pose(30.0, 1.50, 1.55, 0.55),
		"APPROACH": _pose(PICK_YAW, PICK_R, 1.30, 0.15),
		"GRIP":     _pose(PICK_YAW, PICK_R, BELT_TOP, 0.97),
		"LIFT":     _pose(PICK_YAW, PICK_R, 1.55, 0.97),
		"CARRY":    _pose(PLACE_YAW, PLACE_R, 1.40, 0.97),
		"PLACE":    _pose(PLACE_YAW, PLACE_R, PALLET_TOP, 0.97),
		"RELEASE":  _pose(PLACE_YAW, PLACE_R, PALLET_TOP, 0.15),
		"RETURN":   _pose(8.0, 1.55, 1.55, 0.35),
	}
	_joints = POSE_TABLE["IDLE"].duplicate()
	_jtarget = _joints.duplicate()

# ---------------------------------------------------------------------------
# Materials / environment / lights / camera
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

func _noise_tex(seed_v: int, freq: float, size: int) -> ImageTexture:
	var n := FastNoiseLite.new()
	n.seed = seed_v
	n.frequency = freq
	n.fractal_octaves = 4
	var img: Image = n.get_image(size, size, false, false, true)
	img.adjust_bcs(1.25, 0.28, 1.0)    # subtle concrete / rubber grain, not clouds
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)

func _floor_tex() -> ImageTexture:
	# 256 px tile = one 2 m concrete slab: fine grain + dark expansion joints.
	var n := FastNoiseLite.new()
	n.seed = 21
	n.frequency = 0.9
	var img := Image.create(256, 256, true, Image.FORMAT_RGB8)
	for y in range(0, 256):
		for x in range(0, 256):
			var v := 0.80 + n.get_noise_2d(x, y) * 0.10
			if x < 2 or y < 2:
				v = 0.45
			img.set_pixel(x, y, Color(v, v, v * 1.02))
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)

func _mesh_tex() -> ImageTexture:
	# 64x64 tile with a 3 px wire grid: a real see-through safety mesh panel.
	var img := Image.create(64, 64, true, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	for i in range(0, 64):
		for t in range(0, 3):
			img.set_pixel(i, t, Color(0.70, 0.75, 0.80, 1.0))
			img.set_pixel(t, i, Color(0.70, 0.75, 0.80, 1.0))
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)

func _make_materials():
	_m_floor = _pbr(Color(0.30, 0.32, 0.35), 0.15, 0.50)
	_m_floor.albedo_texture = _floor_tex()
	_m_floor.uv1_scale = Vector3(13, 10, 1)
	_m_floor.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	_m_floor_paint = _pbr(Color(0.20, 0.30, 0.38), 0.05, 0.45)
	_m_robot = _pbr(C_ROBOT, 0.30, 0.34)
	_m_robot.clearcoat_enabled = true
	_m_robot.clearcoat = 0.6
	_m_robot.clearcoat_roughness = 0.2
	_m_robot_dk = _pbr(C_ROBOT_DK, 0.55, 0.38)
	_m_alu = _pbr(C_ALU, 0.90, 0.28)
	_m_black = _pbr(Color(0.03, 0.03, 0.035), 0.1, 0.55)
	_m_steel = _pbr(Color(0.42, 0.46, 0.52), 0.85, 0.34)
	_m_steel_dk = _pbr(C_STEEL_DK, 0.75, 0.42)
	_m_hazard = _pbr(C_HAZARD, 0.05, 0.55)
	_m_belt = _pbr(Color(0.045, 0.05, 0.055), 0.0, 0.90)
	_m_belt.albedo_texture = _noise_tex(5, 0.2, 128)
	_m_roller = _pbr(Color(0.55, 0.58, 0.62), 0.9, 0.3)
	_m_part = _pbr(C_PART, 0.25, 0.28)
	_m_part.clearcoat_enabled = true
	_m_part.clearcoat = 0.5
	_m_cab = _pbr(C_CAB, 0.45, 0.45)
	_m_plate = _pbr(Color(0.80, 0.56, 0.22), 0.35, 0.55)
	_m_duct = _pbr(C_DUCT, 0.05, 0.65)
	_m_screen = _pbr(Color(0.02, 0.04, 0.05), 0.0, 0.15)
	_m_module = _pbr(Color(0.16, 0.18, 0.21), 0.1, 0.55)
	_m_module_lt = _pbr(Color(0.58, 0.61, 0.65), 0.1, 0.50)
	_m_led_off = _pbr(Color(0.06, 0.07, 0.08), 0.0, 0.5)
	_m_post = _pbr(Color(0.95, 0.80, 0.10), 0.35, 0.45)
	_m_cable = _pbr(Color(0.025, 0.028, 0.032), 0.0, 0.75)
	_m_wire = {
		"blue": _pbr(Color(0.10, 0.28, 0.85), 0.0, 0.5),
		"red": _pbr(Color(0.85, 0.12, 0.10), 0.0, 0.5),
		"black": _pbr(Color(0.03, 0.03, 0.03), 0.0, 0.5),
		"brown": _pbr(Color(0.40, 0.22, 0.08), 0.0, 0.5),
		"yellow": _pbr(Color(0.90, 0.78, 0.10), 0.0, 0.5),
		"white": _pbr(Color(0.85, 0.85, 0.85), 0.0, 0.5),
	}
	_m_fence_mesh = _pbr(Color(1, 1, 1, 1), 0.7, 0.4)
	_m_fence_mesh.albedo_texture = _mesh_tex()
	_m_fence_mesh.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS
	_m_fence_mesh.cull_mode = BaseMaterial3D.CULL_DISABLED
	_m_fence_mesh.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC

	_safety_mat = _emit(NEUTRAL, 0.0)
	_curtain_mat = _emit(Color(0.15, 0.18, 0.22, 0.10), 0.0)
	_curtain_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_curtain_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	for i in range(0, 3):
		_lamp_mats.append(_emit(_dim(_lamp_cols[i]), 0.0))

func _setup_environment():
	var env := Environment.new()
	var sky := Sky.new()
	var psm := ProceduralSkyMaterial.new()
	# A dim, cool "factory hall" dome: gives metals something to reflect.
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
	env.glow_intensity = 0.55
	env.glow_strength = 1.0
	env.glow_bloom = 0.06
	env.glow_hdr_threshold = 1.0
	env.fog_enabled = true
	env.fog_light_color = Color(0.045, 0.055, 0.075)
	env.fog_density = 0.012
	env.adjustment_enabled = true
	env.adjustment_contrast = 1.08
	env.adjustment_saturation = 1.10
	_wenv.environment = env

func _setup_lights():
	_key.light_color = Color(1.00, 0.95, 0.88)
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
	_rim = OmniLight3D.new()
	_rim.light_color = Color(0.95, 0.55, 0.30)   # warm back rim to lift the orange arm
	_rim.light_energy = 1.1
	_rim.omni_range = 14.0
	_rim.position = Vector3(3.8, 3.2, -4.2)
	add_child(_rim)
	# Overhead "shop-floor" spots over the robot and over the PLC cabinet.
	var s1 := SpotLight3D.new()
	s1.light_color = Color(1.0, 0.97, 0.90)
	s1.light_energy = 3.6
	s1.spot_range = 9.0
	s1.spot_angle = 38.0
	s1.spot_attenuation = 0.8
	s1.position = Vector3(0.6, 5.2, 0.6)
	s1.rotation_degrees = Vector3(-90, 0, 0)
	add_child(s1)
	var s2 := SpotLight3D.new()
	s2.light_color = Color(0.92, 0.96, 1.0)
	s2.light_energy = 3.0
	s2.spot_range = 8.0
	s2.spot_angle = 34.0
	add_child(s2)
	s2.look_at_from_position(PLC_POS + Vector3(1.2, 4.2, 2.0), PLC_POS + Vector3(0.0, 1.0, 0.0), Vector3.UP)

func _setup_camera():
	_cam.fov = 42.0
	_cam.near = 0.1
	_cam.far = 80.0
	_cam.current = true
	_view_name = "OVERVIEW"
	var v: Dictionary = VIEWS["OVERVIEW"]
	_cam_az = v["az"]
	_cam_el = v["el"]
	_cam_dist = v["dist"]
	_cam_tgt = v["tgt"]
	_tgt_az = _cam_az
	_tgt_el = _cam_el
	_tgt_dist = _cam_dist
	_tgt_tgt = _cam_tgt
	_place_camera()

func _place_camera():
	var az := deg_to_rad(_cam_az)
	var el := deg_to_rad(_cam_el)
	var off := Vector3(cos(el) * sin(az), sin(el), cos(el) * cos(az)) * _cam_dist
	_cam.position = _cam_tgt + off
	_cam.look_at(_cam_tgt, Vector3.UP)

## --- viewer API (used by cell3d_view.gd; has no effect on telemetry) ----------

func set_view(name: String, instant: bool = false):
	if not VIEWS.has(name):
		return
	_view_name = name
	var v: Dictionary = VIEWS[name]
	_tgt_az = v["az"]
	_tgt_el = v["el"]
	_tgt_dist = v["dist"]
	_tgt_tgt = v["tgt"]
	_auto_orbit = false
	if instant:
		_cam_az = _tgt_az
		_cam_el = _tgt_el
		_cam_dist = _tgt_dist
		_cam_tgt = _tgt_tgt
		_place_camera()

func get_view_name() -> String:
	return _view_name

func orbit(dx: float, dy: float):
	_auto_orbit = false
	_tgt_az -= dx * 0.35
	_tgt_el = clampf(_tgt_el + dy * 0.30, 4.0, 85.0)
	_cam_az = _tgt_az
	_cam_el = _tgt_el
	_place_camera()

func zoom(factor: float):
	_tgt_dist = clampf(_tgt_dist * factor, 2.5, 22.0)

func set_auto_orbit(on: bool):
	_auto_orbit = on
	_tgt_az = _cam_az

func is_auto_orbit() -> bool:
	return _auto_orbit

func _camera_settled() -> bool:
	return absf(_cam_az - _tgt_az) < 0.05 and absf(_cam_el - _tgt_el) < 0.05 \
		and absf(_cam_dist - _tgt_dist) < 0.01 and _cam_tgt.distance_to(_tgt_tgt) < 0.005

# ---------------------------------------------------------------------------
# Geometry helpers (all parent-aware so parts follow the joint chain)
# ---------------------------------------------------------------------------

func _add(parent: Node, mesh: Mesh, pos: Vector3, mat: Material, shadow: bool = true) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.position = pos
	mi.material_override = mat
	if not shadow:
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(mi)
	_mesh_count += 1
	return mi

func _box(parent: Node, size: Vector3, pos: Vector3, mat: Material, shadow: bool = true) -> MeshInstance3D:
	var bm := BoxMesh.new()
	bm.size = size
	return _add(parent, bm, pos, mat, shadow)

func _cyl(parent: Node, r_bot: float, r_top: float, h: float, pos: Vector3, mat: Material,
		shadow: bool = true, seg: int = 28) -> MeshInstance3D:
	var cm := CylinderMesh.new()
	cm.bottom_radius = r_bot
	cm.top_radius = r_top
	cm.height = h
	cm.radial_segments = seg
	cm.rings = 1
	return _add(parent, cm, pos, mat, shadow)

## Cylinder lying along the X axis (motor / joint housings).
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

func _sphere(parent: Node, radius: float, pos: Vector3, mat: Material) -> MeshInstance3D:
	var sm := SphereMesh.new()
	sm.radius = radius
	sm.height = radius * 2.0
	sm.radial_segments = 24
	sm.rings = 14
	return _add(parent, sm, pos, mat, true)

func _limb(parent: Node, a: Vector3, b: Vector3, r1: float, r2: float, mat: Material,
		shadow: bool = true) -> MeshInstance3D:
	var d: Vector3 = b - a
	var cm := CylinderMesh.new()
	cm.bottom_radius = r1
	cm.top_radius = r2
	cm.height = d.length()
	cm.radial_segments = 16
	var mi := _add(parent, cm, (a + b) * 0.5, mat, shadow)
	mi.quaternion = Quaternion(Vector3.UP, d.normalized())
	return mi

func _label(parent: Node, text: String, pos: Vector3, size: int, px: float, col: Color,
		rot_y: float = 0.0, outline: int = 6) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.font_size = size
	l.pixel_size = px
	l.modulate = col
	l.outline_size = outline
	l.outline_modulate = Color(0, 0, 0, 0.85)
	l.position = pos
	l.rotation_degrees = Vector3(0, rot_y, 0)
	l.shaded = false
	l.double_sided = false
	l.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	parent.add_child(l)
	return l

# ---------------------------------------------------------------------------
# The cell
# ---------------------------------------------------------------------------

func _build_cell():
	_build_floor()
	_build_robot()
	_build_conveyor()
	_build_pallet()
	_build_parts()
	_build_fence()
	_build_andon()
	_build_plc()
	_build_cabling()

func _build_floor():
	_box(_g, Vector3(14.0, 0.10, 12.0), Vector3(0, -0.06, 0), _m_floor, false)
	_box(_g, Vector3(60.0, 0.10, 60.0), Vector3(0, -0.12, 0), _m_black, false)
	# Painted cell zone (blue epoxy) with yellow boundary lines.
	_box(_g, Vector3(6.6, 0.012, 5.6), Vector3(0.0, 0.002, 0.0), _m_floor_paint, false)
	for z in [-2.8, 2.8]:
		_box(_g, Vector3(6.6, 0.016, 0.07), Vector3(0, 0.006, z), _m_hazard, false)
	for x in [-3.3, 3.3]:
		_box(_g, Vector3(0.07, 0.016, 5.6), Vector3(x, 0.006, 0), _m_hazard, false)
	# Safety-state glow ring on the floor around the robot (accent = protective_state).
	var ring := TorusMesh.new()
	ring.inner_radius = 1.06
	ring.outer_radius = 1.12
	ring.rings = 48
	ring.ring_segments = 6
	var mr := _add(_g, ring, Vector3(0, 0.03, 0), _safety_mat, false)
	mr.scale = Vector3(1, 0.12, 1)
	# Walkway markings out front.
	for i in range(-3, 4):
		_box(_g, Vector3(0.5, 0.012, 0.12), Vector3(i * 1.2 - 0.2, 0.004, 4.4),
			_m_hazard if i % 2 == 0 else _m_black, false)

func _build_robot():
	_arm_root = Node3D.new()
	_arm_root.name = "ArmRoot"
	_g.add_child(_arm_root)
	var p := _arm_root
	# Mounting platform: steel plate + hazard-striped kerb.
	_cyl(p, 0.98, 1.00, 0.16, Vector3(0, 0.08, 0), _m_steel_dk, true, 40)
	for i in range(0, 24):
		var a := TAU * float(i) / 24.0
		var seg := _box(p, Vector3(0.20, 0.05, 0.07),
			Vector3(sin(a) * 0.93, 0.185, cos(a) * 0.93), _m_hazard if i % 2 == 0 else _m_black, false)
		seg.rotation.y = a + PI * 0.5
	_cyl(p, 0.62, 0.55, 0.24, Vector3(0, 0.28, 0), _m_steel, true, 36)   # pedestal
	for i in range(0, 8):                                              # anchor bolts
		var a2 := TAU * float(i) / 8.0
		_cyl(p, 0.035, 0.035, 0.04, Vector3(sin(a2) * 0.55, 0.42, cos(a2) * 0.55), _m_alu, false, 8)
	# J1 — turret (rotates about the vertical axis).
	_turret = Node3D.new()
	_turret.name = "Turret"
	_turret.position = Vector3(0, 0.40, 0)
	p.add_child(_turret)
	_cyl(_turret, 0.52, 0.46, 0.20, Vector3(0, 0.09, 0), _m_robot_dk)
	_cyl(_turret, 0.46, 0.42, 0.62, Vector3(0, 0.50, 0), _m_robot)
	_cyl(_turret, 0.48, 0.48, 0.04, Vector3(0, 0.21, 0), _m_alu, false)   # J1 seal ring
	# Shoulder housing block on the front of the turret.
	_box(_turret, Vector3(0.72, 0.60, 0.58), Vector3(0, 0.70, -0.05), _m_robot)
	# J2 — shoulder (axis = X).
	_shoulder = Node3D.new()
	_shoulder.name = "Shoulder"
	_shoulder.position = Vector3(0, H0 - 0.40, 0)
	_turret.add_child(_shoulder)
	_cyl_x(_shoulder, 0.34, 0.88, Vector3.ZERO, _m_robot_dk)
	_cyl_x(_shoulder, 0.26, 0.96, Vector3.ZERO, _m_alu, false)
	# Distinguishing shoulder cap: bright hazard-striped joint ring on each flank.
	for sx in [-0.44, 0.44]:
		_cyl_x(_shoulder, 0.30, 0.06, Vector3(sx, 0, 0), _m_hazard, false)
		_cyl_x(_shoulder, 0.20, 0.045, Vector3(sx, 0, 0), _m_black, false)
	# Upper arm: thicker elliptical orange link + dark spine stripe.
	var ua := _limb(_shoulder, Vector3(0, 0.05, 0), Vector3(0, L1 - 0.05, 0), 0.30, 0.22, _m_robot)
	ua.scale = Vector3(1.0, 1.0, 0.85)
	_box(_shoulder, Vector3(0.06, L1 * 0.55, 0.38), Vector3(0.0, L1 * 0.50, -0.04), _m_robot_dk, false)
	# Counterbalance cylinder (gas spring look) beside the upper arm.
	_cyl(_shoulder, 0.07, 0.07, 0.95, Vector3(0.34, 0.45, -0.24), _m_alu, false, 12)
	_cyl(_shoulder, 0.045, 0.045, 0.45, Vector3(0.34, 0.95, -0.24), _m_steel, false, 12)
	# J3 — elbow.
	_elbow = Node3D.new()
	_elbow.name = "Elbow"
	_elbow.position = Vector3(0, L1, 0)
	_shoulder.add_child(_elbow)
	_cyl_x(_elbow, 0.28, 0.70, Vector3.ZERO, _m_robot_dk)
	_cyl_x(_elbow, 0.20, 0.78, Vector3.ZERO, _m_alu, false)
	# Distinguishing elbow cap: aluminium + black joint ring.
	for sx2 in [-0.35, 0.35]:
		_cyl_x(_elbow, 0.24, 0.05, Vector3(sx2, 0, 0), _m_black, false)
	# Forearm (thicker).
	var fa := _limb(_elbow, Vector3(0, 0.04, 0), Vector3(0, L2 - 0.10, 0), 0.24, 0.16, _m_robot)
	fa.scale = Vector3(0.95, 1.0, 0.85)
	# Dynamic hose along the forearm (energy chain look).
	_limb(_elbow, Vector3(0.0, 0.10, 0.20), Vector3(0.0, L2 - 0.10, 0.15), 0.035, 0.035, _m_cable, false)
	# J4/J5 — wrist (visually distinct slimmer joint).
	_wrist = Node3D.new()
	_wrist.name = "Wrist"
	_wrist.position = Vector3(0, L2, 0)
	_elbow.add_child(_wrist)
	_cyl(_wrist, 0.16, 0.14, 0.24, Vector3(0, -0.02, 0), _m_robot_dk)
	_cyl_x(_wrist, 0.15, 0.36, Vector3(0, 0.10, 0), _m_robot)
	_cyl_x(_wrist, 0.10, 0.42, Vector3(0, 0.10, 0), _m_alu, false)
	_cyl_x(_wrist, 0.18, 0.05, Vector3(0, 0.10, 0), _m_black, false)      # wrist joint ring
	# J6 flange + gripper (hangs along local +Y; with the IK wrist angle it points down).
	_cyl(_wrist, 0.11, 0.11, 0.12, Vector3(0, 0.25, 0), _m_alu)
	_cyl(_wrist, 0.13, 0.13, 0.04, Vector3(0, 0.32, 0), _m_black, false)
	_box(_wrist, Vector3(0.50, 0.18, 0.20), Vector3(0, 0.42, 0), _m_robot_dk)      # gripper body
	_box(_wrist, Vector3(0.46, 0.04, 0.15), Vector3(0, 0.53, 0), _m_alu, false)   # slide rail
	_cyl_z(_wrist, 0.045, 0.22, Vector3(0, 0.42, 0), _m_steel, false)              # pneumatic port
	_box(_wrist, Vector3(0.13, 0.05, 0.05), Vector3(0.0, 0.36, 0.11), _m_hazard, false)
	# Parallel jaws: slide symmetrically along X (see _apply_joints).
	_finger_l = Node3D.new()
	_finger_l.position = Vector3(-0.26, 0.0, 0.0)
	_wrist.add_child(_finger_l)
	_finger_r = Node3D.new()
	_finger_r.position = Vector3(0.26, 0.0, 0.0)
	_wrist.add_child(_finger_r)
	for f in [_finger_l, _finger_r]:
		_box(f, Vector3(0.06, 0.12, 0.17), Vector3(0, 0.56, 0), _m_steel_dk)
		_box(f, Vector3(0.03, 0.28, 0.16), Vector3(0, 0.66, 0), _m_alu)
		_box(f, Vector3(0.015, 0.12, 0.13), Vector3(0.0, TOOL_LEN - 0.05, 0), _m_black, false)  # rubber pad
	# Carried workpiece (rides between the jaws; visible only during GRIP..PLACE).
	var pm := BoxMesh.new()
	pm.size = Vector3(0.30, 0.30, 0.30)
	_carried_part = _add(_wrist, pm, Vector3(0, TOOL_LEN - 0.10, 0), _m_part)
	_carried_part.visible = false
	# Robot nameplate (static text, not telemetry).
	_label(_turret, "PG-6", Vector3(0, 0.50, 0.41), 48, 0.0035, Color(1, 1, 1, 0.9))

func _build_conveyor():
	var cx := PICK_R
	var rail_h := BELT_TOP - 0.05
	# Frame + belt (static: no fake belt motion; it is a model, not telemetry).
	_box(_g, Vector3(0.78, 0.07, 8.2), Vector3(cx, rail_h - 0.04, 0), _m_steel_dk)
	_box(_g, Vector3(0.64, 0.05, 8.2), Vector3(cx, BELT_TOP - 0.03, 0), _m_belt)
	for s in [-0.37, 0.37]:
		_box(_g, Vector3(0.05, 0.12, 8.2), Vector3(cx + s, BELT_TOP - 0.02, 0), _m_steel)
	for i in range(0, 17):
		var z := -3.8 + float(i) * 0.475
		_cyl_x(_g, 0.04, 0.70, Vector3(cx, BELT_TOP - 0.065, z), _m_roller, false)
	for z2 in [-3.6, -1.2, 1.2, 3.6]:
		for s2 in [-0.30, 0.30]:
			_box(_g, Vector3(0.06, rail_h - 0.05, 0.06), Vector3(cx + s2, (rail_h - 0.05) * 0.5, z2), _m_steel_dk)
	# Pickup marking.
	_box(_g, Vector3(0.52, 0.006, 0.52), Vector3(cx, BELT_TOP - 0.001, 0), _m_hazard, false)
	_box(_g, Vector3(0.46, 0.008, 0.46), Vector3(cx, BELT_TOP + 0.0005, 0), _m_belt, false)

func _build_pallet():
	var a := deg_to_rad(PLACE_YAW)
	var px := sin(a) * PLACE_R
	var pz := cos(a) * PLACE_R
	var pal := Node3D.new()
	pal.position = Vector3(px, 0, pz)
	pal.rotation.y = a
	_g.add_child(pal)
	_box(pal, Vector3(1.0, 0.30, 0.9), Vector3(0, 0.15, 0), _m_steel_dk)
	_box(pal, Vector3(1.06, 0.04, 0.96), Vector3(0, PALLET_TOP - 0.02, 0), _m_steel)
	_box(pal, Vector3(0.46, 0.012, 0.46), Vector3(0, PALLET_TOP + 0.003, 0), _m_hazard, false)
	_box(pal, Vector3(0.40, 0.014, 0.40), Vector3(0, PALLET_TOP + 0.006, 0), _m_black, false)
	for sx in [-0.46, 0.46]:
		for sz in [-0.38, 0.38]:
			_box(pal, Vector3(0.06, 0.30, 0.06), Vector3(sx, 0.15, sz), _m_steel)

func _build_parts():
	var pm := BoxMesh.new()
	pm.size = Vector3(0.30, 0.30, 0.30)
	_pickup_part = _add(_g, pm, Vector3(PICK_R, BELT_TOP + 0.15, 0), _m_part)
	var a := deg_to_rad(PLACE_YAW)
	_placed_part = _add(_g, pm, Vector3(sin(a) * PLACE_R, PALLET_TOP + 0.15, cos(a) * PLACE_R), _m_part)
	_placed_part.rotation.y = a
	_pickup_part.visible = true
	_placed_part.visible = false

func _post(x: float, z: float, h: float):
	_box(_g, Vector3(0.09, h, 0.09), Vector3(x, h * 0.5, z), _m_post)
	_box(_g, Vector3(0.16, 0.03, 0.16), Vector3(x, 0.015, z), _m_steel_dk, false)

func _panel(x: float, z: float, w: float, h: float, rot_y: float, y0: float = 0.22):
	var q := QuadMesh.new()
	q.size = Vector2(w, h)
	var mi := _add(_g, q, Vector3(x, y0 + h * 0.5, z), _m_fence_mesh, false)
	mi.rotation_degrees = Vector3(0, rot_y, 0)

func _build_fence():
	var h := 2.1
	var x0 := -3.2
	var x1 := 3.2
	var zb := -2.7
	var zf := 2.7
	for x in [x0, -1.07, 1.07, x1]:
		_post(x, zb, h)
	for z in [0.0, zf]:
		_post(x0, z, h)
	# Back wall (gap for the conveyor tunnel at x ~ 1.7..2.5).
	_panel((x0 - 1.07) * 0.5, zb, 1.07 - x0, h - 0.25, 0.0)
	_panel(0.0, zb, 2.14, h - 0.25, 0.0)
	_panel(2.85, zb, 0.7, h - 0.25, 0.0)
	# Left side (towards the PLC cabinet).
	_panel(x0, -1.35, 2.7, h - 0.25, 90.0)
	_panel(x0, 1.35, 2.7, h - 0.25, 90.0)
	# Right side (the belt passes through; panel only behind it).
	_panel(x1, -1.4, 2.6, h - 0.25, 90.0)
	# Top rails.
	_box(_g, Vector3(x1 - x0, 0.06, 0.06), Vector3(0, h, zb), _m_post, false)
	_box(_g, Vector3(0.06, 0.06, zf - zb), Vector3(x0, h, 0), _m_post, false)
	# Light-curtain posts at the open front + translucent protective curtain.
	for x in [x0, x1]:
		_post(x, zf, h)
		_box(_g, Vector3(0.05, h - 0.3, 0.03), Vector3(x, h * 0.5, zf + 0.06), _safety_mat, false)
	var cur := _box(_g, Vector3(x1 - x0 - 0.2, h - 0.4, 0.02),
		Vector3(0, h * 0.5 + 0.02, zf + 0.06), _curtain_mat, false)
	cur.name = "ProtectiveCurtain"

func _build_andon():
	var ax := 3.45
	var az := -2.95
	_cyl(_g, 0.18, 0.18, 0.06, Vector3(ax, 0.03, az), _m_steel_dk, false)
	_cyl(_g, 0.045, 0.045, 1.9, Vector3(ax, 0.98, az), _m_alu)
	var ys := [2.30, 2.08, 1.86]   # red, amber, green (top -> bottom)
	for i in range(0, 3):
		_cyl(_g, 0.12, 0.12, 0.19, Vector3(ax, ys[i], az), _lamp_mats[i], false)
		_cyl(_g, 0.135, 0.135, 0.025, Vector3(ax, ys[i] - 0.105, az), _m_black, false)
	_cyl(_g, 0.12, 0.10, 0.05, Vector3(ax, 2.43, az), _m_black, false)
	_andon_light = OmniLight3D.new()
	_andon_light.position = Vector3(ax, 2.1, az)
	_andon_light.omni_range = 3.5
	_andon_light.light_energy = 0.0
	add_child(_andon_light)

# ---------------------------------------------------------------------------
# PLC cabinet (open Rittal-style enclosure with a populated DIN-rail PLC)
# ---------------------------------------------------------------------------

func _led(parent: Node, name: String, pos: Vector3, size: float = 0.022) -> MeshInstance3D:
	var mat: StandardMaterial3D
	if name == "":
		mat = _m_led_off                       # unused channel: always dark
	else:
		if not _plc_leds.has(name):
			_plc_leds[name] = _emit(_dim(_plc_led_cols[name]), 0.0)
		mat = _plc_leds[name]
	return _box(parent, Vector3(size, size * 0.7, 0.012), pos, mat, false)

func _din_module(parent: Node, w: float, h: float, x: float, y: float, body: Material,
		tag: String, tag_col: Color = Color(1, 1, 1, 0.85)) -> Node3D:
	var m := Node3D.new()
	m.position = Vector3(x, y, 0)
	parent.add_child(m)
	_box(m, Vector3(w, h, 0.10), Vector3(0, 0, 0.05), body)
	_box(m, Vector3(w * 0.92, 0.012, 0.11), Vector3(0, h * 0.5 - 0.02, 0.05), _m_black, false)
	_box(m, Vector3(w * 0.92, 0.012, 0.11), Vector3(0, -h * 0.5 + 0.02, 0.05), _m_black, false)
	if tag != "":
		_label(m, tag, Vector3(0, -h * 0.5 + 0.045, 0.108), 52, 0.0014, tag_col, 0.0, 4)
	return m

func _build_plc():
	_plc_root = Node3D.new()
	_plc_root.name = "PLCCabinet"
	_plc_root.position = PLC_POS
	_plc_root.rotation_degrees = Vector3(0, PLC_YAW, 0)
	_g.add_child(_plc_root)
	var c := _plc_root
	var W := 1.30
	var H := 2.05
	var D := 0.55
	# --- enclosure shell (front open) ---------------------------------------
	_box(c, Vector3(W + 0.1, 0.12, D + 0.06), Vector3(0, 0.06, 0), _m_steel_dk)             # plinth
	_box(c, Vector3(W, H, 0.03), Vector3(0, 0.12 + H * 0.5, -D * 0.5), _m_cab)             # back
	_box(c, Vector3(0.03, H, D), Vector3(-W * 0.5, 0.12 + H * 0.5, 0), _m_cab)             # left
	_box(c, Vector3(0.03, H, D), Vector3(W * 0.5, 0.12 + H * 0.5, 0), _m_cab)              # right
	_box(c, Vector3(W + 0.04, 0.04, D + 0.04), Vector3(0, 0.12 + H, 0), _m_cab)            # roof
	_box(c, Vector3(W, 0.03, D), Vector3(0, 0.13, 0), _m_cab)                              # floor
	# Mounting plate.
	var plate_z := -D * 0.5 + 0.03
	_box(c, Vector3(W - 0.10, H - 0.16, 0.012), Vector3(0, 0.12 + H * 0.5, plate_z), _m_plate)
	var pl := Node3D.new()                                  # plate-local frame (z=0 at plate surface)
	pl.position = Vector3(0, 0.12, plate_z + 0.007)
	c.add_child(pl)
	# Wire ducts (slotted grey).
	for y in [1.78, 1.42, 0.98, 0.58]:
		_box(pl, Vector3(W - 0.14, 0.07, 0.05), Vector3(0, y, 0.025), _m_duct, false)
		for i in range(0, 22):
			_box(pl, Vector3(0.012, 0.055, 0.052), Vector3(-0.54 + i * 0.049, y, 0.026), _m_steel_dk, false)
	# DIN rails.
	for y in [1.60, 1.20, 0.78, 0.38]:
		_box(pl, Vector3(W - 0.16, 0.035, 0.012), Vector3(0, y, 0.006), _m_alu, false)
	# Row 1: main isolator + circuit breakers.
	var iso := _din_module(pl, 0.12, 0.15, -0.50, 1.60, _m_module, "MAIN")
	_cyl_z(iso, 0.04, 0.04, Vector3(0, 0.0, 0.12), _m_hazard, false)
	_box(iso, Vector3(0.10, 0.03, 0.03), Vector3(0, 0.0, 0.14), _m_black, false)
	for i in range(0, 7):
		var cb := _din_module(pl, 0.045, 0.14, -0.33 + i * 0.05, 1.60, _m_module_lt, "")
		_box(cb, Vector3(0.022, 0.04, 0.02), Vector3(0, 0.02, 0.11), _m_black, false)
	# Row 2: THE PLC (PSU, CPU, DI, DO, ETH, SAFETY RELAY) — sized so labels never overlap.
	var mods := [["PSU", 0.15], ["CPU", 0.25], ["DI", 0.13], ["DO", 0.13], ["ETH", 0.13], ["SAFE", 0.17]]
	var total := 0.0
	for m in mods:
		total += float(m[1]) + 0.012
	var cx := -total * 0.5
	var row_y := 1.20
	var rowh := 0.32
	var nodes := {}
	for m in mods:
		var w: float = m[1]
		var body: Material = _m_module_lt if m[0] == "SAFE" else _m_module
		var tcol := Color(0.1, 0.1, 0.1, 0.95) if m[0] == "SAFE" else Color(1, 1, 1, 0.9)
		nodes[m[0]] = _din_module(pl, w, rowh, cx + w * 0.5, row_y, body, m[0], tcol)
		cx += w + 0.012
	var psu: Node3D = nodes["PSU"]
	_led(psu, "", Vector3(0, 0.09, 0.106))
	_box(psu, Vector3(0.09, 0.05, 0.012), Vector3(0, 0.03, 0.106), _m_screen, false)
	var cpu: Node3D = nodes["CPU"]
	_box(cpu, Vector3(0.20, 0.085, 0.012), Vector3(0, 0.085, 0.108), _m_screen, false)
	_plc_step_label = _label(cpu, "PLC --", Vector3(0, 0.103, 0.116), 52, 0.0014, Color(0.35, 0.95, 0.65), 0.0, 3)
	_plc_cycles_label = _label(cpu, "OFFLINE", Vector3(0, 0.068, 0.116), 42, 0.0013, Color(0.6, 0.8, 0.9), 0.0, 3)
	var cnames := ["PWR", "RUN", "COMM", "FAULT", "SAFESTOP"]
	var ltxt := ["PWR", "RUN", "COMM", "FAULT", "SAFE"]
	for i in range(0, cnames.size()):
		_led(cpu, cnames[i], Vector3(-0.08, 0.012 - i * 0.026, 0.106), 0.026)
		var lb := _label(cpu, ltxt[i], Vector3(-0.060, 0.012 - i * 0.026, 0.108), 34, 0.0012, Color(0.90, 0.90, 0.95), 0.0, 2)
		lb.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		lb.offset = Vector2(0.0, 0.0)
	for key in ["DI", "DO"]:
		var mod: Node3D = nodes[key]
		for r in range(0, 4):
			_led(mod, "", Vector3(-0.030, 0.100 - r * 0.036, 0.106), 0.020)
			_led(mod, "", Vector3(0.030, 0.100 - r * 0.036, 0.106), 0.020)
	_led(nodes["DI"], "IO0", Vector3(-0.030, 0.100, 0.108), 0.020)    # channels mapped to real fields
	_led(nodes["DO"], "IO1", Vector3(-0.030, 0.100, 0.108), 0.020)
	var comm: Node3D = nodes["ETH"]
	_box(comm, Vector3(0.08, 0.05, 0.02), Vector3(0, 0.09, 0.108), _m_black, false)
	_plc_link_label = _label(comm, "QNX", Vector3(0, 0.03, 0.108), 48, 0.0016, Color(0.55, 0.80, 1.0), 0.0, 3)
	_box(nodes["SAFE"], Vector3(0.12, 0.06, 0.015), Vector3(0, 0.09, 0.108), _m_hazard, false)
	# Row 3: terminal blocks (coloured) with wires running up to the ducts.
	var cols := ["blue", "red", "black", "brown", "yellow", "white"]
	for i in range(0, 20):
		_box(pl, Vector3(0.028, 0.09, 0.05), Vector3(-0.50 + i * 0.031, 0.78, 0.03),
			_m_module_lt if i % 5 == 4 else _m_wire[cols[i % cols.size()]], false)
		_box(pl, Vector3(0.006, 0.18, 0.006), Vector3(-0.50 + i * 0.031, 0.90, 0.056), _m_wire[cols[(i + 2) % cols.size()]], false)
	# Row 4: contactors.
	for i in range(0, 5):
		var k := _din_module(pl, 0.075, 0.16, -0.46 + i * 0.085, 0.38, _m_module, "K%d" % (i + 1))
		_box(k, Vector3(0.05, 0.03, 0.02), Vector3(0, 0.03, 0.108), _m_black, false)
	# --- open door (hinged on the right, swung ~98 degrees) ----------------------
	var hinge := Node3D.new()
	hinge.position = Vector3(W * 0.5, 0.12 + H * 0.5, D * 0.5)
	hinge.rotation_degrees = Vector3(0, 98, 0)
	c.add_child(hinge)
	_box(hinge, Vector3(W - 0.02, H - 0.02, 0.035), Vector3(-(W - 0.02) * 0.5, 0, 0), _m_cab)
	_box(hinge, Vector3(0.10, 0.20, 0.03), Vector3(-W + 0.14, 0.0, 0.03), _m_black, false)       # handle
	_box(hinge, Vector3(0.58, 0.40, 0.02), Vector3(-0.62, 0.45, 0.027), _m_screen, false)        # HMI panel
	_label(hinge, "QNX 8.0 RTOS", Vector3(-0.62, 0.50, 0.040), 52, 0.0020, Color(0.35, 0.80, 1.0), 0.0, 4)
	_label(hinge, "PROTECTIVE CORE", Vector3(-0.62, 0.41, 0.040), 36, 0.0016, Color(0.8, 0.9, 1.0), 0.0, 3)
	# Nameplate above the cabinet.
	_label(c, "PLC CABINET", Vector3(0, 0.12 + H + 0.22, D * 0.5 + 0.02), 64, 0.0035, Color(0.85, 0.92, 1.0), 0.0, 8)

func _build_cabling():
	# Flexible conduit from the cabinet to the robot pedestal (static scenery).
	var pts := [
		PLC_POS + Vector3(0.55, 0.06, -0.15),
		Vector3(-3.6, 0.05, 0.50), Vector3(-2.4, 0.05, 0.20),
		Vector3(-1.4, 0.05, 0.05), Vector3(-0.95, 0.10, 0.0),
	]
	for i in range(0, pts.size() - 1):
		_limb(_g, pts[i], pts[i + 1], 0.045, 0.045, _m_cable, false)
		_sphere(_g, 0.045, pts[i + 1], _m_cable)
	_cyl(_g, 0.075, 0.075, 0.10, Vector3(-0.95, 0.12, 0.0), _m_steel, false, 12)
	_label(_g, "6-AXIS PICK & PLACE (ILLUSTRATIVE)", Vector3(0.0, 3.0, 0.0), 56, 0.0030,
		Color(1.0, 0.75, 0.40, 0.95), 0.0, 8)

# ---------------------------------------------------------------------------
# Telemetry-driven API (unchanged signatures)
# ---------------------------------------------------------------------------

func set_safety(state: String, col: Color, linked: bool, stale: bool = false):
	_state = state
	_state_col = col
	_linked = linked
	_stale = stale
	if _safety_mat == null:
		return  # parent may call before our _ready() has built materials

	var accent: Color = NEUTRAL
	var lamp_index: int = -1
	var intervention := false

	if not linked:
		accent = NEUTRAL
		lamp_index = -1
	elif stale:
		accent = WARN
		lamp_index = 1
	elif state == "NORMAL":
		accent = col
		lamp_index = 2
	elif state == "SAFE_STATE_ACTIVE":
		accent = col
		lamp_index = 0
		intervention = true
	else:
		accent = NEUTRAL   # unknown / invalid: never rendered as NORMAL
		lamp_index = -1

	_safety_mat.albedo_color = accent
	_safety_mat.emission = accent
	_safety_mat.emission_energy_multiplier = 2.2 if linked else 0.0

	for i in range(0, 3):
		var lm: StandardMaterial3D = _lamp_mats[i]
		if i == lamp_index:
			lm.albedo_color = _lamp_cols[i]
			lm.emission = _lamp_cols[i]
			lm.emission_energy_multiplier = 3.2
		else:
			lm.albedo_color = _dim(_lamp_cols[i])
			lm.emission = _dim(_lamp_cols[i])
			lm.emission_energy_multiplier = 0.0
	if _andon_light != null:
		if lamp_index >= 0:
			_andon_light.light_color = _lamp_cols[lamp_index]
			_andon_light.light_energy = 0.9
		else:
			_andon_light.light_energy = 0.0

	if intervention:
		_curtain_mat.albedo_color = Color(BAD.r, BAD.g, BAD.b, 0.45)
		_curtain_mat.emission = BAD
		_curtain_mat.emission_energy_multiplier = 1.8
	else:
		_curtain_mat.albedo_color = Color(0.15, 0.18, 0.22, 0.06)
		_curtain_mat.emission = Color(0, 0, 0)
		_curtain_mat.emission_energy_multiplier = 0.0

	_key.light_energy = 1.7 if linked else 0.55
	_fill.light_energy = 0.8 if linked else 0.2

func get_mesh_count() -> int:
	return _mesh_count

func _apply_joints():
	if _turret == null:
		return
	_turret.rotation_degrees = Vector3(0, _joints["yaw"], 0)
	_shoulder.rotation_degrees = Vector3(_joints["shoulder"], 0, 0)
	_elbow.rotation_degrees = Vector3(_joints["elbow"], 0, 0)
	_wrist.rotation_degrees = Vector3(_joints["wrist"], 0, 0)
	var grip := clampf(_joints["grip"], 0.0, 1.0)
	var cx := lerpf(0.33, 0.19, grip)       # half-gap: open -> closed on a 0.30 m part
	if _finger_l:
		_finger_l.position.x = -cx
	if _finger_r:
		_finger_r.position.x = cx

## Called by the HMI on every snapshot. Motion is frozen when the TCP link is
## down, when PLC data is unavailable, or while a protective stop is active.
func set_plc(state: String, available: bool, protective_active: bool, linked: bool):
	_plc_state = state
	_plc_available = available and linked
	_frozen = (not linked) or (not available) or protective_active
	_update_parts()
	if _frozen:
		return
	if state == "STOPPED" or not POSE_TABLE.has(state):
		return
	_jtarget = POSE_TABLE[state].duplicate()

## Workpiece visibility is derived ONLY from the live PLC state.
func _update_parts():
	if _carried_part == null:
		return
	var carrying: bool = _plc_state in ["GRIP", "LIFT", "CARRY", "PLACE"] and _plc_available
	_carried_part.visible = carrying
	if not _plc_available:
		_pickup_part.visible = true
		_placed_part.visible = false
		return
	if _plc_state in ["IDLE", "APPROACH"]:
		_pickup_part.visible = true
		_placed_part.visible = false
	elif _plc_state in ["GRIP", "LIFT", "CARRY", "PLACE"]:
		_pickup_part.visible = false
		_placed_part.visible = false
	elif _plc_state in ["RELEASE", "RETURN"]:
		_pickup_part.visible = false
		_placed_part.visible = true

func set_plc_hw(state: String, available: bool, linked: bool,
		protective_state: String, fault_active: bool, actuator_result: String):
	if _plc_root == null:
		return
	var cycle_states := ["APPROACH", "GRIP", "LIFT", "CARRY", "PLACE", "RELEASE", "RETURN"]
	var plc_live: bool = available and linked
	var run := plc_live and state in cycle_states
	var comm: bool = plc_live
	var io_a := plc_live and state in ["APPROACH", "GRIP", "LIFT"]
	var io_b := plc_live and state in ["CARRY", "PLACE", "RELEASE", "RETURN"]
	var fault: bool = plc_live and fault_active
	var safe := plc_live and (protective_state == "SAFE_STATE_ACTIVE" \
		or actuator_result == "SAFE_STOPPED")
	var pwr: bool = linked
	_set_plc_led("RUN", run)
	_set_plc_led("COMM", comm)
	_set_plc_led("IO0", io_a)
	_set_plc_led("IO1", io_b)
	_set_plc_led("FAULT", fault)
	_set_plc_led("SAFESTOP", safe)
	_set_plc_led("PWR", pwr)
	if _plc_step_label:
		_plc_step_label.text = "PLC " + state
	if _plc_cycles_label:
		_plc_cycles_label.text = "CYCLE ACTIVE" if run else "STANDBY"

func _set_plc_led(name: String, on: bool):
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

## True while anything needs per-frame rendering (arm in motion or camera moving).
func is_animating() -> bool:
	if _auto_orbit or not _camera_settled():
		return true
	if _frozen:
		return false
	for k in JOINT_KEYS:
		if absf(_joints[k] - _jtarget[k]) > 0.01:
			return true
	return false

func _process(dt: float):
	# Camera easing / auto-orbit (viewer only).
	if _auto_orbit:
		_tgt_az += dt * 9.0
	if not _camera_settled() or _auto_orbit:
		var k := minf(1.0, dt * 7.0)
		_cam_az = lerpf(_cam_az, _tgt_az, k)
		_cam_el = lerpf(_cam_el, _tgt_el, k)
		_cam_dist = lerpf(_cam_dist, _tgt_dist, k)
		_cam_tgt = _cam_tgt.lerp(_tgt_tgt, k)
		_place_camera()
	if _frozen or _jtarget.is_empty():
		return
	var t := minf(1.0, dt * ANIM_SPEED)
	for kk in JOINT_KEYS:
		_joints[kk] = lerpf(_joints[kk], _jtarget[kk], t)
	_apply_joints()

func debug_state() -> Dictionary:
	return {
		"state": _state, "linked": _linked, "stale": _stale,
		"accent": _safety_mat.albedo_color if _safety_mat != null else NEUTRAL,
		"meshes": _mesh_count,
		"plc": _plc_state, "plc_available": _plc_available,
		"frozen": _frozen, "animating": is_animating(),
		"view": _view_name,
	}
