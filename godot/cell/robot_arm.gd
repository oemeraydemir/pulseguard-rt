class_name RobotArm
extends Node3D
## Six-axis articulated industrial robot (visual only). Real joint hierarchy:
## Base > J1 Turret(Y) > J2 Shoulder(Z) > UpperArm > J3 Elbow(Z) > Forearm >
## J4 Wrist roll(Y) > J5 Wrist pitch(Z) > J6 Flange roll(Y) > 2-finger gripper.
## Each joint is its own Node3D pivot; children inherit parent motion.
## Zero pose: arm straight up. Pitch joints rotate about local Z.
## No process logic here: a controller sets targets; step(dt) only moves.
## STATUS: SOURCE_VERIFIED (gdparse), not rendered.

const ORANGE := Color(0.93, 0.36, 0.05)
const DARK := Color(0.14, 0.15, 0.17)
const METAL := Color(0.70, 0.72, 0.75)
const UPPER_LEN := 0.70
const FORE_LEN := 0.60
const TOOL_LEN := 0.22
const SHOULDER_Y := 0.55
const MAX_SPEED_DEG := 70.0

const POSES := {
	"HOME": [0.0, -10.0, -120.0, 0.0, -50.0, 0.0],
	"APPROACH": [-90.0, -20.0, -50.0, 0.0, -110.0, 0.0],
	"PICK": [-90.0, -30.0, -60.0, 0.0, -90.0, 0.0],
	"LIFT": [-90.0, -5.0, -100.0, 0.0, -75.0, 0.0],
}

var joints: Array[Node3D] = []        # J1..J6 pivots
var target_deg: Array[float] = [0.0, -10.0, -120.0, 0.0, -50.0, 0.0]
var current_deg: Array[float] = [0.0, -10.0, -120.0, 0.0, -50.0, 0.0]
var frozen := false                    # true => motion stops, pose kept
var gripper_open := 1.0                # 0 closed .. 1 open (target)
var _grip_now := 1.0
var _finger_l: MeshInstance3D
var _finger_r: MeshInstance3D
var tool_tip: Marker3D
var held: Node3D = null

func _ready() -> void:
	_build()
	_apply()

func _mesh_box(p: Node3D, s: Vector3, pos: Vector3, c: Color, metallic := 0.2) -> MeshInstance3D:
	return CellParts.box(p, s, pos, c, "", metallic, 0.45)

func _pivot(p: Node3D, nm: String, pos: Vector3) -> Node3D:
	var n := Node3D.new()
	n.name = nm
	n.position = pos
	p.add_child(n)
	return n

func _build() -> void:
	# bolted base plate with 4 anchor bolts
	_mesh_box(self, Vector3(0.62, 0.04, 0.62), Vector3(0, 0.02, 0), DARK, 0.6)
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			CellParts.cyl(self, 0.02, 0.03, Vector3(sx * 0.26, 0.055, sz * 0.26), METAL, "y", "Bolt", 0.9, 0.3)
	CellParts.cyl(self, 0.24, 0.30, Vector3(0, 0.19, 0), ORANGE, "y", "BaseColumn", 0.2, 0.45)
	# J1 turret
	var j1 := _pivot(self, "J1_Turret", Vector3(0, 0.34, 0))
	CellParts.cyl(j1, 0.22, 0.08, Vector3(0, 0.04, 0), DARK, "y", "SlewRing", 0.7, 0.4)
	_mesh_box(j1, Vector3(0.40, 0.24, 0.34), Vector3(0, 0.20, 0), ORANGE)
	# J2 shoulder (pitch about Z), housing cylinder along Z
	var j2 := _pivot(j1, "J2_Shoulder", Vector3(0, SHOULDER_Y - 0.34, 0))
	CellParts.cyl(j2, 0.13, 0.40, Vector3.ZERO, DARK, "z", "ShoulderHousing", 0.6, 0.4)
	CellParts.cyl(j2, 0.07, 0.44, Vector3.ZERO, METAL, "z", "ShoulderCap", 0.9, 0.3)
	_mesh_box(j2, Vector3(0.18, UPPER_LEN, 0.20), Vector3(0, UPPER_LEN * 0.5, 0), ORANGE)
	# J3 elbow at end of upper arm
	var j3 := _pivot(j2, "J3_Elbow", Vector3(0, UPPER_LEN, 0))
	CellParts.cyl(j3, 0.11, 0.30, Vector3.ZERO, DARK, "z", "ElbowHousing", 0.6, 0.4)
	CellParts.cyl(j3, 0.06, 0.34, Vector3.ZERO, METAL, "z", "ElbowCap", 0.9, 0.3)
	_mesh_box(j3, Vector3(0.14, FORE_LEN * 0.6, 0.15), Vector3(0, FORE_LEN * 0.3 + 0.05, 0), ORANGE)
	# J4 wrist roll (about forearm axis Y), housing narrows toward wrist
	var j4 := _pivot(j3, "J4_WristRoll", Vector3(0, FORE_LEN * 0.6 + 0.1, 0))
	CellParts.cyl(j4, 0.075, 0.18, Vector3(0, 0.0, 0), DARK, "y", "WristRollHousing", 0.6, 0.4)
	CellParts.cyl(j4, 0.062, 0.10, Vector3(0, FORE_LEN * 0.4 - 0.15, 0), ORANGE, "y", "ForearmTip", 0.2, 0.45)
	# J5 wrist pitch (about Z)
	var j5 := _pivot(j4, "J5_WristPitch", Vector3(0, FORE_LEN * 0.4 - 0.05, 0))
	CellParts.cyl(j5, 0.07, 0.16, Vector3.ZERO, DARK, "z", "WristPitchHousing", 0.6, 0.4)
	_mesh_box(j5, Vector3(0.09, 0.10, 0.09), Vector3(0, 0.08, 0), ORANGE)
	# J6 flange roll (about tool axis Y)
	var j6 := _pivot(j5, "J6_FlangeRoll", Vector3(0, 0.14, 0))
	CellParts.cyl(j6, 0.055, 0.03, Vector3.ZERO, METAL, "y", "ToolFlange", 0.9, 0.3)
	_mesh_box(j6, Vector3(0.10, 0.05, 0.07), Vector3(0, 0.04, 0), DARK, 0.6)   # gripper body
	_mesh_box(j6, Vector3(0.20, 0.015, 0.03), Vector3(0, 0.068, 0), METAL, 0.8)  # slide rail
	_finger_l = _mesh_box(j6, Vector3(0.018, 0.10, 0.04), Vector3(-0.10, 0.12, 0), METAL, 0.8)
	_finger_r = _mesh_box(j6, Vector3(0.018, 0.10, 0.04), Vector3(0.10, 0.12, 0), METAL, 0.8)
	tool_tip = Marker3D.new()
	tool_tip.name = "ToolTip"
	tool_tip.position = Vector3(0, 0.11, 0)
	j6.add_child(tool_tip)
	joints = [j1, j2, j3, j4, j5, j6]
	# gripper local axes: fingers slide along local X; tool axis is local Y (down at PICK)

func set_pose_name(nm: String) -> void:
	if POSES.has(nm):
		var arr: Array = POSES[nm]
		for i in range(6):
			target_deg[i] = float(arr[i])

func set_target(deg: Array, j1_override = null) -> void:
	for i in range(6):
		target_deg[i] = float(deg[i])
	if j1_override != null:
		target_deg[0] = float(j1_override)

func at_target(tol := 0.5) -> bool:
	for i in range(6):
		if absf(current_deg[i] - target_deg[i]) > tol:
			return false
	return absf(_grip_now - gripper_open) < 0.02

func step(dt: float) -> void:
	if frozen:
		return
	var m := MAX_SPEED_DEG * dt
	for i in range(6):
		current_deg[i] = move_toward(current_deg[i], target_deg[i], m)
	_grip_now = move_toward(_grip_now, gripper_open, 2.0 * dt)
	_apply()

func _apply() -> void:
	if joints.size() < 6:
		return
	joints[0].rotation_degrees = Vector3(0, current_deg[0], 0)
	joints[1].rotation_degrees = Vector3(0, 0, current_deg[1])
	joints[2].rotation_degrees = Vector3(0, 0, current_deg[2])
	joints[3].rotation_degrees = Vector3(0, current_deg[3], 0)
	joints[4].rotation_degrees = Vector3(0, 0, current_deg[4])
	joints[5].rotation_degrees = Vector3(0, current_deg[5], 0)
	var open := lerpf(0.035, 0.10, _grip_now)
	_finger_l.position.x = -open
	_finger_r.position.x = open

## Re-parent a package onto the tool, keeping its world transform (no teleport).
func attach(pkg: Node3D) -> void:
	if held != null:
		return
	var xf := pkg.global_transform
	pkg.get_parent().remove_child(pkg)
	tool_tip.add_child(pkg)
	pkg.global_transform = xf
	held = pkg

func detach(new_parent: Node3D) -> Node3D:
	if held == null:
		return null
	var pkg := held
	var xf := pkg.global_transform
	tool_tip.remove_child(pkg)
	new_parent.add_child(pkg)
	pkg.global_transform = xf
	held = null
	return pkg
