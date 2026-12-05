extends SceneTree
## Active-moment render capture for the 3D dispatch cell.
## Captures concrete pipeline-3 fixture states (NOT the empty/IDLE start row) and,
## for each frame, prints the fixture row index + t_ms + scene state (dws_step,
## rstep, amr states, package loc/color/dest) plus physical readback from the
## node tree (visible cartons, gripper-held mesh, cargo parent, AMR body colour).
## Saves PNGs + an EVIDENCE.txt report.
## Usage: godot --path godot --script res://tests/shot_dispatch_active.gd -- OUT_DIR

var _out := "artifacts/dispatch_active_frames"
var _dispatch: Control
var _rows: Array = []
var _job := 0
var _apply_frame := 0
var _queue: Array = []
var _report: Array = []

func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() > 0:
		_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	var ps = load("res://dispatch/dispatch_cell.tscn")
	if ps == null:
		print("SHOTACT fail load")
		quit(1)
		return
	_dispatch = ps.instantiate()
	root.add_child(_dispatch)
	_dispatch.autoplay = false
	var f := FileAccess.open("res://fixtures/pipeline_fixture.jsonl", FileAccess.READ)
	if f == null:
		print("SHOTACT fail fixture")
		quit(1)
		return
	while not f.eof_reached():
		var line := f.get_line().strip_edges()
		if not line.is_empty():
			_rows.append(JSON.parse_string(line))
	f.close()
	_build_queue()

# ---------------------------------------------------------------------------
# Selection of ACTIVE fixture rows (skip empty/IDLE start)
# ---------------------------------------------------------------------------

func _kind_of(row: Dictionary, kind: String) -> Array:
	var out: Array = []
	for p in row["packages"]:
		if str(p["loc"]) == kind:
			out.append(p)
	return out

func _first_kind(kind: String) -> int:
	for i in range(_rows.size()):
		if not _kind_of(_rows[i], kind).is_empty():
			return i
	return -1

func _first_stopped_with_pk() -> int:
	for i in range(_rows.size()):
		if bool(_rows[i].get("stopped", false)) and _rows[i]["packages"].size() > 0:
			return i
	return -1

func _most_packages_nonstopped() -> int:
	var best := -1
	var bestn := -1
	for i in range(_rows.size()):
		if bool(_rows[i].get("stopped", false)):
			continue
		var n: int = _rows[i]["packages"].size()
		if n > bestn:
			bestn = n
			best = i
	return best

func _first_amr_state(state: String) -> int:
	for i in range(_rows.size()):
		var amr: Array = _rows[i]["zones"].get("amr", [])
		for s in amr:
			if str(s) == state:
				return i
	return -1

func _build_queue() -> void:
	var dws := _first_kind("DWS")
	var hand := _first_kind("HAND")
	var cargo := _first_kind("CARGO")
	var stop := _first_stopped_with_pk()
	var full := _most_packages_nonstopped()
	_queue = []
	if full >= 0:
		_queue.append([full, "01_full_cell", "OVERVIEW"])
	if dws >= 0:
		_queue.append([dws, "02_dws_pass_split", "DWS"])
	if hand >= 0:
		_queue.append([hand, "03_robot_hold", "TRANSFER"])
	if cargo >= 0:
		_queue.append([cargo, "04_amr_load", "AMR"])
	if stop >= 0:
		_queue.append([stop, "05_safe_stop_frozen", "OVERVIEW"])
	var transit := _first_amr_state("DELIVERING")
	if transit >= 0:
		_queue.append([transit, "07_amr_route_transit", "AMR"])
	var reject_base := hand if hand >= 0 else full
	_queue.append([reject_base, "06_reject_demo", "REJECT"])   # synthesized reject
	print("SHOTACT queue=%d dws=%d hand=%d cargo=%d stop=%d full=%d transit=%d" % [_queue.size(), dws, hand, cargo, stop, full, transit])

# ---------------------------------------------------------------------------
# Row / scene state reporting
# ---------------------------------------------------------------------------

func _synth_reject(idx: int) -> Dictionary:
	var r = JSON.parse_string(JSON.stringify(_rows[idx]))
	var pk: Array = r["packages"]
	if pk.size() > 0:
		var p: Dictionary = pk[0]
		p["loc"] = "REJECT"
		p["dest"] = "REJECT"
		r["packages"] = pk
	return r

func _row_state_summary(idx: int, synth: bool) -> String:
	var r: Dictionary = _rows[idx] if not synth else _synth_reject(idx)
	var z: Dictionary = r["zones"]
	var sb := ""
	sb += "row=%d t_ms=%d" % [idx, int(r.get("t_ms", 0))]
	if synth:
		sb += " [SYNTHESIZED reject-demo, not in C trace]"
	sb += " | dws_step=%s" % str(r.get("dws_step", "IDLE"))
	sb += " | rstep=%s" % str(z.get("rstep", []))
	sb += " | amr=%s" % str(z.get("amr", []))
	var pk: Array = []
	for p in r["packages"]:
		pk.append("%d:%s:%s:%s" % [int(p["id"]), p["loc"], p["color"], p.get("dest", "")])
	sb += " | packages=%s" % str(pk)
	return sb

func _scene_readback() -> String:
	var vis := 0
	for id in _dispatch._pkg_nodes:
		if _dispatch._pkg_nodes[id].visible:
			vis += 1
	var held_info := ""
	var cargo_info := ""
	for pk in _dispatch._row.get("packages", []):
		var loc := str(pk["loc"])
		if loc == "HAND":
			var z := int(pk["zone"])
			var held: MeshInstance3D = _dispatch._robots[z]["held"]
			held_info = "held_mesh_visible=%s color=%s" % [held.visible, _hex(_dispatch._pkg_mat(str(pk["color"])).albedo_color)]
		elif loc == "CARGO":
			var id := int(pk["id"])
			var n: Node3D = _dispatch._pkg_nodes[id]
			cargo_info = "cargo_parent_is_amr=%s" % ("yes" if n.get_parent() != null and n.get_parent() != _dispatch._world else "no")
	var body_cols: Array = []
	for mb in _dispatch._amr_body:
		body_cols.append(_hex(mb.albedo_color))
	return "VisibleCartons=%d | hand:[%s] | cargo:[%s] | AMRbodyHex=[%s]" % [vis, held_info, cargo_info, ", ".join(body_cols)]

func _hex(c: Color) -> String:
	return c.to_html(false)

# ---------------------------------------------------------------------------
# Capture loop
# ---------------------------------------------------------------------------

func _process(_dt: float) -> bool:
	if _dispatch == null:
		return false
	if _job >= _queue.size():
		var sb := ""
		for ln in _report:
			sb += ln + "\n"
		var rf := FileAccess.open("%s/EVIDENCE.txt" % _out, FileAccess.WRITE)
		if rf != null:
			rf.store_string(sb)
			rf.close()
		print("SHOTACT done frames=%d" % _queue.size())
		quit(0)
		return true
	var entry: Array = _queue[_job]
	var kind: int = int(entry[0])
	var label := str(entry[1])
	var view := str(entry[2])
	if _apply_frame == 0:
		if label == "06_reject_demo":
			_dispatch.apply_row(_synth_reject(kind))
		else:
			_dispatch.apply_row(_rows[kind])
		_dispatch._set_view(view, true)
	_apply_frame += 1
	if _apply_frame < 20:
		return false
	var img := root.get_texture().get_image()
	var path := "%s/%s.png" % [_out, label]
	img.save_png(path)
	var state := _row_state_summary(kind, label == "06_reject_demo")
	var rb := _scene_readback()
	_report.append("%s\n   %s\n   readback: %s" % [label, state, rb])
	print("SHOTACT %s.png | %s | %s" % [label, state, rb])
	_job += 1
	_apply_frame = 0
	return false
