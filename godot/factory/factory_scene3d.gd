class_name FactoryScene3D
extends SubViewportContainer

## 3D view of the virtual factory SIMULATION TRACE (belt, four sorting arms, products, PLC lamp).  READ-ONLY.
##
## It applies exactly one recorded frame (FactoryTrace.current()) and keeps no plant model of its own: the readback dictionary
## (summary()) is what the scene shows.  Honesty rules:
##   * Arm POSE is derived from the recorded arm STATE (IDLE / BUSY / DONE) - the trace holds no joint angles, so this is a state-based
##     pose, labelled as such in the scene.  It is not kinematics and not an observation of any robot.
##   * Nothing is interpolated: the pose and product positions step with the recorded frames (held between frames).
##   * Everything is SIMULATION: not live, not QNX, not a PGRT bundle, not physical.  No control path exists here.
## This is not page 12 (the d13 four-zone twin with DWS, lanes and AMRs): that scene models a different plant, and feeding it this trace
## would show objects the simulation does not contain.

const ZONE_COL := [Color(0.90, 0.30, 0.30), Color(0.30, 0.50, 0.95), Color(0.30, 0.80, 0.45), Color(0.95, 0.80, 0.25)]
const ARM_Z := -1.1
const SHOULDER_Y := 0.5
const L1 := 0.7
const L2 := 0.7
## State-based poses: [angle of the upper arm from vertical, absolute angle of the forearm from vertical] in degrees, in the Y-Z plane.
const POSE_DEG := {0: [0.0, 0.0], 1: [50.0, 115.0], 2: [-10.0, 70.0]}
const POSE_NAME := {0: "IDLE", 1: "BUSY", 2: "DONE"}

var vp: SubViewport
var world: Node3D
var cam: Camera3D
var _belt: MeshInstance3D
var _belt_mat: StandardMaterial3D
var _lamp: MeshInstance3D
var _lamp_mat: StandardMaterial3D
var _plc_label: Label3D
var _arms: Array = []              # per arm: {"upper","fore","grip","state","wrist"}
var _products := {}                # pid -> MeshInstance3D
var _prod_state := {}              # pid -> {"code","x","cls"}
var _length := 12.0
var _pick := {1: 4.0, 2: 6.5, 3: 9.0, 4: 11.0}
var _yaw := 20.0
var _pitch := 28.0
var _dist := 7.8
var _drag := false
var _built_for := ""
var _last := {"plc_state": -1, "motion": false}

func _init() -> void:
	stretch = true
	custom_minimum_size = Vector2(640, 300)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	vp = SubViewport.new()
	vp.own_world_3d = true
	vp.msaa_3d = Viewport.MSAA_4X
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(vp)
	world = Node3D.new()
	vp.add_child(world)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.08, 0.10, 0.13)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.58, 0.65)
	env.ambient_light_energy = 0.6
	var we := WorldEnvironment.new()
	we.environment = env
	world.add_child(we)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	sun.light_energy = 1.1
	world.add_child(sun)
	cam = Camera3D.new()
	cam.fov = 50.0
	world.add_child(cam)
	set_preset("overview")

# -- scene construction (once per trace; dimensions come from the trace's plant block) ------------------------------------------------
func _mat(c: Color, rough := 0.7) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.roughness = rough
	return m

func _box(size: Vector3, pos: Vector3, m: Material) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	mi.mesh = bm
	mi.position = pos
	mi.material_override = m
	world.add_child(mi)
	return mi

func _limb(r: float, m: Material) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = r
	cm.bottom_radius = r
	cm.height = 1.0
	mi.mesh = cm
	mi.material_override = m
	world.add_child(mi)
	return mi

func _text(txt: String, pos: Vector3, size: int, col: Color) -> Label3D:
	var l := Label3D.new()
	l.text = txt
	l.position = pos
	l.font_size = size
	l.pixel_size = 0.0085
	l.modulate = col
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.no_depth_test = true
	world.add_child(l)
	return l

func build_for(tr: FactoryTrace) -> void:
	if not tr.valid:
		return
	var key := str(tr.data.get("frames_sha256", ""))
	if key == _built_for:
		return
	_built_for = key
	for c in world.get_children():
		if c is MeshInstance3D or c is Label3D:
			c.queue_free()
	_arms.clear()
	_products.clear()
	_prod_state.clear()
	var plant: Dictionary = tr.data.get("plant", {})
	_length = float(plant.get("conveyor_length_m", 12.0))
	var pk: Dictionary = plant.get("arm_pick_x", {})
	for i in range(1, 5):
		_pick[i] = float(pk.get(str(i), _pick[i]))
	_belt_mat = _mat(Color(0.20, 0.22, 0.27))
	_belt = _box(Vector3(_length, 0.10, 0.8), Vector3(_length / 2.0, 0.0, 0.0), _belt_mat)
	_box(Vector3(_length + 2.0, 0.04, 5.0), Vector3(_length / 2.0, -0.08, -0.4), _mat(Color(0.12, 0.13, 0.16)))
	_box(Vector3(0.9, 0.5, 1.1), Vector3(_length + 0.6, 0.15, 0.0), _mat(Color(0.35, 0.12, 0.12)))
	_text("reject end", Vector3(_length + 0.6, 0.85, 0.0), 28, Color(0.94, 0.31, 0.31))
	_text("infeed", Vector3(-0.2, 0.55, 0.0), 28, Color(0.55, 0.59, 0.66))
	for i in range(4):
		var px: float = _pick[i + 1]
		_box(Vector3(0.45, 0.5, 0.45), Vector3(px, 0.25, ARM_Z), _mat(Color(0.18, 0.20, 0.25), 0.4))
		var col: Color = ZONE_COL[i]
		var upper := _limb(0.07, _mat(col, 0.4))
		var fore := _limb(0.055, _mat(col.darkened(0.2), 0.4))
		var grip := _box(Vector3(0.16, 0.08, 0.16), Vector3.ZERO, _mat(Color(0.85, 0.85, 0.9), 0.3))
		_text("%s  arm %d" % [FactoryTrace.ZONES[i], i + 1], Vector3(px, 1.75, ARM_Z), 34, col)
		_arms.append({"upper": upper, "fore": fore, "grip": grip, "state": -1, "wrist": Vector3.ZERO, "x": px})
	_lamp_mat = _mat(Color(0.3, 0.3, 0.3))
	_lamp_mat.emission_enabled = true
	_lamp = MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.22
	sm.height = 0.44
	_lamp.mesh = sm
	_lamp.position = Vector3(-0.9, 1.0, ARM_Z)
	_lamp.material_override = _lamp_mat
	world.add_child(_lamp)
	_plc_label = _text("VIRTUAL PLC", Vector3(-0.9, 1.5, ARM_Z), 34, Color(0.9, 0.9, 0.9))
	_text("SIMULATION - arm pose is derived from the arm STATE, not recorded kinematics", Vector3(_length / 2.0, 2.45, ARM_Z), 30, Color(0.96, 0.72, 0.22))
	_last = {"plc_state": -1, "motion": false}
	set_preset("overview")

func _align(mi: MeshInstance3D, a: Vector3, b: Vector3) -> void:
	var d := b - a
	var len := d.length()
	if len < 0.0001:
		return
	var y := d / len
	var ref := Vector3.RIGHT if absf(y.dot(Vector3.RIGHT)) < 0.9 else Vector3.FORWARD
	var x := y.cross(ref).normalized()
	var z := x.cross(y).normalized()
	mi.transform = Transform3D(Basis(x, y * len, z), (a + b) / 2.0)

func _pose(i: int, state: int) -> void:
	var a: Dictionary = _arms[i]
	var ang: Array = POSE_DEG.get(state, POSE_DEG[0])
	var t1 := deg_to_rad(float(ang[0]))
	var t2 := deg_to_rad(float(ang[1]))
	var sh := Vector3(float(a["x"]), SHOULDER_Y, ARM_Z)
	var el := sh + Vector3(0.0, L1 * cos(t1), L1 * sin(t1))
	var wr := el + Vector3(0.0, L2 * cos(t2), L2 * sin(t2))
	_align(a["upper"], sh, el)
	_align(a["fore"], el, wr)
	(a["grip"] as MeshInstance3D).position = wr
	a["state"] = state
	a["wrist"] = wr

## Applies the trace's CURRENT frame (held).  Pure display: reads, never writes, the trace.
func apply_trace(tr: FactoryTrace) -> void:
	if not tr.valid:
		return
	build_for(tr)
	var fr: Dictionary = tr.current()
	var plc: Dictionary = fr["plc"]
	var ps := int(plc["state"])
	var motion := bool(plc["motion"])
	if ps != _last["plc_state"] or motion != _last["motion"]:
		var col := Color(0.24, 0.82, 0.54) if ps == 1 else (Color(0.96, 0.72, 0.22) if ps == 2 else Color(0.94, 0.31, 0.31))
		_lamp_mat.albedo_color = col
		_lamp_mat.emission = col
		_lamp_mat.emission_energy_multiplier = 1.5
		_belt_mat.albedo_color = Color(0.20, 0.22, 0.27) if motion else Color(0.35, 0.14, 0.14)
		_plc_label.text = "VIRTUAL PLC: %s   belt %s" % [(tr.data["labels"]["plc_state"] as Array)[clampi(ps, 0, 3)], "running" if motion else "DE-ENERGISED"]
		_last = {"plc_state": ps, "motion": motion}
	var arms: Array = fr["arms"]
	for i in range(4):
		var st := int(arms[i])
		if int((_arms[i] as Dictionary)["state"]) != st:
			_pose(i, st)
	var seen := {}
	for q in fr["products"]:
		var pid := int(q[0])
		seen[pid] = true
		var mi: MeshInstance3D = _products.get(pid, null)
		if mi == null:
			mi = MeshInstance3D.new()
			var bm := BoxMesh.new()
			bm.size = Vector3(0.28, 0.28, 0.28)
			mi.mesh = bm
			mi.material_override = _mat(ZONE_COL[clampi(int(q[1]) - 1, 0, 3)])
			world.add_child(mi)
			_products[pid] = mi
		var code := str(q[3])
		var x := float(q[2])
		mi.visible = true
		if code == "S":
			mi.position = Vector3(x, 0.62, ARM_Z + 0.55)          # lifted beside the arm that sorted it
		else:
			mi.position = Vector3(x, 0.19, 0.0)
		(mi.material_override as StandardMaterial3D).emission_enabled = (code == "S" or code == "R")
		(mi.material_override as StandardMaterial3D).emission = Color(0.24, 0.82, 0.54) if code == "S" else Color(0.94, 0.31, 0.31)
		_prod_state[pid] = {"code": code, "x": x, "cls": int(q[1])}
	for pid in _products:
		if not seen.has(pid):
			(_products[pid] as MeshInstance3D).visible = false
			_prod_state.erase(pid)

## The readback: what the scene currently shows, as plain data (used by tests; the scene keeps no other copy of the plant).
func summary() -> Dictionary:
	var arms: Array = []
	for a in _arms:
		arms.append({"state": int((a as Dictionary)["state"]), "pose": POSE_NAME.get(int((a as Dictionary)["state"]), "NONE"), "wrist": (a as Dictionary)["wrist"]})
	var prods := {}
	for pid in _products:
		var mi: MeshInstance3D = _products[pid]
		prods[pid] = {"visible": mi.visible, "pos": mi.position, "code": str((_prod_state.get(pid, {}) as Dictionary).get("code", ""))}
	return {"provenance": "SIMULATION", "plc_state": int(_last["plc_state"]), "motion": bool(_last["motion"]), "arms": arms, "products": prods,
			"belt_alert": _belt_mat != null and _belt_mat.albedo_color.r > 0.3, "lamp": _lamp_mat.albedo_color if _lamp_mat != null else Color.BLACK, "label": _plc_label.text if _plc_label != null else ""}

# -- camera ----------------------------------------------------------------------------------------------------------------------------
func set_preset(name: String) -> void:
	match name:
		"side":
			_yaw = 0.0
			_pitch = 8.0
			_dist = 9.0
		"top":
			_yaw = 0.0
			_pitch = 86.0
			_dist = 8.0
		_:
			_yaw = 18.0
			_pitch = 24.0
			_dist = 7.8
	_update_cam()

func _update_cam() -> void:
	var target := Vector3(_length / 2.0, 0.5, -0.4)
	var yaw := deg_to_rad(_yaw)
	var pitch := deg_to_rad(_pitch)
	var off := Vector3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch)) * _dist
	cam.look_at_from_position(target + off, target, Vector3.UP if _pitch < 85.0 else Vector3.FORWARD)

func _gui_input(ev: InputEvent) -> void:
	if ev is InputEventMouseButton:
		var mb := ev as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT:
			_drag = mb.pressed
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_UP:
			_dist = maxf(4.0, _dist - 0.7)
			_update_cam()
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_dist = minf(24.0, _dist + 0.7)
			_update_cam()
	elif ev is InputEventMouseMotion and _drag:
		var mm := ev as InputEventMouseMotion
		_yaw = clampf(_yaw - mm.relative.x * 0.3, -80.0, 80.0)
		_pitch = clampf(_pitch + mm.relative.y * 0.3, 5.0, 86.0)
		_update_cam()
