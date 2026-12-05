class_name CellParts
extends RefCounted
## PulseGuard RT - reusable procedural industrial geometry (Godot 4.7.x).
## VISUAL ONLY. No process logic lives here; state is pushed in by the cell
## controller from authoritative telemetry. Status LEDs built here are
## DECORATIVE until the controller binds them (see led() meta "bind").
## STATUS: SOURCE_VERIFIED (gdparse only) - not rendered, VISUAL_ACCEPTANCE_PENDING.

const STEEL := Color(0.62, 0.65, 0.69)
const STEEL_DK := Color(0.16, 0.18, 0.21)
const RUBBER := Color(0.05, 0.05, 0.06)
const CAB_GREY := Color(0.80, 0.82, 0.84)
const PLATE_ORANGE := Color(0.93, 0.62, 0.20)
const GREEN := Color(0.20, 0.85, 0.40)
const AMBER := Color(0.98, 0.72, 0.15)
const RED := Color(0.92, 0.22, 0.20)

static func mat(c: Color, metallic := 0.0, rough := 0.7, emit := false) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.metallic = metallic
	m.roughness = rough
	if emit:
		m.emission_enabled = true
		m.emission = c
		m.emission_energy_multiplier = 1.6
	return m

static func box(parent: Node3D, size: Vector3, pos: Vector3, c: Color, nm := "", metallic := 0.0, rough := 0.7) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	mi.mesh = bm
	mi.position = pos
	mi.material_override = mat(c, metallic, rough)
	if nm != "":
		mi.name = nm
	parent.add_child(mi)
	return mi

## Cylinder along X (rollers) when axis == "x", along Z when "z", else Y.
static func cyl(parent: Node3D, r: float, h: float, pos: Vector3, c: Color, axis := "y", nm := "", metallic := 0.0, rough := 0.6) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = r
	cm.bottom_radius = r
	cm.height = h
	cm.radial_segments = 24
	mi.mesh = cm
	mi.position = pos
	if axis == "x":
		mi.rotation_degrees = Vector3(0, 0, 90)
	elif axis == "z":
		mi.rotation_degrees = Vector3(90, 0, 0)
	mi.material_override = mat(c, metallic, rough)
	if nm != "":
		mi.name = nm
	parent.add_child(mi)
	return mi

static func label(parent: Node3D, text: String, pos: Vector3, px := 0.004) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.position = pos
	l.pixel_size = px
	l.font_size = 48
	l.outline_size = 6
	l.modulate = Color(0.95, 0.96, 0.98)
	parent.add_child(l)
	return l

## Emissive status LED. Decorative by default; controller sets meta "bind"
## to a telemetry field name and drives set_led() from real data only.
static func led(parent: Node3D, pos: Vector3, c: Color, nm := "") -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.012
	sm.height = 0.024
	mi.mesh = sm
	mi.position = pos
	mi.material_override = mat(c, 0.0, 0.3, true)
	mi.set_meta("bind", "decorative")
	if nm != "":
		mi.name = nm
	parent.add_child(mi)
	return mi

static func set_led(mi: MeshInstance3D, c: Color, on: bool) -> void:
	var m := mi.material_override as StandardMaterial3D
	m.albedo_color = c if on else c.darkened(0.8)
	m.emission = c
	m.emission_enabled = on

# ---------------------------------------------------------------------------
# CONVEYOR: flat belt, frame, rails, drive/return rollers, idlers, legs,
# guides, motor+gearbox, sensor brackets. Belt top surface is at y = top_y.
# The returned node has meta "belt_mat" (StandardMaterial3D) whose
# uv1_offset the controller scrolls while the belt is running.
# ---------------------------------------------------------------------------
static func build_conveyor(length := 6.0, width := 0.7, top_y := 0.82) -> Node3D:
	var root := Node3D.new()
	root.name = "Conveyor"
	var half := length * 0.5
	var fw := width + 0.16
	# side rails (aluminium profile) + upper flange
	for s in [-1.0, 1.0]:
		var z: float = s * (width * 0.5 + 0.05)
		box(root, Vector3(length, 0.14, 0.06), Vector3(0, top_y - 0.09, z), STEEL, "Rail", 0.8, 0.35)
		box(root, Vector3(length, 0.03, 0.10), Vector3(0, top_y - 0.015, z), STEEL, "RailFlange", 0.8, 0.35)
		# side package guides, raised, on stand-offs
		box(root, Vector3(length - 0.4, 0.07, 0.015), Vector3(0, top_y + 0.10, z * 1.02), Color(0.95, 0.75, 0.1), "Guide")
		for gx in [-half + 0.5, 0.0, half - 0.5]:
			box(root, Vector3(0.03, 0.12, 0.03), Vector3(gx, top_y + 0.04, z * 1.02), STEEL, "GuidePost", 0.8, 0.4)
	# belt: broad, flat, dark rubber with chevron-ish stripe texture
	var belt := box(root, Vector3(length - 0.15, 0.025, width), Vector3(0, top_y - 0.0125, 0), RUBBER, "Belt")
	var bm := StandardMaterial3D.new()
	bm.albedo_color = Color(0.07, 0.07, 0.08)
	bm.roughness = 0.95
	var img := Image.create(256, 64, false, Image.FORMAT_RGB8)
	img.fill(Color(0.07, 0.07, 0.08))
	for x in range(0, 256, 32):
		for y in range(64):
			img.set_pixel(x, y, Color(0.18, 0.18, 0.20))
			img.set_pixel(x + 1, y, Color(0.18, 0.18, 0.20))
	bm.albedo_texture = ImageTexture.create_from_image(img)
	bm.uv1_scale = Vector3(6, 1, 1)   # stripes run across the belt; scroll uv1_offset.x
	belt.material_override = bm
	root.set_meta("belt_mat", bm)
	# return belt run under the top (dark), visible between the rails
	box(root, Vector3(length - 0.15, 0.015, width * 0.96), Vector3(0, top_y - 0.20, 0), RUBBER, "ReturnBelt")
	# drive (motor end, +X) and return (tail, -X) rollers, bigger than idlers
	cyl(root, 0.10, fw, Vector3(half - 0.08, top_y - 0.10, 0), STEEL, "z", "DriveRoller", 0.9, 0.3)
	cyl(root, 0.10, fw, Vector3(-half + 0.08, top_y - 0.10, 0), STEEL, "z", "ReturnRoller", 0.9, 0.3)
	# idlers under top run
	var n := int(length / 0.45)
	for i in range(1, n):
		var ix: float = -half + 0.08 + i * ((length - 0.16) / n)
		cyl(root, 0.025, width + 0.04, Vector3(ix, top_y - 0.04, 0), STEEL, "z", "Idler", 0.9, 0.3)
	# legs with foot plates, adjustable stems, crossmembers
	var leg_n := 4
	for i in range(leg_n):
		var lx: float = -half + 0.35 + i * ((length - 0.7) / (leg_n - 1))
		for s in [-1.0, 1.0]:
			var lz: float = s * (width * 0.5 + 0.05)
			box(root, Vector3(0.06, top_y - 0.14, 0.06), Vector3(lx, (top_y - 0.14) * 0.5 + 0.03, lz), STEEL_DK, "Leg", 0.7, 0.5)
			cyl(root, 0.025, 0.06, Vector3(lx, 0.03, lz), STEEL, "y", "LevelingFoot", 0.9, 0.3)
			box(root, Vector3(0.14, 0.015, 0.14), Vector3(lx, 0.008, lz), STEEL_DK, "FootPlate")
		box(root, Vector3(0.04, 0.04, width + 0.1), Vector3(lx, 0.30, 0), STEEL_DK, "Crossmember", 0.7, 0.5)
	# drive: gearbox + motor on the +X end, with coupling and junction box
	var mx := half + 0.20
	box(root, Vector3(0.16, 0.18, 0.16), Vector3(mx - 0.10, top_y - 0.10, width * 0.5 + 0.20), Color(0.25, 0.30, 0.38), "Gearbox", 0.6, 0.4)
	cyl(root, 0.085, 0.36, Vector3(mx + 0.16, top_y - 0.10, width * 0.5 + 0.20), Color(0.10, 0.32, 0.55), "x", "Motor", 0.5, 0.4)
	for fi in range(6):
		cyl(root, 0.09, 0.012, Vector3(mx + 0.05 + fi * 0.05, top_y - 0.10, width * 0.5 + 0.20), Color(0.08, 0.26, 0.45), "x", "MotorFin")
	box(root, Vector3(0.10, 0.07, 0.10), Vector3(mx + 0.20, top_y - 0.02, width * 0.5 + 0.20), STEEL_DK, "MotorJBox")
	cyl(root, 0.03, 0.18, Vector3(mx - 0.02, top_y - 0.10, width * 0.5 + 0.10), STEEL, "z", "DriveShaftCoupling", 0.9, 0.3)
	label(root, "M1 CONVEYOR DRIVE", Vector3(mx + 0.05, top_y + 0.12, width * 0.5 + 0.20))
	return root

## Photoelectric sensor pair on brackets across the belt at local x.
## Emitter on -Z side, receiver on +Z side, dashed beam between.
static func build_photo_sensor(parent: Node3D, x: float, top_y: float, width: float, tag: String) -> Dictionary:
	var g := Node3D.new()
	g.name = "PhotoSensor_" + tag
	g.position = Vector3(x, 0, 0)
	parent.add_child(g)
	var out := {}
	for s in [-1.0, 1.0]:
		var z: float = s * (width * 0.5 + 0.12)
		box(g, Vector3(0.03, 0.22, 0.03), Vector3(0, top_y + 0.05, z), STEEL_DK, "Bracket", 0.7, 0.5)
		box(g, Vector3(0.05, 0.04, 0.06), Vector3(0, top_y + 0.16, z), Color(0.20, 0.22, 0.26), "SensorHead")
	var beam := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = 0.004
	cm.bottom_radius = 0.004
	cm.height = width + 0.24
	beam.mesh = cm
	beam.rotation_degrees = Vector3(90, 0, 0)
	beam.position = Vector3(0, top_y + 0.16, 0)
	beam.material_override = mat(Color(1.0, 0.1, 0.1, 1.0), 0.0, 0.3, true)
	beam.name = "Beam"
	g.add_child(beam)
	out["beam"] = beam
	out["led"] = led(g, Vector3(0, top_y + 0.20, -(width * 0.5 + 0.12)), AMBER, "SensorLED")
	label(g, tag, Vector3(0, top_y + 0.30, -(width * 0.5 + 0.12)))
	out["root"] = g
	return out

# ---------------------------------------------------------------------------
# PLC CABINET: floor-standing enclosure, hinged door ajar, mounting plate,
# DIN rails, PSU, CPU, DI/DO/COM modules with labels + LEDs, terminal rows,
# cable ducts, wiring, HMI panel, e-stop, door handle.
# Size ~0.8 x 2.0 x 0.5 m. Front faces +Z.
# ---------------------------------------------------------------------------
static func build_plc_cabinet() -> Node3D:
	var root := Node3D.new()
	root.name = "PLCCabinet"
	var W := 0.80
	var H := 2.00
	var D := 0.50
	box(root, Vector3(W, 0.10, D), Vector3(0, 0.05, 0), STEEL_DK, "Plinth")
	# shell: back, sides, top
	box(root, Vector3(W, H - 0.10, 0.02), Vector3(0, 0.10 + (H - 0.10) * 0.5, -D * 0.5 + 0.01), CAB_GREY, "BackPanel", 0.4, 0.5)
	for s in [-1.0, 1.0]:
		box(root, Vector3(0.02, H - 0.10, D), Vector3(s * (W * 0.5 - 0.01), 0.10 + (H - 0.10) * 0.5, 0), CAB_GREY, "SidePanel", 0.4, 0.5)
	box(root, Vector3(W, 0.02, D), Vector3(0, H - 0.01, 0), CAB_GREY, "Roof", 0.4, 0.5)
	# mounting plate (orange galvanised)
	var plate_y := 0.10 + (H - 0.10) * 0.5
	box(root, Vector3(W - 0.1, H - 0.30, 0.01), Vector3(0, plate_y, -D * 0.5 + 0.03), PLATE_ORANGE, "MountingPlate", 0.3, 0.6)
	var pz := -D * 0.5 + 0.045
	# horizontal cable ducts + DIN rails, 4 rows
	var rows := [1.78, 1.38, 0.98, 0.58]
	var row_names := ["PSU / SAFETY", "PLC CPU + DI/DO", "COMM + I/O", "TERMINALS"]
	for i in range(rows.size()):
		var ry: float = rows[i]
		box(root, Vector3(W - 0.12, 0.06, 0.06), Vector3(0, ry + 0.17, pz + 0.03), Color(0.35, 0.38, 0.42), "CableDuct")
		box(root, Vector3(W - 0.14, 0.035, 0.008), Vector3(0, ry, pz + 0.004), Color(0.80, 0.82, 0.85), "DINRail", 0.8, 0.3)
		label(root, row_names[i], Vector3(-W * 0.5 + 0.12, ry + 0.23, pz + 0.07), 0.0028)
	# row 1: PSU + safety relay + MCB breakers
	box(root, Vector3(0.14, 0.12, 0.10), Vector3(-0.28, rows[0] + 0.01, pz + 0.05), Color(0.20, 0.45, 0.28), "PSU_24V")
	label(root, "PSU 24VDC 10A", Vector3(-0.28, rows[0] + 0.09, pz + 0.105), 0.0022)
	led(root, Vector3(-0.24, rows[0] - 0.03, pz + 0.105), GREEN, "LED_PSU_OK")
	box(root, Vector3(0.09, 0.11, 0.09), Vector3(-0.10, rows[0] + 0.01, pz + 0.05), Color(0.90, 0.80, 0.10), "SafetyRelay")
	label(root, "SAFETY RLY", Vector3(-0.10, rows[0] + 0.08, pz + 0.098), 0.0020)
	for k in range(4):
		box(root, Vector3(0.018, 0.09, 0.07), Vector3(0.05 + k * 0.022, rows[0], pz + 0.04), Color(0.88, 0.88, 0.90), "MCB")
	# row 2: PLC CPU + DI + DO modules
	var mods := [["CPU", Color(0.12, 0.30, 0.55), -0.28], ["DI 16", Color(0.25, 0.27, 0.31), -0.14], ["DI 16", Color(0.25, 0.27, 0.31), -0.04], ["DO 16", Color(0.25, 0.27, 0.31), 0.06], ["DO 16", Color(0.25, 0.27, 0.31), 0.16]]
	for m in mods:
		var mw := 0.12 if m[0] == "CPU" else 0.085
		box(root, Vector3(mw, 0.20, 0.09), Vector3(m[2], rows[1] + 0.02, pz + 0.045), m[1], "Mod_" + m[0])
		label(root, m[0], Vector3(m[2], rows[1] + 0.10, pz + 0.093), 0.0024)
		for li in range(4):
			led(root, Vector3(m[2] - 0.025 + (li % 2) * 0.05, rows[1] - 0.02 - (li / 2) * 0.03, pz + 0.093), [GREEN, AMBER, GREEN, RED][li], "LED_%s_%d" % [m[0], li])
	# row 3: communication / Ethernet switch
	box(root, Vector3(0.12, 0.14, 0.09), Vector3(-0.26, rows[2] + 0.02, pz + 0.045), Color(0.20, 0.22, 0.26), "Mod_ETH_COM")
	label(root, "ETH / PN", Vector3(-0.26, rows[2] + 0.11, pz + 0.093), 0.0022)
	for p in range(4):
		box(root, Vector3(0.014, 0.012, 0.01), Vector3(-0.30 + p * 0.02, rows[2] - 0.01, pz + 0.093), Color(0.05, 0.05, 0.05), "RJ45")
	led(root, Vector3(-0.22, rows[2] + 0.07, pz + 0.093), GREEN, "LED_LINK")
	led(root, Vector3(-0.20, rows[2] + 0.07, pz + 0.093), AMBER, "LED_ACT")
	box(root, Vector3(0.10, 0.14, 0.09), Vector3(-0.12, rows[2] + 0.02, pz + 0.045), Color(0.25, 0.27, 0.31), "Mod_AI")
	label(root, "AI 8", Vector3(-0.12, rows[2] + 0.11, pz + 0.093), 0.0022)
	# row 4: terminal block strip with colour-coded wires
	for k in range(22):
		var tc := Color(0.55, 0.58, 0.62) if k % 5 != 0 else Color(0.20, 0.22, 0.26)
		box(root, Vector3(0.012, 0.06, 0.04), Vector3(-0.30 + k * 0.028, rows[3], pz + 0.03), tc, "Terminal")
	# wiring: vertical bundles between rows (24V red, 0V blue, signal grey)
	var wire_cols := [Color(0.85, 0.15, 0.15), Color(0.15, 0.25, 0.85), Color(0.5, 0.5, 0.55)]
	for wi in range(3):
		var wx: float = 0.30 + wi * 0.02
		box(root, Vector3(0.008, 1.05, 0.008), Vector3(wx, 1.15, pz + 0.025), wire_cols[wi], "Wire")
	# door: hinged on -X, swung open ~100 degrees so internals are visible
	var hinge := Node3D.new()
	hinge.name = "DoorHinge"
	hinge.position = Vector3(-W * 0.5, 0, D * 0.5)
	hinge.rotation_degrees = Vector3(0, -100, 0)
	root.add_child(hinge)
	box(hinge, Vector3(W, H - 0.12, 0.025), Vector3(W * 0.5, 0.10 + (H - 0.12) * 0.5, 0), CAB_GREY, "Door", 0.4, 0.5)
	box(hinge, Vector3(0.03, 0.14, 0.03), Vector3(W - 0.07, 1.00, 0.025), STEEL_DK, "DoorHandle", 0.8, 0.3)
	# HMI + e-stop + pilot lights on the door (face outward when swung)
	box(hinge, Vector3(0.30, 0.20, 0.02), Vector3(W * 0.5, 1.55, 0.02), Color(0.04, 0.05, 0.07), "HMI_Panel")
	label(hinge, "OPERATOR HMI", Vector3(W * 0.5, 1.68, 0.032), 0.0026)
	var estop := cyl(hinge, 0.035, 0.03, Vector3(W - 0.15, 1.20, 0.035), RED, "z", "EStopMushroom", 0.1, 0.4)
	cyl(hinge, 0.05, 0.012, Vector3(W - 0.15, 1.20, 0.022), Color(0.95, 0.80, 0.05), "z", "EStopCollar")
	estop.set_meta("note", "decorative; real e-stop state only via telemetry")
	return root
