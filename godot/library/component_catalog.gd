class_name ComponentCatalog
extends RefCounted
## PulseGuard RT — reusable component catalogue (dark-factory library).
## VISUAL ONLY. Nothing here is connected to a PLC, sensor, robot, AMR or
## hypervisor. Every entry carries a status tag so a catalogue item can never
## be presented as a working/connected device.
##
## Status tags:
##   SIMULATED     visual of a simulated/fixture-driven element in the 4-arm cell
##   REFERENCE     generic reference geometry (no behaviour)
##   LEGACY        built by the earlier single-cell scripts (godot/cell/*)
##   NOT_CONNECTED no device interface exists; decorative / structural only
##   PROPOSED      design proposal only; no model/telemetry evidence of routing

const STATUS_COLOR := {
	"SIMULATED": Color(0.98, 0.78, 0.30),
	"REFERENCE": Color(0.55, 0.78, 0.98),
	"LEGACY": Color(0.70, 0.70, 0.74),
	"NOT_CONNECTED": Color(0.95, 0.45, 0.40),
	"PROPOSED": Color(0.80, 0.60, 0.98),
}
const VALID_STATUS := ["SIMULATED", "REFERENCE", "LEGACY", "NOT_CONNECTED", "PROPOSED"]
const CATEGORIES := ["Control", "Robotics", "Conveying", "Inspection", "Mobility", "Safety", "Sorting", "IoT"]

static func entries() -> Array:
	return [
		{"id": "plc_cabinet", "name": "PLC Cabinet", "category": "Control", "variant": "grey enclosure + HMI door",
		 "source": "res://cell/cell_parts.gd :: CellParts.build_plc_cabinet", "status": "LEGACY",
		 "note": "Virtual PLC visual. No physical PLC is connected (DEVICE I/O: NOT CONFIGURED)."},
		{"id": "robot_arm_6axis", "name": "6-Axis Robot Arm", "category": "Robotics", "variant": "articulated, 2-finger gripper",
		 "source": "res://cell/robot_arm.gd :: RobotArm", "status": "LEGACY",
		 "note": "Single-cell arm with real joint hierarchy; pose-driven, no live robot link."},
		{"id": "conveyor_segment", "name": "Conveyor Segment", "category": "Conveying", "variant": "aluminium frame, rollers, belt",
		 "source": "res://cell/cell_parts.gd :: CellParts.build_conveyor", "status": "LEGACY",
		 "note": "Belt scroll is driven by the cell controller; decorative here."},
		{"id": "weigh_station", "name": "DWS / Weigh Station", "category": "Inspection", "variant": "scale + frame",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_weigh_station", "status": "LEGACY",
		 "note": "Weighing is simulated by the C model; no load cell attached."},
		{"id": "inspection_table", "name": "Manual Inspection Table", "category": "Inspection", "variant": "table + tray",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_inspection_table", "status": "LEGACY",
		 "note": "Manual/inspection hold area, kept separate from the main line."},
		{"id": "sort_station_red", "name": "Sort Station RED", "category": "Sorting", "variant": "RED",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_station", "status": "SIMULATED",
		 "note": "Zone station marker; counters come only from direct bridge fields."},
		{"id": "sort_station_blue", "name": "Sort Station BLUE", "category": "Sorting", "variant": "BLUE",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_station", "status": "SIMULATED",
		 "note": "Zone station marker."},
		{"id": "sort_station_green", "name": "Sort Station GREEN", "category": "Sorting", "variant": "GREEN",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_station", "status": "SIMULATED",
		 "note": "Zone station marker."},
		{"id": "sort_station_yellow", "name": "Sort Station YELLOW", "category": "Sorting", "variant": "YELLOW",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_station", "status": "SIMULATED",
		 "note": "Zone station marker; YELLOW value is shown only from a direct field, never derived."},
		{"id": "reject_chute", "name": "Reject Chute (shared)", "category": "Sorting", "variant": "single shared buffer",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_reject_chute", "status": "SIMULATED",
		 "note": "Matches the C model: ONE shared reject buffer."},
		{"id": "recycling_bin_proposed", "name": "Recycling / Reject Bin (per arm)", "category": "Sorting", "variant": "one per robot arm",
		 "source": "res://library/component_catalog.gd :: _build_recycling_bin", "status": "PROPOSED",
		 "note": "PROPOSED / SIMULATED ROUTING. No model, fixture or telemetry routes packages into per-arm bins."},
		{"id": "amr_vehicle", "name": "AMR Vehicle", "category": "Mobility", "variant": "low platform + LED strip",
		 "source": "res://library/component_catalog.gd :: _build_amr", "status": "SIMULATED",
		 "note": "AMR is fixture/simulated; no live fleet interface exists."},
		{"id": "estop", "name": "E-Stop Station", "category": "Safety", "variant": "mushroom button",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_estop", "status": "NOT_CONNECTED",
		 "note": "Visual only. NOT A CERTIFIED SAFETY FUNCTION."},
		{"id": "andon", "name": "Andon Light Stack", "category": "Safety", "variant": "3-colour stack",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_andon", "status": "NOT_CONNECTED",
		 "note": "Decorative unless bound to telemetry."},
		{"id": "light_curtain", "name": "Light Curtain", "category": "Safety", "variant": "infeed, 1.2 m",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_light_curtain", "status": "NOT_CONNECTED",
		 "note": "Visual only. NOT A CERTIFIED SAFETY FUNCTION."},
		{"id": "safety_fence", "name": "Safety Fence", "category": "Safety", "variant": "mesh with door gap",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_fence", "status": "NOT_CONNECTED",
		 "note": "Structural visual only."},
		{"id": "iot_sensor", "name": "IoT Sensor (TEMP)", "category": "IoT", "variant": "bracket + housing",
		 "source": "res://cell/cell_equipment.gd :: CellEquipment.build_iot_sensor", "status": "NOT_CONNECTED",
		 "note": "No physical sensor; telemetry is NOT_CONFIGURED unless fixture-driven."},
		{"id": "hmi_panel", "name": "HMI Panel", "category": "Control", "variant": "wall/stand display",
		 "source": "res://library/component_catalog.gd :: _build_hmi", "status": "REFERENCE",
		 "note": "Static reference display; the Cockpit is the real UI."},
	]

static func get_entry(id: String) -> Dictionary:
	for e in entries():
		if e["id"] == id:
			return e
	return {}

static func _mat(c: Color, metallic := 0.2, rough := 0.6) -> StandardMaterial3D:
	return CellParts.mat(c, metallic, rough)

static func _build_recycling_bin(zone: String = "RED", zcol: Color = Color(0.9, 0.2, 0.2)) -> Node3D:
	var r := Node3D.new()
	r.name = "RecyclingBin"
	CellParts.box(r, Vector3(0.90, 0.72, 0.66), Vector3(0, 0.36, 0), Color(0.30, 0.35, 0.40), "Body", 0.7, 0.4)
	CellParts.box(r, Vector3(0.96, 0.08, 0.72), Vector3(0, 0.76, 0), Color(0.42, 0.46, 0.52), "Lid", 0.6, 0.45)
	CellParts.box(r, Vector3(0.06, 0.40, 0.66), Vector3(0.46, 0.40, 0), zcol, "ColourBand", 0.1, 0.55)
	var l1 := CellParts.label(r, "RECYCLING / REJECT · " + zone, Vector3(0, 1.10, 0), 0.0030)
	l1.modulate = Color(1.0, 0.9, 0.7)
	var l2 := CellParts.label(r, "PROPOSED / SIMULATED ROUTING", Vector3(0, 0.94, 0), 0.0024)
	l2.modulate = STATUS_COLOR["PROPOSED"]
	return r

static func _build_amr(zcol: Color = Color(0.2, 0.5, 0.95)) -> Node3D:
	var r := Node3D.new()
	r.name = "AMR"
	CellParts.box(r, Vector3(1.10, 0.22, 0.80), Vector3(0, 0.20, 0), Color(0.16, 0.18, 0.21), "Chassis", 0.7, 0.4)
	CellParts.box(r, Vector3(1.00, 0.06, 0.72), Vector3(0, 0.34, 0), Color(0.55, 0.58, 0.62), "Platform", 0.5, 0.5)
	CellParts.box(r, Vector3(1.12, 0.05, 0.04), Vector3(0, 0.22, 0.41), zcol, "LedStrip", 0.1, 0.4)
	for sx in [-0.4, 0.4]:
		for sz in [-0.34, 0.34]:
			CellParts.cyl(r, 0.09, 0.06, Vector3(sx, 0.09, sz), Color(0.04, 0.04, 0.05), "x", "Wheel")
	return r

static func _build_hmi() -> Node3D:
	var r := Node3D.new()
	r.name = "HMIPanel"
	CellParts.box(r, Vector3(0.08, 1.10, 0.08), Vector3(0, 0.55, 0), CellParts.STEEL_DK, "Stand", 0.7, 0.5)
	CellParts.box(r, Vector3(0.70, 0.44, 0.06), Vector3(0, 1.28, 0), Color(0.08, 0.09, 0.11), "Bezel", 0.5, 0.4)
	CellParts.box(r, Vector3(0.62, 0.36, 0.01), Vector3(0, 1.28, 0.035), Color(0.10, 0.22, 0.30), "Screen", 0.0, 0.3)
	CellParts.label(r, "HMI · REFERENCE", Vector3(0, 1.28, 0.05), 0.0026)
	return r

## Builds a fresh instance of a catalogue entry. Returns null for unknown ids.
static func build(id: String) -> Node3D:
	var n: Node3D = null
	match id:
		"plc_cabinet": n = CellParts.build_plc_cabinet()
		"robot_arm_6axis": n = RobotArm.new()
		"conveyor_segment": n = CellParts.build_conveyor(3.0, 0.7, 0.82)
		"weigh_station": n = CellEquipment.build_weigh_station()
		"inspection_table": n = CellEquipment.build_inspection_table()
		"sort_station_red": n = CellEquipment.build_station("RED", Color(0.90, 0.20, 0.18))
		"sort_station_blue": n = CellEquipment.build_station("BLUE", Color(0.20, 0.45, 0.95))
		"sort_station_green": n = CellEquipment.build_station("GREEN", Color(0.20, 0.80, 0.35))
		"sort_station_yellow": n = CellEquipment.build_station("YELLOW", Color(0.98, 0.82, 0.15))
		"reject_chute": n = CellEquipment.build_reject_chute()
		"recycling_bin_proposed": n = _build_recycling_bin()
		"amr_vehicle": n = _build_amr()
		"estop": n = CellEquipment.build_estop()
		"andon": n = CellEquipment.build_andon()
		"light_curtain": n = CellEquipment.build_light_curtain(1.2)
		"safety_fence": n = CellEquipment.build_fence([Vector3(-0.8, 0, -0.8), Vector3(0.8, 0, -0.8), Vector3(0.8, 0, 0.8)], 1)
		"iot_sensor": n = CellEquipment.build_iot_sensor("TEMP")
		"hmi_panel": n = _build_hmi()
	return n
