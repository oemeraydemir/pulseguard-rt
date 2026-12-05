extends SceneTree
## LIVE 3D-view screenshot harness (TEST ONLY).
## Connects the real cockpit to the running QNX bridge, switches the 3D cell
## to a named camera preset, waits for the arm/robot to settle, and captures one
## render. Uses real JSON telemetry (not synthetic).
##
## Run: godot --path . --script res://tests/live_shot_views.gd -- <view> <outdir>
## Views: OVERVIEW | ROBOT | PLC | TOP

const VIEWS := ["OVERVIEW", "ROBOT", "PLC", "TOP"]

var ui: Node = null
var view := "PLC"
var OUT_DIR := "user://shots"
var seennormal := false
var armed := false
var _start := 0
var _settle := 0
var _captured := false

func _initialize():
    var a := OS.get_cmdline_user_args()
    if a.size() > 0:
        view = a[0]
    if a.size() > 1:
        OUT_DIR = a[1]
    if not VIEWS.has(view):
        print("BAD_VIEW ", view)
        quit(2)
    DirAccess.make_dir_recursive_absolute(OUT_DIR)
    ui = load("res://main.tscn").instantiate()
    root.add_child(ui)
    _start = Time.get_ticks_msec()
    _wire.call_deferred()

func _wire():
    if ui == null:
        return
    ui.client.snapshot_received.connect(_on_snap)
    ui.client.status_changed.connect(_on_status)

func _on_status(s: int, detail: String):
    if s == BridgeClient.Status.CONNECTED:
        print("CONNECTED")

func _on_snap(snap: Dictionary):
    if armed:
        return
    var prot := str(snap.get("protective_state", "UNKNOWN"))
    var avail: bool = bool(snap.get("plc_data_available", false))
    if prot == "NORMAL" and avail:
        armed = true
        # apply the requested view to the 3D cell
        if ui._cell != null and ui._cell.has_method("set_view"):
            ui._cell.set_view(view, true)
        print("ARMED view=", view)

func _capture():
    var img := ui.get_viewport().get_texture().get_image()
    if img == null:
        print("CAPTURE_FAIL no_image")
        quit(1)
        return
    var path := OUT_DIR.path_join("view_" + view + ".png")
    var err := img.save_png(path)
    print("CAPTURE ", view, " -> ", path, " err=", err, " size=", img.get_width(), "x", img.get_height())
    _captured = true
    quit(0)

func _process(_dt: float) -> bool:
    if Time.get_ticks_msec() - _start > 90_000:
        print("TIMEOUT armed=", armed)
        quit(1)
        return true
    if armed and not _captured:
        _settle += 1
        if _settle > 40:
            _capture()
            return true
    return false
