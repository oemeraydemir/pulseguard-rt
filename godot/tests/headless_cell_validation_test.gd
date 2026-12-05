extends SceneTree
## Digital-twin validation: joint limits, reachability, collision-free transitions.
## Run: godot --headless --path . --script res://tests/headless_cell_validation_test.gd
var fails := 0
func _ck(c: bool, m: String):
	if c: print("PASS  ", m)
	else:
		fails += 1
		print("FAIL  ", m)

func _initialize():
	var m = load("res://scenes/robot_cell_3d.tscn").instantiate()
	root.add_child(m)
	await process_frame
	var P: Dictionary = m.POSE_TABLE
	var Cell = load("res://scenes/robot_cell_3d.gd")
	var order := ["IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE", "RELEASE", "RETURN"]
	for s in order:
		_ck(CellValidation.joint_limit_issues(P[s]).is_empty(), "joint limits OK in %s %s" % [s, CellValidation.joint_limit_issues(P[s])])
		_ck(CellValidation.collision_issues(P[s]).is_empty(), "no collision in static pose %s %s" % [s, CellValidation.collision_issues(P[s])])
	# reachability: fingertips must land on the intended target within 1 cm
	var a := deg_to_rad(Cell.PLACE_YAW)
	var pick := Vector3(Cell.PICK_R, Cell.BELT_TOP, 0.0)
	var place := Vector3(sin(a) * Cell.PLACE_R, Cell.PALLET_TOP, cos(a) * Cell.PLACE_R)
	_ck(CellValidation.reach_error(P["GRIP"], pick) < 0.01, "GRIP fingertips reach the belt pickup point (err %.4f m)" % CellValidation.reach_error(P["GRIP"], pick))
	_ck(CellValidation.reach_error(P["PLACE"], place) < 0.01, "PLACE fingertips reach the pallet (err %.4f m)" % CellValidation.reach_error(P["PLACE"], place))
	# every transition of the production cycle is collision-free
	for i in range(0, order.size()):
		var s1: String = order[i]
		var s2: String = order[(i + 1) % order.size()]
		var iss := CellValidation.path_issues(P[s1], P[s2])
		_ck(iss.is_empty(), "path %s -> %s collision/limit free %s" % [s1, s2, iss])
	# negative controls: the validator must actually detect problems
	var bad: Dictionary = P["GRIP"].duplicate()
	bad["elbow"] = 200.0
	_ck(not CellValidation.joint_limit_issues(bad).is_empty(), "validator detects joint-limit violation")
	var crash: Dictionary = P["PLACE"].duplicate()
	crash["yaw"] = float(P["GRIP"]["yaw"])       # pallet-height pose swung over the conveyor
	_ck(not CellValidation.collision_issues(crash).is_empty(), "validator detects a collision (pallet-height pose over the conveyor)")
	var far: Dictionary = P["IDLE"].duplicate()
	_ck(CellValidation.reach_error(far, pick) > 0.3, "validator detects unreachable/incorrect target")
	print("RESULT fails=", fails)
	print("RESULT PASS" if fails == 0 else "RESULT FAIL")
	quit(fails)
