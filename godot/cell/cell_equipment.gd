class_name CellEquipment
extends RefCounted
## Stations, fence, e-stop, andon, IoT sensors, weighing. Visual only.
## Every IoT device node carries meta "provenance" = "NOT_CONNECTED" until a
## controller binds real data. LEDs are decorative unless bound.

const YEL := Color(0.96, 0.76, 0.05)
const BLK := Color(0.08, 0.08, 0.09)

static func hazard_band(p: Node3D, size: Vector3, pos: Vector3) -> void:
	var n := maxi(2, int(size.x / 0.12))
	var seg := size.x / float(n)
	for i in range(n):
		var c := YEL if i % 2 == 0 else BLK
		CellParts.box(p, Vector3(seg, size.y, size.z), pos + Vector3(-size.x * 0.5 + seg * (i + 0.5), 0, 0), c, "Hazard")

## Sorting station: cart with frame, wheels, container, coloured band + label.
static func build_station(tag: String, c: Color, w := 0.46) -> Node3D:
	var r := Node3D.new()
	r.name = "Station_" + tag
	var h := 0.62
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			CellParts.box(r, Vector3(0.04, h - 0.1, 0.04), Vector3(sx * (w * 0.5 - 0.03), (h - 0.1) * 0.5 + 0.08, sz * (w * 0.5 - 0.03)), CellParts.STEEL_DK, "Leg", 0.7, 0.5)
			CellParts.cyl(r, 0.035, 0.03, Vector3(sx * (w * 0.5 - 0.03), 0.035, sz * (w * 0.5 - 0.03)), BLK, "x", "Caster")
	CellParts.box(r, Vector3(w, 0.03, w), Vector3(0, 0.30, 0), CellParts.STEEL, "Shelf", 0.8, 0.4)
	CellParts.box(r, Vector3(w, 0.03, w), Vector3(0, h - 0.015, 0), CellParts.STEEL_DK, "Deck", 0.6, 0.5)
	# open container (4 walls, no lid) in station colour
	var wh := 0.16
	var ct := h + wh * 0.5
	CellParts.box(r, Vector3(w, wh, 0.02), Vector3(0, ct, w * 0.5 - 0.01), c, "Wall")
	CellParts.box(r, Vector3(w, wh, 0.02), Vector3(0, ct, -w * 0.5 + 0.01), c, "Wall")
	CellParts.box(r, Vector3(0.02, wh, w), Vector3(w * 0.5 - 0.01, ct, 0), c, "Wall")
	CellParts.box(r, Vector3(0.02, wh, w), Vector3(-w * 0.5 + 0.01, ct, 0), c, "Wall")
	CellParts.box(r, Vector3(w - 0.04, 0.01, w - 0.04), Vector3(0, h + 0.005, 0), c.darkened(0.4), "Floor")
	CellParts.label(r, "STATION " + tag, Vector3(0, h + wh + 0.22, 0), 0.006)
	var ind := CellParts.led(r, Vector3(0, h + wh + 0.10, 0), c, "ArrivalLED")  # decorative
	ind.scale = Vector3(2, 2, 2)
	r.set_meta("drop_y", h + 0.03)
	return r

## Manual inspection: work table, magnifier lamp, light panel, stool-free bench, bin.
static func build_inspection_table() -> Node3D:
	var r := Node3D.new()
	r.name = "InspectionTable"
	CellParts.box(r, Vector3(0.9, 0.05, 0.6), Vector3(0, 0.78, 0), Color(0.55, 0.45, 0.32), "Top", 0.1, 0.6)
	CellParts.box(r, Vector3(0.84, 0.01, 0.54), Vector3(0, 0.81, 0), Color(0.88, 0.90, 0.92), "ESDMat")
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			CellParts.box(r, Vector3(0.05, 0.76, 0.05), Vector3(sx * 0.40, 0.38, sz * 0.25), CellParts.STEEL_DK, "Leg", 0.7, 0.5)
	CellParts.box(r, Vector3(0.80, 0.04, 0.04), Vector3(0, 0.20, -0.25), CellParts.STEEL_DK, "Brace")
	CellParts.box(r, Vector3(0.30, 0.02, 0.20), Vector3(0.0, 0.822, 0.0), Color(0.2, 0.7, 0.95), "InspectionZone")
	# articulated inspection lamp
	CellParts.cyl(r, 0.02, 0.5, Vector3(0.35, 1.06, -0.22), CellParts.STEEL, "y", "LampPost", 0.8, 0.4)
	CellParts.box(r, Vector3(0.30, 0.04, 0.05), Vector3(0.20, 1.31, -0.22), CellParts.STEEL, "LampArm")
	CellParts.box(r, Vector3(0.26, 0.03, 0.12), Vector3(0.05, 1.28, -0.10), Color(0.95, 0.95, 0.85), "LampHead", 0.1, 0.3)
	CellParts.box(r, Vector3(0.20, 0.14, 0.01), Vector3(-0.25, 0.92, -0.28), Color(0.05, 0.07, 0.10), "ScaleDisplay")
	CellParts.label(r, "MANUAL INSPECTION", Vector3(0, 1.5, 0), 0.006)
	return r

## Reject chute: sloped steel slide with side walls, hazard stripes, bin below.
static func build_reject_chute() -> Node3D:
	var r := Node3D.new()
	r.name = "RejectChute"
	var slide := CellParts.box(r, Vector3(0.5, 0.03, 0.8), Vector3(0, 0.66, 0.0), Color(0.55, 0.57, 0.60), "Slide", 0.8, 0.35)
	slide.rotation_degrees = Vector3(22, 0, 0)
	for s in [-1.0, 1.0]:
		var wall := CellParts.box(r, Vector3(0.025, 0.14, 0.8), Vector3(s * 0.26, 0.72, 0.0), Color(0.75, 0.2, 0.18), "ChuteWall", 0.4, 0.5)
		wall.rotation_degrees = Vector3(22, 0, 0)
	for sx in [-1.0, 1.0]:
		CellParts.box(r, Vector3(0.04, 0.80, 0.04), Vector3(sx * 0.24, 0.40, -0.30), CellParts.STEEL_DK, "Support", 0.7, 0.5)
		CellParts.box(r, Vector3(0.04, 0.40, 0.04), Vector3(sx * 0.24, 0.20, 0.35), CellParts.STEEL_DK, "Support", 0.7, 0.5)
	hazard_band(r, Vector3(0.5, 0.05, 0.02), Vector3(0, 0.84, -0.33))
	# reject bin at the low end
	CellParts.box(r, Vector3(0.5, 0.30, 0.45), Vector3(0, 0.15, 0.62), Color(0.45, 0.10, 0.10), "RejectBin", 0.2, 0.6)
	CellParts.box(r, Vector3(0.44, 0.02, 0.39), Vector3(0, 0.30, 0.62), Color(0.05, 0.02, 0.02), "BinOpening")
	CellParts.label(r, "REJECT", Vector3(0, 1.1, 0.0), 0.007)
	return r

## Load-cell weighing platform that sits inside the belt line.
static func build_weigh_station(width := 0.7) -> Node3D:
	var r := Node3D.new()
	r.name = "WeighStation"
	var top_y := 0.82
	CellParts.box(r, Vector3(0.62, 0.025, width - 0.04), Vector3(0, top_y - 0.010, 0), Color(0.78, 0.80, 0.82), "WeighPlatform", 0.9, 0.25)
	CellParts.box(r, Vector3(0.70, 0.06, width + 0.06), Vector3(0, top_y - 0.08, 0), CellParts.STEEL_DK, "WeighFrame", 0.7, 0.5)
	for sx in [-1.0, 1.0]:
		for sz in [-1.0, 1.0]:
			CellParts.cyl(r, 0.03, 0.07, Vector3(sx * 0.28, top_y - 0.045, sz * (width * 0.5 - 0.05)), Color(0.80, 0.72, 0.20), "y", "LoadCell", 0.8, 0.3)
	CellParts.box(r, Vector3(0.04, 0.5, 0.04), Vector3(0.0, top_y + 0.22, width * 0.5 + 0.18), CellParts.STEEL_DK, "DisplayPost")
	var disp := CellParts.box(r, Vector3(0.34, 0.16, 0.03), Vector3(0.0, top_y + 0.55, width * 0.5 + 0.18), Color(0.04, 0.05, 0.07), "WeightDisplay")
	var l := CellParts.label(r, "-- UNKNOWN --", Vector3(0, top_y + 0.55, width * 0.5 + 0.20), 0.004)
	l.name = "WeightText"
	l.modulate = Color(0.55, 0.60, 0.66)
	disp.set_meta("provenance", "NOT_AVAILABLE")
	CellParts.label(r, "WEIGHING", Vector3(0, top_y + 0.72, width * 0.5 + 0.18), 0.005)
	return r

static func build_estop(tag := "E-STOP") -> Node3D:
	var r := Node3D.new()
	r.name = "EStop_" + tag
	CellParts.cyl(r, 0.05, 1.0, Vector3(0, 0.5, 0), CellParts.STEEL_DK, "y", "Post", 0.7, 0.5)
	CellParts.box(r, Vector3(0.12, 0.14, 0.07), Vector3(0, 1.08, 0), YEL, "Housing")
	CellParts.cyl(r, 0.04, 0.04, Vector3(0, 1.08, 0.055), CellParts.RED, "z", "Mushroom", 0.2, 0.4)
	CellParts.label(r, tag, Vector3(0, 1.22, 0.04), 0.0035)
	r.set_meta("provenance", "NOT_CONNECTED")
	return r

## Andon stack light: red / amber / green. Bound by controller; decorative off.
static func build_andon() -> Node3D:
	var r := Node3D.new()
	r.name = "Andon"
	CellParts.cyl(r, 0.025, 1.0, Vector3(0, 0.5, 0), CellParts.STEEL_DK, "y", "Pole", 0.7, 0.5)
	var cols := [CellParts.GREEN, CellParts.AMBER, CellParts.RED]
	var names := ["AndonGreen", "AndonAmber", "AndonRed"]
	for i in range(3):
		var m := CellParts.cyl(r, 0.06, 0.10, Vector3(0, 1.05 + i * 0.11, 0), cols[i], "y", names[i], 0.0, 0.3)
		m.material_override = CellParts.mat(cols[i].darkened(0.75), 0.0, 0.3, false)
		m.set_meta("lit_color", cols[i])
	CellParts.cyl(r, 0.06, 0.02, Vector3(0, 1.40, 0), CellParts.STEEL_DK, "y", "Cap")
	return r

static func set_andon(r: Node3D, which: String) -> void:
	for nm in ["AndonGreen", "AndonAmber", "AndonRed"]:
		var m := r.get_node(nm) as MeshInstance3D
		var c: Color = m.get_meta("lit_color")
		m.material_override = CellParts.mat(c, 0.0, 0.3, true) if nm == which else CellParts.mat(c.darkened(0.75), 0.0, 0.3, false)

## IoT device on a bracket. kind e.g. "TEMP", "HUM", "LUX", "CO2", "VIB", "M-TEMP", "ENERGY".
static func build_iot_sensor(kind: String, cable_to := Vector3.ZERO) -> Node3D:
	var r := Node3D.new()
	r.name = "IoT_" + kind
	CellParts.box(r, Vector3(0.10, 0.02, 0.07), Vector3(0, 0, 0), CellParts.STEEL_DK, "Bracket", 0.7, 0.5)
	CellParts.box(r, Vector3(0.07, 0.07, 0.05), Vector3(0, 0.045, 0), Color(0.88, 0.89, 0.91), "Housing", 0.1, 0.5)
	CellParts.led(r, Vector3(0.02, 0.06, 0.027), CellParts.AMBER, "StatusLED")   # decorative until bound
	CellParts.label(r, kind, Vector3(0, 0.13, 0), 0.0035)
	if cable_to != Vector3.ZERO:
		var len := cable_to.length()
		var cab := CellParts.box(r, Vector3(0.006, 0.006, len), cable_to * 0.5, Color(0.05, 0.05, 0.05), "Cable")
		cab.look_at_from_position(cable_to * 0.5, cable_to, Vector3.UP)
	r.set_meta("provenance", "NOT_CONNECTED")
	return r

## Mesh safety fence along a polyline of corners (U shape), with a door gap.
## pts: Array[Vector3] corners at floor level. door_seg: index of segment with door.
static func build_fence(pts: Array, door_seg: int, h := 2.0) -> Node3D:
	var r := Node3D.new()
	r.name = "SafetyFence"
	for i in range(pts.size() - 1):
		var a: Vector3 = pts[i]
		var b: Vector3 = pts[i + 1]
		var d := b - a
		var len := d.length()
		var yaw := atan2(-d.z, d.x)
		var seg := Node3D.new()
		seg.position = a
		seg.rotation.y = yaw
		r.add_child(seg)
		var has_door := (i == door_seg)
		var gap_a := len * 0.35
		var gap_b := len * 0.65
		var spans: Array = []
		if has_door:
			spans = [[0.0, gap_a], [gap_b, len]]
		else:
			spans = [[0.0, len]]
		for sp in spans:
			var x0: float = sp[0]
			var x1: float = sp[1]
			var mid := (x0 + x1) * 0.5
			var panel := CellParts.box(seg, Vector3(x1 - x0, h - 0.15, 0.012), Vector3(mid, 0.15 + (h - 0.15) * 0.5, 0), Color(0.55, 0.6, 0.65, 1.0), "MeshPanel", 0.6, 0.6)
			var pm := panel.material_override as StandardMaterial3D
			pm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			pm.albedo_color = Color(0.45, 0.50, 0.56, 0.28)
			CellParts.box(seg, Vector3(x1 - x0, 0.04, 0.05), Vector3(mid, h, 0), YEL, "TopRail")
			CellParts.box(seg, Vector3(x1 - x0, 0.04, 0.05), Vector3(mid, 0.15, 0), YEL, "BottomRail")
			CellParts.box(seg, Vector3(x1 - x0, 0.04, 0.05), Vector3(mid, h * 0.55, 0), YEL, "MidRail")
			var np := maxi(1, int((x1 - x0) / 1.2))
			for k in range(np + 1):
				var px := x0 + (x1 - x0) * float(k) / float(np)
				CellParts.box(seg, Vector3(0.06, h, 0.06), Vector3(px, h * 0.5, 0), YEL, "Post")
				CellParts.box(seg, Vector3(0.14, 0.015, 0.14), Vector3(px, 0.008, 0), CellParts.STEEL_DK, "PostBase")
		if has_door:
			# door leaf swung ~60 deg open + interlock switch + sign
			var hinge := Node3D.new()
			hinge.position = Vector3(gap_a, 0, 0)
			hinge.rotation_degrees = Vector3(0, 60, 0)
			seg.add_child(hinge)
			var dw := gap_b - gap_a
			var leaf := CellParts.box(hinge, Vector3(dw, h - 0.25, 0.02), Vector3(dw * 0.5, 0.15 + (h - 0.25) * 0.5, 0), Color(0.45, 0.50, 0.56, 0.35), "DoorLeaf")
			var lm := leaf.material_override as StandardMaterial3D
			lm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			lm.albedo_color = Color(0.45, 0.50, 0.56, 0.35)
			CellParts.box(hinge, Vector3(dw, 0.05, 0.05), Vector3(dw * 0.5, h - 0.10, 0), YEL, "DoorTop")
			CellParts.box(hinge, Vector3(dw, 0.05, 0.05), Vector3(dw * 0.5, 0.15, 0), YEL, "DoorBottom")
			CellParts.box(hinge, Vector3(0.05, h - 0.2, 0.05), Vector3(dw, 0.15 + (h - 0.2) * 0.5, 0), YEL, "DoorEdge")
			var sw := CellParts.box(seg, Vector3(0.08, 0.14, 0.05), Vector3(gap_b + 0.07, 1.1, 0), Color(0.1, 0.1, 0.12), "DoorInterlock")
			sw.set_meta("provenance", "NOT_CONNECTED")
			CellParts.label(seg, "OPERATOR ACCESS", Vector3((gap_a + gap_b) * 0.5, h + 0.18, 0), 0.006)
			var warn := CellParts.box(seg, Vector3(0.30, 0.26, 0.01), Vector3(gap_a - 0.25, 1.5, 0.04), YEL, "WarningSign")
			warn.set_meta("note", "signage")
			CellParts.label(seg, "DANGER\nROBOT AREA", Vector3(gap_a - 0.25, 1.5, 0.05), 0.0035)
	return r

## Light curtain: two vertical posts with a visible emitter/receiver strip.
static func build_light_curtain(span: float, h := 0.7) -> Node3D:
	var r := Node3D.new()
	r.name = "LightCurtain"
	for s in [-1.0, 1.0]:
		CellParts.box(r, Vector3(0.05, h, 0.05), Vector3(0, h * 0.5 + 0.9, s * span * 0.5), CellParts.STEEL_DK, "CurtainPost")
		CellParts.box(r, Vector3(0.015, h - 0.05, 0.02), Vector3(0.03, h * 0.5 + 0.9, s * span * 0.5), Color(0.9, 0.15, 0.15), "CurtainStrip", 0.0, 0.3)
	for k in range(4):
		var beam := CellParts.box(r, Vector3(0.004, 0.004, span), Vector3(0.03, 0.95 + k * 0.18, 0), Color(1.0, 0.2, 0.2, 0.5), "CurtainBeam")
		var bm := beam.material_override as StandardMaterial3D
		bm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		bm.albedo_color = Color(1.0, 0.2, 0.2, 0.35)
	CellParts.label(r, "LIGHT CURTAIN (INFEED)", Vector3(0, h + 1.05, 0), 0.0045)
	r.set_meta("provenance", "NOT_CONNECTED")
	return r
