class_name OverviewFourArm
extends Control

## Cockpit page 1 — PulseGuard four-arm sorting cell (display only).
## INFEED -> DWS/INSPECTION -> T-DIVERTER -> RED | BLUE | GREEN | YELLOW, plus the
## shared reject buffer.  READ-ONLY: no control path.  Every number shown comes
## straight from its own source field; nothing is derived by subtraction and a
## missing field is shown as NOT EXPOSED / NOT AVAILABLE, never as 0.
## Source kinds (never mixed):
##   LIVE      -> "LIVE · QNX SIMULATION"  (verified QNX guest stream)
##   FIXTURE   -> "FIXTURE / REPLAY"       (offline C-model trace)
##   STALE     -> "STALE"                  (live link lost / old data: no numbers)
##   UNKNOWN   -> "UNKNOWN"                (nothing received)
## "QNX SIMULATION" is NOT a real PLC/IoT connection; DEVICE I/O: NOT CONFIGURED.

const ZONES := ["RED", "BLUE", "GREEN", "YELLOW"]
const ZCOL := {"RED": Color(0.90, 0.28, 0.26), "BLUE": Color(0.28, 0.52, 0.95),
	"GREEN": Color(0.24, 0.78, 0.45), "YELLOW": Color(0.95, 0.80, 0.22)}
const C_BG := Color(0.075, 0.092, 0.118)
const C_BELT := Color(0.20, 0.24, 0.29)
const C_TXT := Color(0.92, 0.94, 0.96)
const C_MUT := Color(0.58, 0.63, 0.70)
const C_GOOD := Color(0.24, 0.82, 0.52)
const C_WARN := Color(0.98, 0.72, 0.22)
const C_BAD := Color(0.94, 0.32, 0.30)
const C_ACC := Color(0.28, 0.70, 0.90)

var model: Dictionary = {}
var evidence_line := "TEST EVIDENCE: NOT AVAILABLE"
var evidence_col := Color(0.58, 0.63, 0.70)

func _init() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	size_flags_vertical = Control.SIZE_EXPAND_FILL
	custom_minimum_size = Vector2(400, 420)
	clip_contents = true
	model = build_model("UNKNOWN", {}, {}, "UNKNOWN")

func set_model(m: Dictionary) -> void:
	if m != model:
		model = m
		queue_redraw()

func set_evidence(line: String, col: Color) -> void:
	if line != evidence_line:
		evidence_line = line
		evidence_col = col
		queue_redraw()

## Compact package-id line for a lane or an AMR cargo bay.  Uses FourArmTwinState.identity_plan() - the SAME interpretation the 3D scene
## uses - so the 2D view can never show an id the 3D scene would not.  Never invents, truncates-to-fit or pads an id:
## absent / mismatched id lists show "ids n/a (<STATUS>)"; an invalid entry shows "n/a"; a long list shows the first 3 then "+N".
static func ids_line(label: String, ids, count: int) -> String:
	var pl := FourArmTwinState.identity_plan(ids, count)
	var st := str(pl["status"])
	if st == "EMPTY":
		return "%s: none" % label
	if st == "MISSING" or st == "MISMATCH":
		return "%s: ids n/a (%s)" % [label, st]
	var parts: PackedStringArray = []
	var arr: Array = pl["ids"]
	for k in range(mini(arr.size(), 3)):
		var t := "#%d" % int(arr[k]) if int(arr[k]) >= 0 else "n/a"
		if bool(pl["dup"][k]):
			t += "(dup)"
		parts.append(t)
	var out := "%s: %s" % [label, " ".join(parts)]
	if arr.size() > 3:
		out += " +%d" % (arr.size() - 3)
	return out

## One arm/zone's display state (pure).  `z` = a pgrt/bridge-validated zone dict (may be empty), `status` = the four-arm record status.
## Tones: "info" for an OBSERVED simulated value (NEVER green: it is simulated, unverified plant state), "warn" for stale / not
## available / not recorded, "bad" for invalid.  A missing or invalid state is never shown as idle.
static func arm_view(zone: String, idx: int, z: Dictionary, status: String) -> Dictionary:
	var v := {"zone": zone, "arm": idx, "state": "NOT_RECORDED", "line1": "step: NOT RECORDED", "line2": "AMR: NOT RECORDED", "line3": "", "line4": "", "tone": "warn"}
	match status:
		"OBSERVED", "STALE":
			var zv := str(z.get("validity", "NOT_RECORDED"))
			if zv == "OBSERVED":
				var hand = z.get("hand_package_id", null)
				v["state"] = "STALE (last-known)" if status == "STALE" else "OBSERVED (simulated)"
				v["line1"] = "step: %s%s" % [str(z.get("step", "?")), (" · hand #%d" % int(hand)) if hand != null else " · hand empty"]
				v["line2"] = "AMR %s · lane %d · cargo %d" % [str(z.get("amr_state", "?")), int(z.get("lane_len", 0)), int(z.get("amr_cargo", 0))]
				v["line3"] = ids_line("lane", z.get("lane_ids", null), int(z.get("lane_len", 0)))
				v["line4"] = ids_line("cargo", z.get("cargo_ids", null), int(z.get("amr_cargo", 0)))
				v["tone"] = "warn" if status == "STALE" else "info"
			else:
				v["state"] = zv
		"INVALID":
			v["state"] = "INVALID (no values)"; v["line1"] = "reply rejected"; v["line2"] = "not shown as idle"; v["tone"] = "bad"
		"UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "QUERY_FAILED", "NOT_POLLED":
			v["state"] = "UNAVAILABLE"; v["line1"] = "source: " + status.to_lower().replace("_", " "); v["line2"] = "not shown as idle"
		_:
			pass
	return v

## Pure function (unit-tested).  src_label = ProductionAdapter.SRC_* value.
static func build_model(src_label: String, snap: Dictionary, dispatch: Dictionary, safety_text: String) -> Dictionary:
	var kind := "UNKNOWN"
	var badge := "UNKNOWN"
	match src_label:
		"LIVE_QNX_TELEMETRY":
			kind = "LIVE"
			badge = "LIVE · QNX SIMULATION"
		"FIXTURE":
			kind = "FIXTURE"
			badge = "FIXTURE / REPLAY"
		"STALE", "DISCONNECTED":
			kind = "STALE"
			badge = "STALE"
	var zones := {}
	var reject := "NOT AVAILABLE"
	var na := "NOT AVAILABLE"
	if kind == "STALE":
		na = "STALE"
		reject = "STALE"
	for z in ZONES:
		zones[z] = na
	if kind == "LIVE":
		var p3: Variant = snap.get("pipeline3", null)
		var zc: Dictionary = {}
		var live_ok := false
		if p3 is Dictionary and str((p3 as Dictionary).get("status", "")) == BridgeSnapshot.PIPE_LIVE and bool((p3 as Dictionary).get("available", false)):
			live_ok = true
			if (p3 as Dictionary).get("zones", null) is Dictionary:
				zc = (p3 as Dictionary)["zones"]
		for z in ZONES:
			if live_ok:
				zones[z] = str(zc[z]) if (zc.has(z) and zc[z] is int) else "NOT EXPOSED"
			else:
				zones[z] = "NOT AVAILABLE"
		reject = "NOT EXPOSED" if live_ok else "NOT AVAILABLE"
	elif kind == "FIXTURE" and not dispatch.is_empty():
		var zcnt: Variant = dispatch.get("zone_cnt", null)
		for i in range(ZONES.size()):
			zones[ZONES[i]] = str(int((zcnt as Array)[i])) if (zcnt is Array and (zcnt as Array).size() == 4) else "NOT EXPOSED"
		reject = str(int(dispatch["reject"])) if dispatch.has("reject") else "NOT EXPOSED"
	var safety := safety_text
	if kind == "STALE" or kind == "UNKNOWN":
		safety = "UNKNOWN (no valid data source)"
	# per-arm state (d13-four-arm/2): ONLY from the bridge's validated four_arm block; never derived from the scalar step/counters
	var fa_status := "NOT_RECORDED"
	var fa_detail := "no four-arm record for this source"
	var fa_zones: Array = []
	if kind == "LIVE":
		var fa: Variant = snap.get("four_arm", null)
		if fa is Dictionary:
			fa_status = str((fa as Dictionary).get("status", "NOT_RECORDED"))
			fa_detail = str((fa as Dictionary).get("detail", ""))
			fa_zones = (fa as Dictionary).get("zones", [])
	elif kind == "STALE":
		fa_status = "UNAVAILABLE_STALE_LINK"; fa_detail = "link lost: no arm state is shown"
	var arms: Array = []
	for i in range(4):
		var zd: Dictionary = (fa_zones[i] if (fa_zones.size() == 4 and fa_zones[i] is Dictionary) else {})
		arms.append(arm_view(ZONES[i], i, zd, fa_status if fa_status != "UNAVAILABLE_STALE_LINK" else "QUERY_FAILED"))
	return {"kind": kind, "badge": badge, "zones": zones, "reject": reject, "safety": safety,
		"arms": arms, "four_arm_status": fa_status, "four_arm_detail": fa_detail,
		"device_io": "DEVICE I/O: NOT CONFIGURED",
		"note": "QNX SIMULATION is not a real PLC/IoT connection" if kind == "LIVE" else
			("offline C-model trace — NOT LIVE QNX" if kind == "FIXTURE" else "no live values are shown")}

func _t(pos: Vector2, s: String, size_px: int, col: Color) -> void:
	draw_string(ThemeDB.fallback_font, pos, s, HORIZONTAL_ALIGNMENT_LEFT, -1, size_px, col)

func _draw() -> void:
	var W := size.x
	var H := size.y
	draw_rect(Rect2(Vector2.ZERO, size), C_BG, true)
	var kind := str(model.get("kind", "UNKNOWN"))
	var badge_col := C_GOOD if kind == "LIVE" else (C_WARN if kind == "FIXTURE" else C_BAD)
	# header: source badge, safety, device I/O
	draw_rect(Rect2(10, 8, 250, 26), badge_col.darkened(0.55), true)
	draw_rect(Rect2(10, 8, 250, 26), badge_col, false, 2.0)
	_t(Vector2(20, 27), "SOURCE: " + str(model.get("badge", "UNKNOWN")), 14, badge_col)
	var sf := str(model.get("safety", ""))
	var sc := C_BAD if (sf.contains("STOP") or sf.contains("UNKNOWN") or sf.contains("SAFE_STATE") or sf.contains("FAULT")) else C_GOOD
	_t(Vector2(276, 27), "SAFETY: " + str(model.get("safety", "UNKNOWN")), 14, sc)
	_t(Vector2(W - 300, 27), str(model.get("device_io", "DEVICE I/O: NOT CONFIGURED")), 13, C_WARN)
	_t(Vector2(10, 50), str(model.get("note", "")), 12, C_MUT)
	_t(Vector2(10, 66), "FOUR-ARM STATE: %s · simulated plant, NOT a physical observation%s" % [str(model.get("four_arm_status", "NOT_RECORDED")), (" · " + str(model.get("four_arm_detail", ""))) if str(model.get("four_arm_detail", "")) != "" else ""], 11, C_MUT)
	# main belt: INFEED -> DWS -> T-DIVERTER
	var by := 100.0
	var bx0 := 20.0
	var bx1 := W - 190.0
	draw_rect(Rect2(bx0, by, bx1 - bx0, 18), C_BELT, true)
	_t(Vector2(bx0, by - 8), "INFEED", 13, C_ACC)
	var dws := Rect2(bx0 + 130, by - 26, 150, 70)
	draw_rect(dws, Color(0.16, 0.21, 0.27), true)
	draw_rect(dws, C_ACC, false, 1.5)
	_t(dws.position + Vector2(8, 22), "DWS / INSPECTION", 12, C_TXT)
	_t(dws.position + Vector2(8, 40), "ID · weight · shape", 11, C_MUT)
	var tdx := bx0 + 330.0
	draw_rect(Rect2(tdx - 10, by - 14, 70, 44), Color(0.16, 0.21, 0.27), true)
	draw_rect(Rect2(tdx - 10, by - 14, 70, 44), C_ACC, false, 1.5)
	_t(Vector2(tdx - 6, by + 8), "T-DIVERTER", 11, C_TXT)
	# shared reject buffer at the right end of the belt
	var rej := Rect2(W - 170, by - 26, 150, 80)
	draw_rect(rej, Color(0.22, 0.12, 0.12), true)
	draw_rect(rej, C_BAD, false, 1.5)
	_t(rej.position + Vector2(8, 20), "SHARED REJECT BUFFER", 11, C_BAD)
	_t(rej.position + Vector2(8, 38), "count: " + str(model.get("reject", "NOT AVAILABLE")).get_slice(" ", 0), 12, C_TXT)
	var rrest := str(model.get("reject", "")).split(" ", false, 1)
	if rrest.size() > 1:
		_t(rej.position + Vector2(8, 54), rrest[1], 12, C_TXT)
	_t(rej.position + Vector2(8, 72), "all reasons (one buffer)", 10, C_MUT)
	draw_line(Vector2(bx1, by + 9), Vector2(rej.position.x, by + 9), C_BELT, 6.0)
	# four arms: T-branches from the belt down to RED/BLUE/GREEN/YELLOW zones
	var span := (bx1 - (tdx + 80.0)) / 4.0
	var zones: Dictionary = model.get("zones", {})
	for i in range(4):
		var z: String = ZONES[i]
		var col: Color = ZCOL[z]
		var cx := tdx + 80.0 + span * (i + 0.5)
		draw_rect(Rect2(cx - 5, by + 18, 10, 120), C_BELT, true)           # T-branch conveyor
		draw_circle(Vector2(cx, by + 9), 7.0, col)                          # branch junction
		var zy := by + 160.0
		var zr := Rect2(cx - span * 0.46, zy, span * 0.92, minf(190.0, H - zy - 70.0))
		draw_rect(zr, col.darkened(0.78), true)
		draw_rect(zr, col, false, 2.0)
		# robot / zone marker
		var rc := Vector2(cx, zy + 40.0)
		draw_circle(rc, 15.0, col.darkened(0.3))
		draw_line(rc, rc + Vector2(26, -18), col, 4.0)
		draw_circle(rc + Vector2(26, -18), 5.0, C_TXT)
		_t(zr.position + Vector2(8, 18), z + " ARM", 13, col)
		var arms_m: Array = model.get("arms", [])
		var av: Dictionary = (arms_m[i] as Dictionary) if (arms_m.size() == 4 and arms_m[i] is Dictionary) else {"state": "NOT_RECORDED", "line1": "", "line2": "", "line3": "", "line4": "", "tone": "warn"}
		var acol: Color = C_BAD if av["tone"] == "bad" else (C_WARN if av["tone"] == "warn" else C_ACC)   # observed-simulated is blue, never green
		_t(zr.position + Vector2(8, 62), str(av["state"]), 11, acol)
		_t(zr.position + Vector2(8, 75), str(av["line1"]), 10, C_MUT)
		_t(zr.position + Vector2(8, 88), str(av["line2"]), 10, C_MUT)
		_t(zr.position + Vector2(8, 101), str(av.get("line3", "")), 10, C_MUT)       # package ids: lane
		_t(zr.position + Vector2(8, 114), str(av.get("line4", "")), 10, C_MUT)       # package ids: AMR cargo
		var v := str(zones.get(z, "NOT AVAILABLE"))
		var vcol := C_TXT if v.is_valid_int() else C_WARN
		_t(zr.position + Vector2(8, 132), "terminal:", 12, C_MUT)
		var parts := v.split(" ", false, 1)          # long states ("NOT AVAILABLE") wrap onto two lines
		_t(zr.position + Vector2(8, 150), parts[0], 15, vcol)
		if parts.size() > 1:
			_t(zr.position + Vector2(8, 168), parts[1], 15, vcol)
	# provenance legend: which source rule is active (display rules, not data)
	var ly := by + 160.0 + 190.0 + 14.0
	if ly + 110.0 < H - 56.0:
		_t(Vector2(20, ly + 12), "HOW TO READ THIS PAGE", 12, C_ACC)
		var rules := [["LIVE", "LIVE · QNX SIMULATION", "verified QNX guest stream (simulation, not a PLC/IoT link)", C_GOOD],
			["FIXTURE", "FIXTURE / REPLAY", "offline C-model trace or recorded replay — never shown as live", C_WARN],
			["STALE", "STALE", "link lost / old data: counters hidden, safety UNKNOWN", C_BAD],
			["UNKNOWN", "UNKNOWN", "nothing received yet: NOT AVAILABLE, no fallback to fixture", C_BAD]]
		for i in range(rules.size()):
			var r: Array = rules[i]
			var on: bool = (kind == str(r[0]))
			var yy := ly + 30.0 + i * 18.0
			draw_rect(Rect2(20, yy - 11, 10, 10), r[3] if on else C_MUT.darkened(0.5), true)
			_t(Vector2(38, yy), "%s — %s" % [str(r[1]), str(r[2])], 11, C_TXT if on else C_MUT)
		_t(Vector2(W * 0.55, ly + 12), "Counters: direct per-zone terminal fields only (never subtracted). Missing field = NOT EXPOSED.", 11, C_MUT)
		_t(Vector2(W * 0.55, ly + 30), "Read-only observer: no command path to PLC / robot / AMR / QNX.", 11, C_MUT)
	# footer: test evidence summary (UI summary only — raw logs are the evidence)
	var ev_lines := evidence_line.split("  |  ")
	var fh := 20.0 + 15.0 * (ev_lines.size() + 1)
	var fy := H - fh - 8.0
	draw_rect(Rect2(10, fy, W - 20, fh), Color(0.10, 0.125, 0.16), true)
	draw_rect(Rect2(10, fy, W - 20, fh), evidence_col, false, 1.5)
	for k in range(ev_lines.size()):
		_t(Vector2(20, fy + 17 + 15.0 * k), ev_lines[k], 12, evidence_col)
	_t(Vector2(20, fy + 17 + 15.0 * ev_lines.size()), "UI summary only — raw logs + events.jsonl in the evidence folder are the evidence. Headless PASS ≠ visual acceptance; fixture ≠ live QNX; QNX simulation ≠ physical PLC.", 10, C_MUT)
