extends Node3D
## PulseGuard RT - Smart Sorting Cell scene controller (VISUALISATION ONLY).
## - Builds the cell from CellParts / CellEquipment / RobotArm.
## - Holds NO production state machine. Live mode: apply_telemetry(snap) only
##   translates bridge schema-1.1 fields into display targets.
## - Without telemetry the data source is "SIMULATED PREVIEW": a scripted pose
##   playlist for visual inspection, labelled as such, not production logic.
## - SAFE_STOP / stale / disconnected => set_frozen(true): belt + robot stop.
##   Engine.time_scale is NOT touched; UI/telemetry/_process keep running.
## STATUS: SOURCE_VERIFIED (gdparse), VISUAL_ACCEPTANCE_PENDING.

const BELT_Y := 0.82
const BELT_Z := 1.0
const BELT_LEN := 6.0
const BELT_CX := -2.6
const BELT_W := 0.7
const PKG := 0.14
const BELT_SPEED := 0.35
const PICK_X := 0.0
const R := 1.0   # robot reach radius at PICK pose

var robot: RobotArm
var conveyor: Node3D
var andon: Node3D
var cams: Dictionary = {}
var cam: Camera3D
var hud: Label
var belt_running := true
var frozen := false
var data_source := "SIMULATED PREVIEW"   # or LIVE_QNX_TELEMETRY / STALE / DISCONNECTED / REPLAY
var replay_active := false
var _rec: Array = []                     # recorded SIM_OBSERVATION events of the selected bundle (validated)
var _rec_i := -1
var _rec_run := ""
var _rec_rejected := 0
var _rec_dup := 0
var _rec_noseq := 0
var _rec_ref := ""
var replay_playing := false
var _rec_prev_session := ""
var _rec_note := ""
var _replay_acc := 0.0
var _replay_end := false
const REPLAY_STEP_S := 1.0          # playback pace: one RECORDED observation per second (not recorded timing)
var protective_text := "n/a (no telemetry)"
var packages: Array[MeshInstance3D] = []
var _weight_label: Label3D
var _t := 0.0
var preview_on := true
var _pv_step := 0
var _pv_wait := 0.0
var _pv_dest := 0
var _fall: Dictionary = {}   # pkg -> target_y (simple gravity drop on release)
var client: BridgeClient = null     # read-only observer; never sends
var _bridge_text := "no bridge (preview)"
const STALE_AFTER_MS := 2000

const DEST_J1 := {"STATION_A": 0.0, "STATION_B": 45.0, "STATION_C": 90.0,
	"MANUAL_INSPECTION": 180.0, "REJECT": -45.0}
const PKG_COLORS := [Color(0.2, 0.8, 0.3), Color(0.2, 0.4, 0.9), Color(0.9, 0.2, 0.2), Color(0.95, 0.8, 0.2)]

func _ready() -> void:
	add_to_group("smart_cell")
	_build_world()
	_build_cameras()
	_build_hud()
	set_camera("overview")
	_setup_bridge()

func _build_world() -> void:
	# floor + lighting
	var fl := CellParts.box(self, Vector3(16, 0.1, 11), Vector3(-1.5, -0.05, 0), Color(0.30, 0.32, 0.35), "Floor", 0.0, 0.9)
	fl.name = "Floor"
	CellParts.box(self, Vector3(12.2, 0.004, 5.2), Vector3(-1.7, 0.002, 0.1), Color(0.78, 0.64, 0.10), "SafetyZoneMarking")
	CellParts.box(self, Vector3(12.0, 0.006, 5.0), Vector3(-1.7, 0.003, 0.1), Color(0.26, 0.28, 0.31), "ZoneInner")
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-55, -35, 0)
	sun.light_energy = 1.1
	sun.shadow_enabled = true
	add_child(sun)
	var fill := OmniLight3D.new()
	fill.position = Vector3(-2, 4, 1)
	fill.light_energy = 0.6
	fill.omni_range = 14.0
	add_child(fill)
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.10, 0.12, 0.15)
	e.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	e.ambient_light_color = Color(0.55, 0.58, 0.64)
	e.ambient_light_energy = 0.6
	env.environment = e
	add_child(env)
	# robot at origin
	robot = RobotArm.new()
	robot.name = "Robot"
	add_child(robot)
	# conveyor + weigh + sensors
	conveyor = CellParts.build_conveyor(BELT_LEN, BELT_W, BELT_Y)
	conveyor.position = Vector3(BELT_CX, 0, BELT_Z)
	add_child(conveyor)
	var weigh := CellEquipment.build_weigh_station(BELT_W)
	weigh.position = Vector3(-2.0, 0, BELT_Z)
	add_child(weigh)
	_weight_label = weigh.get_node("WeightText") as Label3D
	CellParts.build_photo_sensor(self, -5.0, BELT_Y, BELT_W, "PE1 INFEED").get("root").position += Vector3(0, 0, BELT_Z)
	CellParts.build_photo_sensor(self, -3.4, BELT_Y, BELT_W, "PE2 DETECT").get("root").position += Vector3(0, 0, BELT_Z)
	CellParts.build_photo_sensor(self, -0.3, BELT_Y, BELT_W, "PE3 PICK").get("root").position += Vector3(0, 0, BELT_Z)
	CellParts.box(self, Vector3(0.04, 0.12, BELT_W), Vector3(0.30, BELT_Y + 0.06, BELT_Z), CellParts.STEEL_DK, "EndStop")
	# stations A/B/C (radius R around robot), inspection, reject
	var cols := {"A": CellParts.GREEN, "B": Color(0.2, 0.45, 0.95), "C": CellParts.RED}
	var angs := {"A": 0.0, "B": 45.0, "C": 90.0}
	for k in ["A", "B", "C"]:
		var st := CellEquipment.build_station(k, cols[k])
		var a: float = deg_to_rad(angs[k])
		st.position = Vector3(cos(a) * R, 0, -sin(a) * R)
		add_child(st)
	var tbl := CellEquipment.build_inspection_table()
	tbl.position = Vector3(-R - 0.2, 0, 0)
	tbl.rotation_degrees = Vector3(0, 90, 0)
	add_child(tbl)
	var ch := CellEquipment.build_reject_chute()
	ch.position = Vector3(1.15, 0, 0.75)
	ch.rotation_degrees = Vector3(0, 90, 0)
	add_child(ch)
	# fence (open infeed on -X), door on back wall, light curtain at infeed
	var pts := [Vector3(-6.0, 0, -2.2), Vector3(2.6, 0, -2.2), Vector3(2.6, 0, 2.4), Vector3(-6.0, 0, 2.4)]
	add_child(CellEquipment.build_fence(pts, 0))
	var lc := CellEquipment.build_light_curtain(BELT_W + 0.9, 0.7)
	lc.position = Vector3(-5.8, -0.9 + BELT_Y - 0.0, BELT_Z)
	add_child(lc)
	# e-stops at door and infeed, plus andon
	var es1 := CellEquipment.build_estop("E-STOP 1 (DOOR)")
	es1.position = Vector3(-0.2, 0, -2.5)
	add_child(es1)
	var es2 := CellEquipment.build_estop("E-STOP 2 (INFEED)")
	es2.position = Vector3(-5.6, 0, 2.7)
	add_child(es2)
	andon = CellEquipment.build_andon()
	andon.position = Vector3(2.4, 2.0, -2.0)
	add_child(andon)
	CellEquipment.set_andon(andon, "AndonAmber")
	# PLC cabinet outside the fence, facing +X
	var cab := CellParts.build_plc_cabinet()
	cab.position = Vector3(3.5, 0, 0.4)
	cab.rotation_degrees = Vector3(0, 90, 0)
	add_child(cab)
	# IoT sensors on fence post/wall (cables to a DIN-rail gateway are symbolic)
	var iot := [["TEMP", Vector3(-4.5, 1.3, -2.15)], ["HUM", Vector3(-4.0, 1.3, -2.15)],
		["LUX", Vector3(-3.5, 1.3, -2.15)], ["CO2", Vector3(-3.0, 1.3, -2.15)]]
	for d in iot:
		var s := CellEquipment.build_iot_sensor(d[0])
		s.position = d[1]
		add_child(s)
	var vib := CellEquipment.build_iot_sensor("VIB", Vector3(0, -0.2, 0.1))
	vib.position = Vector3(BELT_CX + BELT_LEN * 0.5 + 0.3, BELT_Y + 0.06, BELT_Z + BELT_W * 0.5 + 0.3)
	add_child(vib)
	var mtemp := CellEquipment.build_iot_sensor("M-TEMP")
	mtemp.position = Vector3(BELT_CX + BELT_LEN * 0.5 + 0.55, BELT_Y - 0.17, BELT_Z + BELT_W * 0.5 + 0.30)
	add_child(mtemp)
	var en := CellEquipment.build_iot_sensor("ENERGY")
	en.position = Vector3(3.1, 1.6, -0.7)
	add_child(en)
	# packages on belt (queue, spaced)
	for i in range(4):
		_spawn_package(Vector3(-4.6 + i * 0.7, BELT_Y + PKG * 0.5 + 0.0125, BELT_Z), PKG_COLORS[i % 4])
	_set_weight_text(null)

func _spawn_package(pos: Vector3, c: Color) -> MeshInstance3D:
	var p := CellParts.box(self, Vector3(PKG, PKG, PKG), pos, c, "Package", 0.0, 0.8)
	CellParts.box(p, Vector3(PKG + 0.002, 0.012, 0.03), Vector3(0, 0.0, 0), c.darkened(0.45), "Tape")
	packages.append(p)
	return p

func _build_cameras() -> void:
	cam = Camera3D.new()
	cam.name = "Camera"
	cam.fov = 55.0
	add_child(cam)
	cams = {
		"overview": [Vector3(-4.5, 5.2, 8.0), Vector3(-0.8, 0.8, 0.0)],
		"conveyor": [Vector3(-3.0, 1.9, 3.4), Vector3(-2.6, 0.8, 1.0)],
		"robot": [Vector3(2.2, 2.0, 2.6), Vector3(0.3, 0.9, 0.0)],
		"plc": [Vector3(6.2, 1.5, 1.2), Vector3(3.5, 1.0, 0.4)],
		"weigh": [Vector3(-2.0, 1.5, 2.6), Vector3(-2.0, 0.85, 1.0)],
		"sorting": [Vector3(0.2, 3.6, -3.6), Vector3(0.1, 0.5, 0.3)],
		"safety": [Vector3(-7.0, 2.6, 3.8), Vector3(-5.0, 1.0, 1.0)],
	}

func set_camera(nm: String) -> void:
	if not cams.has(nm):
		return
	var c: Array = cams[nm]
	cam.position = c[0]
	cam.look_at(c[1], Vector3.UP)

func _build_hud() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	hud = Label.new()
	hud.position = Vector2(12, 8)
	hud.add_theme_font_size_override("font_size", 16)
	layer.add_child(hud)
	var back := Button.new()
	back.text = "BACK TO COCKPIT"
	back.focus_mode = Control.FOCUS_NONE
	back.position = Vector2(12, 120)
	back.pressed.connect(func(): get_tree().change_scene_to_file("res://main.tscn"))
	layer.add_child(back)

# ---------------------------------------------------------------- bridge (RO)
func _setup_bridge() -> void:
	var root := get_tree().root
	if not (root.has_meta("pg_bridge_host") and root.has_meta("pg_bridge_port")):
		return
	var h := str(root.get_meta("pg_bridge_host"))
	var p := int(root.get_meta("pg_bridge_port"))
	if h.is_empty() or p <= 0 or p > 65535:
		return
	client = BridgeClient.new()
	add_child(client)
	client.snapshot_received.connect(_on_snapshot)
	client.status_changed.connect(_on_bridge_status)
	_bridge_text = "connecting %s:%d" % [h, p]
	data_source = "DISCONNECTED"
	preview_on = false
	# Live mode: schema 1.1 has NO package positions and no belt state, so the
	# demo packages and belt motion are hidden/stopped instead of being shown as real.
	for pk in packages:
		pk.visible = false
	belt_running = false
	set_frozen(true)
	client.start(h, p)

func _on_snapshot(snap: Dictionary) -> void:
	if replay_active:
		return                       # a recorded replay is never overwritten by live data; leave it with the backslash key
	_bridge_text = "connected"
	apply_telemetry(snap, false)

func _on_bridge_status(st: int, detail: String) -> void:
	_bridge_text = "%s (%s)" % [BridgeClient.Status.keys()[st], detail]
	if st != BridgeClient.Status.CONNECTED:
		data_source = "DISCONNECTED"
		protective_text = "UNKNOWN (bridge not connected)"
		set_frozen(true)

# ------------------------------------------------------------ recorded replay
## Called (group "smart_cell") by the Evidence Explorer when the selected bundle changes.  Loads only SIM_OBSERVATION
## events of THIS run that declare simulated=true / physical=false; anything else is counted as rejected.  Nothing is
## replayed automatically: the operator steps with ] and [ and leaves with the backslash key.
func set_recorded_run(run_dir: String, run_id: String) -> void:
	_rec.clear()
	_rec_i = -1
	_rec_rejected = 0
	_rec_dup = 0
	_rec_noseq = 0
	_rec_run = run_id
	if replay_active:
		exit_replay()
	if run_dir.is_empty():
		return
	var raw := EvidenceIndex.load_raw_events(run_dir)
	var seen_seq := {}
	for e in (raw["events"] as Array):
		if typeof(e) != TYPE_DICTIONARY or str((e as Dictionary).get("event_type", "")) != "SIM_OBSERVATION":
			continue
		var pl = e.get("payload", {})
		if str(e.get("run_id", "")) != run_id or typeof(pl) != TYPE_DICTIONARY or pl.get("simulated", false) != true or pl.get("physical", true) != false:
			_rec_rejected += 1
			continue
		# Ordering relies ONLY on the bundle's event seq.  An event without an integer seq cannot be ordered and is
		# skipped (counted); a repeated seq is a duplicate and only the first is kept (counted).  Nothing is invented.
		var sq = e.get("seq", null)
		if not (sq is int or (sq is float and float(sq) == floor(float(sq)))):
			_rec_noseq += 1
			continue
		if seen_seq.has(int(sq)):
			_rec_dup += 1
			continue
		seen_seq[int(sq)] = true
		_rec.append(e)
	# Deterministic order: by the event sequence number of the bundle (the only ordering the evidence guarantees).
	_rec.sort_custom(func(a, b): return int(a.get("seq", 0)) < int(b.get("seq", 0)))

func replay_toggle_play() -> void:
	if _rec.is_empty():
		return
	if replay_playing:
		replay_playing = false                 # pause: the current observation stays displayed
		return
	if _replay_end or _rec_i >= _rec.size() - 1:
		_rec_i = -1                            # restart from the first recorded observation
		_replay_end = false
	replay_playing = true
	_replay_acc = REPLAY_STEP_S                # show the next observation immediately

func replay_step(delta: int) -> void:
	if _rec.is_empty():
		return
	replay_playing = false                     # manual stepping pauses playback
	_rec_i = clampi(_rec_i + delta, 0, _rec.size() - 1)
	_replay_end = _rec_i >= _rec.size() - 1
	apply_recorded(_rec[_rec_i])

## Shows ONE recorded simulated plant observation.  Everything displayed is recorded, simulated and bridge-reported:
## not live, not physical, not verified.  The package POSITION is not recorded by the telemetry schema, so none is
## shown; the robot pose comes from the recorded sorting step via the same mapping as live telemetry.
func apply_recorded(ev: Dictionary) -> void:
	var p: Dictionary = ev["payload"]
	var sess := str(p.get("bridge_session", ""))
	_rec_note = ""
	if not _rec_prev_session.is_empty() and not sess.is_empty() and sess != _rec_prev_session:
		_rec_note = " · BRIDGE SESSION CHANGED (bridge restart) — values before/after are not one continuous stream"
	if sess.is_empty():
		_rec_note += " · bridge session NOT RECORDED"
	_rec_prev_session = sess
	replay_active = true
	preview_on = false
	data_source = "REPLAY"
	_bridge_text = "replay (not connected)"
	protective_text = "NOT PART OF THIS RECORDING (plant model only; protective state is shown only from live/verified sources)"
	set_frozen(false)
	_set_weight_text(p.get("package_weight_g", null))
	_apply_sorting_pose(str(p.get("sorting_step", "UNKNOWN")), str(p.get("package_destination", "UNKNOWN")))
	_rec_ref = "bundle %s · SIM_OBSERVATION event seq %s (%d/%d)%s · reported by telemetry_bridge · package %s → %s · position NOT RECORDED" % [
		_rec_run, str(ev.get("seq", "?")), _rec_i + 1, _rec.size(), " · PLAYING" if replay_playing else (" · END OF RECORDING" if _replay_end else " · PAUSED"), str(p.get("package_id")), str(p.get("package_destination"))]
	if _rec_dup > 0 or _rec_noseq > 0:
		_rec_ref += " · %d duplicate-seq event(s) skipped, %d without seq skipped" % [_rec_dup, _rec_noseq]
	_rec_ref += _rec_note

func exit_replay() -> void:
	_rec_prev_session = ""
	_rec_note = ""
	replay_playing = false
	_replay_end = false
	replay_active = false
	_rec_i = -1
	_rec_ref = ""
	data_source = "DISCONNECTED" if client == null else "STALE"
	protective_text = "UNKNOWN (replay ended; waiting for telemetry)"
	set_frozen(true)

func _motion_text() -> String:
	if data_source == "REPLAY":
		return "REPLAYING RECORDED SIMULATION (not live, not physical)"
	return "FROZEN" if frozen else "ACTIVE"

# ----------------------------------------------------------------- control API
func set_frozen(f: bool) -> void:
	frozen = f
	robot.frozen = f
	CellEquipment.set_andon(andon, "AndonRed" if f else "AndonGreen")

func set_belt_running(r: bool) -> void:
	belt_running = r

func _set_weight_text(grams) -> void:
	if grams == null:
		_weight_label.text = "-- UNKNOWN --"
		_weight_label.modulate = Color(0.55, 0.60, 0.66)
	else:
		_weight_label.text = "%d g" % int(grams)
		_weight_label.modulate = Color(0.4, 1.0, 0.5)

## Display-only translation of bridge schema 1.1. Nothing is decided here.
func apply_telemetry(snap: Dictionary, stale_or_disconnected := false) -> void:
	preview_on = false
	if stale_or_disconnected or bool(snap.get("stale", false)):
		data_source = "STALE"
		set_frozen(true)
		protective_text = "UNKNOWN (stale/disconnected)"
		return
	data_source = "LIVE_QNX_TELEMETRY"
	protective_text = str(snap.get("protective_state", "UNKNOWN"))
	var prot_ok := protective_text == "NORMAL"
	set_frozen(not prot_ok)
	if not prot_ok:
		return
	CellEquipment.set_andon(andon, "AndonGreen")
	_set_weight_text(snap.get("package_weight_g", null))
	var step := str(snap.get("sorting_step", "UNKNOWN"))
	var dest := str(snap.get("package_destination", "UNKNOWN"))
	_apply_sorting_pose(step, dest)
	# NOTE: package attach/detach from live telemetry is NOT wired yet (needs
	# a per-package position feed that schema 1.1 does not provide).

## Maps a reported sorting step/destination to the simulated robot pose.  Used by BOTH live telemetry and recorded
## replay so the two cannot drift.  This drives a SIMULATED model only; it is not a physical robot command.
func _apply_sorting_pose(step: String, dest: String) -> void:
	var j1: float = float(DEST_J1.get(dest, 0.0))
	match step:
		"ROBOT_APPROACH", "CONVEYOR_INDEXING":
			robot.set_pose_name("APPROACH"); robot.gripper_open = 1.0
		"ROBOT_GRIP":
			robot.set_pose_name("PICK"); robot.gripper_open = 0.0
		"ROBOT_LIFT":
			robot.set_pose_name("LIFT"); robot.gripper_open = 0.0
		"ROBOT_TRANSFER":
			robot.set_pose_name("LIFT"); robot.target_deg[0] = j1; robot.gripper_open = 0.0
		"ROBOT_PLACE", "DESTINATION_VERIFY":
			robot.set_pose_name("PICK"); robot.target_deg[0] = j1; robot.gripper_open = 0.0
		"PACKAGE_COMPLETE", "MANUAL_INSPECTION", "REJECT_ROUTE":
			robot.set_pose_name("PICK"); robot.target_deg[0] = j1; robot.gripper_open = 1.0
		"PROCESS_FAULT", "SAFE_STOPPED":
			set_frozen(true)
		_:
			robot.set_pose_name("HOME"); robot.gripper_open = 1.0


# ------------------------------------------------------------------- process
func _replay_tick(dt: float) -> void:
	if not replay_playing or _rec.is_empty():
		return
	_replay_acc += dt
	if _replay_acc < REPLAY_STEP_S:
		return
	_replay_acc = 0.0
	if _rec_i >= _rec.size() - 1:
		replay_playing = false                 # defined termination at the last recorded observation
		_replay_end = true
		return
	_rec_i += 1
	_replay_end = _rec_i >= _rec.size() - 1
	apply_recorded(_rec[_rec_i])

func _process(dt: float) -> void:
	_replay_tick(dt)
	_t += dt
	if client != null and data_source == "LIVE_QNX_TELEMETRY" and client.last_message_age_msec() > STALE_AFTER_MS:
		data_source = "STALE"
		protective_text = "UNKNOWN (no data for >%d ms)" % STALE_AFTER_MS
		set_frozen(true)
	if not frozen:
		robot.step(dt)
		if belt_running:
			var bm := conveyor.get_meta("belt_mat") as StandardMaterial3D
			bm.uv1_offset.x = fmod(bm.uv1_offset.x + BELT_SPEED * dt / BELT_LEN * 6.0, 1.0)
			_move_belt_packages(dt)
		_update_falls(dt)
		if preview_on and data_source == "SIMULATED PREVIEW":
			_preview(dt)
	var age := "-" if client == null else str(client.last_message_age_msec()) + " ms"
	hud.text = "PulseGuard RT - Smart Sorting Cell\nDATA SOURCE: %s | BRIDGE: %s | AGE: %s\nPROTECTIVE: %s\nMOTION: %s\n%s\nKeys: 1-7 cameras | P preview | F simulated freeze | B belt" % [
		data_source, _bridge_text, age, protective_text, _motion_text(), TwinProvenance.hud_line(data_source) + (("\nREPLAY: " + _rec_ref) if replay_active else (("\nRecorded simulation available: %d event(s) in selected bundle — Space play/pause, ] next, [ previous" % _rec.size()) if not _rec.is_empty() else ""))]

func _move_belt_packages(dt: float) -> void:
	# packages ride the belt; spacing enforced so they never overlap
	var order: Array[MeshInstance3D] = []
	for p in packages:
		if p.get_parent() == self and absf(p.position.z - BELT_Z) < 0.01 and p.position.y < BELT_Y + 0.2:
			order.append(p)
	order.sort_custom(func(a, b): return a.position.x > b.position.x)
	var limit := PICK_X + 0.0
	for p in order:
		var nx := p.position.x + BELT_SPEED * dt
		nx = minf(nx, limit)
		p.position.x = nx
		limit = nx - (PKG + 0.12)

func _update_falls(dt: float) -> void:
	for p in _fall.keys():
		var ty: float = _fall[p]
		var pk := p as Node3D
		pk.position.y = maxf(ty, pk.position.y - 1.2 * dt)
		if pk.position.y <= ty:
			_fall.erase(p)

# ---- scripted preview (SIMULATED PREVIEW only; not production logic) -------
func _lead_package() -> MeshInstance3D:
	var best: MeshInstance3D = null
	for p in packages:
		if p.get_parent() == self and absf(p.position.z - BELT_Z) < 0.01 and p.position.y < BELT_Y + 0.2:
			if best == null or p.position.x > best.position.x:
				best = p
	return best

func _preview(dt: float) -> void:
	if _pv_wait > 0.0:
		_pv_wait -= dt
		return
	var dests := ["STATION_A", "STATION_B", "STATION_C", "MANUAL_INSPECTION", "REJECT"]
	var j1: float = float(DEST_J1[dests[_pv_dest % 5]])
	match _pv_step:
		0:   # approach above pickup
			robot.set_pose_name("APPROACH"); robot.gripper_open = 1.0; _pv_step = 1
		1:
			if robot.at_target() and _lead_package() != null and _lead_package().position.x > PICK_X - 0.02:
				robot.set_pose_name("PICK"); _pv_step = 2
		2:
			if robot.at_target():
				robot.gripper_open = 0.0; _pv_step = 3
		3:
			if robot.at_target():
				var p := _lead_package()
				if p != null:
					robot.attach(p)
					p.position = Vector3(0, 0.016, 0)
					p.rotation = Vector3.ZERO
					p.global_rotation = Vector3.ZERO
				robot.set_pose_name("LIFT"); _pv_step = 4
		4:
			if robot.at_target():
				robot.set_pose_name("LIFT"); robot.target_deg[0] = j1; _pv_step = 5
		5:
			if robot.at_target():
				robot.set_pose_name("PICK"); robot.target_deg[0] = j1; _pv_step = 6
		6:
			if robot.at_target():
				robot.gripper_open = 1.0; _pv_step = 7
		7:
			if robot.at_target():
				var p := robot.detach(self)
				if p != null:
					var drop := 0.0
					if dests[_pv_dest % 5] == "MANUAL_INSPECTION":
						drop = 0.805 + PKG * 0.5
					elif dests[_pv_dest % 5] == "REJECT":
						drop = 0.62 + PKG * 0.5
					else:
						drop = 0.65 + PKG * 0.5
					p.rotation = Vector3.ZERO
					_fall[p] = drop
				_pv_dest += 1
				robot.set_pose_name("HOME"); robot.target_deg[0] = -90.0
				_pv_step = 8
		8:
			if robot.at_target():
				if _lead_package() == null:
					_spawn_package(Vector3(-5.4, BELT_Y + PKG * 0.5 + 0.0125, BELT_Z), PKG_COLORS[randi() % 4])
				_pv_step = 0
				_pv_wait = 0.4

func _unhandled_key_input(ev: InputEvent) -> void:
	var k := ev as InputEventKey
	if k == null or not k.pressed or k.echo:
		return
	match k.keycode:
		KEY_1: set_camera("overview")
		KEY_2: set_camera("conveyor")
		KEY_3: set_camera("robot")
		KEY_4: set_camera("plc")
		KEY_5: set_camera("weigh")
		KEY_6: set_camera("sorting")
		KEY_7: set_camera("safety")
		KEY_P:
			if data_source == "SIMULATED PREVIEW":
				preview_on = not preview_on
		KEY_B: belt_running = not belt_running
		KEY_SPACE: replay_toggle_play()
		KEY_BRACKETRIGHT: replay_step(1)
		KEY_BRACKETLEFT: replay_step(-1)
		KEY_BACKSLASH:
			if replay_active:
				exit_replay()
		KEY_F:
			if data_source == "SIMULATED PREVIEW":
				set_frozen(not frozen)
				protective_text = "SIMULATED STOP (not QNX)" if frozen else "n/a (no telemetry)"
