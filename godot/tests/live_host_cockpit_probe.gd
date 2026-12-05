extends SceneTree

## LIVE probe (not part of the standard headless suite: needs a running bridge).  Instantiates the REAL cockpit shell, lets it auto-connect to a
## bridge (COCKPIT_AUTOCONNECT=1, COCKPIT_HOST/COCKPIT_PORT) and samples what the 3D twin actually renders: carton nodes, their package-id labels and
## metadata.  With tool/host_live_stack.c this is a HOST SIMULATION end-to-end check (real model + real bridge JSON + real Godot scene); it is NOT
## a QNX test and NOT physical-equipment evidence.
## Run: COCKPIT_AUTOCONNECT=1 COCKPIT_HOST=127.0.0.1 COCKPIT_PORT=7777 godot --headless --path godot --script res://tests/live_host_cockpit_probe.gd -- [seconds=40]

var _shell: Control
var _dc
var _t0 := 0
var _secs := 40
var _samples := 0
var _live_samples := 0
var _ids := {}
var _kinds := {}
var _max_visible := 0
var _label_bad := 0
var _unavail := 0
var _zone_bad := 0
var _modes := {}

func _initialize() -> void:
	var a := OS.get_cmdline_user_args()
	if a.size() > 0 and str(a[0]).is_valid_int():
		_secs = int(a[0])
	var ps: PackedScene = load("res://cockpit/cockpit_shell.tscn")
	_shell = ps.instantiate()
	root.add_child(_shell)
	_t0 = Time.get_ticks_msec()

func _process(_dt: float) -> bool:
	var el := Time.get_ticks_msec() - _t0
	if el < 3000:
		return false
	_dc = _shell._dispatch
	if _dc != null and _dc.has_method("four_arm_cartons"):
		_samples += 1
		var mode := str(_dc.four_arm_mode())
		_modes[mode] = int(_modes.get(mode, 0)) + 1
		if mode == "LIVE":
			_live_samples += 1
		var rows: Array = _dc.four_arm_cartons()
		_max_visible = maxi(_max_visible, rows.size())
		for r in rows:
			_kinds[str(r["kind"])] = true
			if str(r["identity"]) == "KNOWN":
				_ids[int(r["package_id"])] = true
				if str(r["label"]).strip_edges().split(" ")[0] != "#%d" % int(r["package_id"]):
					_label_bad += 1
			else:
				_unavail += 1
			if int(r["zone_index"]) < 0 or int(r["zone_index"]) > 3 or str(r["zone"]) != FourArmTwinState.ZONES[int(r["zone_index"])]:
				_zone_bad += 1
	if el >= _secs * 1000:
		var ok := _live_samples > 0 and _ids.size() > 0 and _label_bad == 0 and _zone_bad == 0
		print("PROBE seconds=%d samples=%d live_samples=%d modes=%s" % [_secs, _samples, _live_samples, str(_modes)])
		print("PROBE distinct_package_ids_on_cartons=%d kinds=%s max_visible_cartons=%d label_mismatch=%d unavailable_cartons=%d zone_meta_bad=%d" % [_ids.size(), str(_kinds.keys()), _max_visible, _label_bad, _unavail, _zone_bad])
		print("RESULT %s" % ("PASS" if ok else "FAIL"))
		quit(0 if ok else 1)
		return true
	return false
