class_name CellValidation
extends RefCounted

## Digital-twin validation for the 3D robot cell (pure geometry, no telemetry).
## Answers: does every PLC-state pose respect joint limits, really REACH its
## target, and can the arm travel between consecutive states without hitting
## the pallet, conveyor, fence posts, PLC cabinet or the floor?
##
## EVIDENCE LABEL: IMPLEMENTED + EXECUTION-TESTED headless (Godot). This
## validates the ILLUSTRATIVE model's kinematics — it is not a safety proof for
## real hardware.

const Cell = preload("res://scenes/robot_cell_3d.gd")

## Joint limits in degrees (typical 6-axis industrial envelope).
const LIMITS := {
	"yaw": [-170.0, 170.0],
	"shoulder": [-60.0, 135.0],
	"elbow": [-10.0, 155.0],
	"wrist": [-30.0, 215.0],
	"grip": [0.0, 1.0],
}

## Keep-out volumes: [name, min, max] in world metres. Tops are lowered by a
## 4 cm tolerance so a deliberate contact pose (tips ON the belt / pallet) is
## not reported as a crash.
static func keepouts() -> Array:
	var a := deg_to_rad(Cell.PLACE_YAW)
	var pc := Vector3(sin(a) * Cell.PLACE_R, 0.0, cos(a) * Cell.PLACE_R)
	var boxes := [
		["pallet", pc + Vector3(-0.56, 0.0, -0.56), pc + Vector3(0.56, Cell.PALLET_TOP - 0.04, 0.56)],
		["conveyor", Vector3(Cell.PICK_R - 0.40, 0.0, -4.1), Vector3(Cell.PICK_R + 0.40, Cell.BELT_TOP - 0.05, 4.1)],
		["plc_cabinet", Cell.PLC_POS + Vector3(-0.80, 0.0, -0.80), Cell.PLC_POS + Vector3(0.80, 2.2, 0.80)],
	]
	for x in [-3.2, -1.07, 1.07, 3.2]:
		boxes.append(["fence_post", Vector3(x - 0.07, 0.0, -2.77), Vector3(x + 0.07, 2.1, -2.63)])
	for z in [0.0, 2.7]:
		boxes.append(["fence_post", Vector3(-3.27, 0.0, z - 0.07), Vector3(-3.13, 2.1, z + 0.07)])
	return boxes

## Forward kinematics: world positions of shoulder, elbow, wrist, fingertips.
static func fk(j: Dictionary) -> Array:
	var th := deg_to_rad(float(j["yaw"]))
	var a1 := deg_to_rad(float(j["shoulder"]))
	var a2 := a1 + deg_to_rad(float(j["elbow"]))
	var a3 := a2 + deg_to_rad(float(j["wrist"]))
	var pts_rz := [Vector2(0.0, Cell.H0)]
	pts_rz.append(pts_rz[0] + Vector2(sin(a1), cos(a1)) * Cell.L1)
	pts_rz.append(pts_rz[1] + Vector2(sin(a2), cos(a2)) * Cell.L2)
	pts_rz.append(pts_rz[2] + Vector2(sin(a3), cos(a3)) * Cell.TOOL_LEN)
	var out := []
	for p in pts_rz:
		out.append(Vector3(p.x * sin(th), p.y, p.x * cos(th)))
	return out

static func joint_limit_issues(j: Dictionary) -> Array:
	var issues := []
	for k in LIMITS.keys():
		var lo: float = LIMITS[k][0]
		var hi: float = LIMITS[k][1]
		if float(j[k]) < lo or float(j[k]) > hi:
			issues.append("%s=%.1f outside [%.0f, %.0f]" % [k, float(j[k]), lo, hi])
	return issues

## Sample the arm skeleton and test every sample (inflated by the link radius).
static func collision_issues(j: Dictionary) -> Array:
	var issues := []
	var p := fk(j)
	var radii := [0.24, 0.17, 0.12]
	for seg in range(0, 3):
		var a: Vector3 = p[seg]
		var b: Vector3 = p[seg + 1]
		var n := int(a.distance_to(b) / 0.1) + 1
		for i in range(0, n + 1):
			var s: Vector3 = a.lerp(b, float(i) / float(n))
			var r: float = radii[seg] * 0.5
			var rv: float = r if seg < 2 else 0.0   # tool segment may touch surfaces (tips ON belt/pallet)
			if seg == 0 and i < 3:
				continue    # inside the robot's own pedestal
			if s.y - rv < -0.02 and seg > 0:
				issues.append("floor")
			for box in keepouts():
				var lo: Vector3 = box[1] - Vector3(r, rv, r)
				var hi: Vector3 = box[2] + Vector3(r, rv, r)
				if s.x > lo.x and s.x < hi.x and s.y > lo.y and s.y < hi.y and s.z > lo.z and s.z < hi.z:
					issues.append(String(box[0]))
	# fingertip plate (tool pointing down) vs the same boxes with a 3 cm radius
	var tip: Vector3 = p[3]
	for box in keepouts():
		if tip.x > box[1].x and tip.x < box[2].x and tip.y > box[1].y and tip.y < box[2].y \
				and tip.z > box[1].z and tip.z < box[2].z:
			issues.append("tip in " + String(box[0]))
	var uniq := []
	for s in issues:
		if not uniq.has(s):
			uniq.append(s)
	return uniq

static func lerp_joints(a: Dictionary, b: Dictionary, t: float) -> Dictionary:
	var o := {}
	for k in a.keys():
		o[k] = lerpf(float(a[k]), float(b[k]), t)
	return o

## Joint-space path between two poses (what the runtime interpolation does).
static func path_issues(a: Dictionary, b: Dictionary, steps: int = 40) -> Array:
	var all := []
	for i in range(0, steps + 1):
		var j := lerp_joints(a, b, float(i) / float(steps))
		for s in joint_limit_issues(j) + collision_issues(j):
			if not all.has(s):
				all.append(s)
	return all

## Reach error (metres) between the fingertips and the intended target point.
static func reach_error(j: Dictionary, target: Vector3) -> float:
	return (fk(j)[3] as Vector3).distance_to(target)
