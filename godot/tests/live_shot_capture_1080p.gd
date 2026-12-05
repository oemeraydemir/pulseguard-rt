extends SceneTree

## Phase 1.1: LIVE 1920x1080 screenshot capture driver.
##
## Same logic as live_shot_capture.gd but forces a 1920x1080 viewport so the
## captured PNGs meet the acceptance resolution.  Connects the REAL cockpit to
## the running QNX telemetry bridge, watches the live PLC stream, and writes one
## PNG per distinct observed PLC state.  Images are real renders of the 3D
## viewport captured from actual JSON snapshots.
##
## Run (non-headless, so rendering works):
##   godot --path . --script res://tests/live_shot_capture_1080p.gd
## Environment: COCKPIT_HOST / COCKPIT_PORT (default 192.168.56.103:7777).

const W := 1920
const H := 1080

var OUT_DIR := OS.get_environment("SHOT_OUT") if OS.get_environment("SHOT_OUT") != "" else "user://shots"
const WANT_STATES := ["IDLE", "APPROACH", "GRIP", "LIFT", "CARRY",
                      "PLACE", "RELEASE", "RETURN"]
const CYCLE_STATES := ["APPROACH", "GRIP", "LIFT", "CARRY",
                       "PLACE", "RELEASE", "RETURN"]

var ui: Node = null
var captured := {}
var last_plc := ""
var safe_captured := false
var unavail_captured := false
var pending := ""
var pending_since := 0
var started := false
var max_runtime_ms := 180_000
var _nsnap := 0
var _dbg := false

func _initialize():
    DirAccess.make_dir_recursive_absolute(OUT_DIR)
    if DisplayServer.get_name() != "headless":
        DisplayServer.window_set_size(Vector2i(W, H))
    root.size = Vector2i(W, H)
    root.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
    root.content_scale_size = Vector2i(W, H)
    ui = load("res://main.tscn").instantiate()
    root.add_child(ui)
    _wire.call_deferred()
    _start_time = Time.get_ticks_msec()

func _wire():
    if ui == null:
        return
    ui.client.snapshot_received.connect(_on_snap)
    ui.client.status_changed.connect(_on_status)

var _start_time := 0

func _on_status(s: int, detail: String):
    if s == BridgeClient.Status.CONNECTED and not started:
        started = true

func _capture(name: String):
    var path := OUT_DIR.path_join(name + "_1080p.png")
    var img := ui.get_viewport().get_texture().get_image()
    if img == null:
        print("CAPTURE_FAIL no_image ", name)
        return
    var err := img.save_png(path)
    print("CAPTURE ", name, " -> ", path, " err=", err, " size=", img.get_width(), "x", img.get_height())
    captured[name] = true

func _on_snap(snap: Dictionary):
    var plc := str(snap.get("plc_state", "UNAVAILABLE"))
    var avail: bool = bool(snap.get("plc_data_available", false))
    var prot := str(snap.get("protective_state", "UNKNOWN"))
    _nsnap += 1

    if prot == "SAFE_STATE_ACTIVE" and not safe_captured:
        safe_captured = true
        _capture("SAFE_STATE_ACTIVE")

    if not avail and not unavail_captured and pending != "PLC_UNAVAILABLE":
        unavail_captured = true
        pending = "PLC_UNAVAILABLE"
        pending_since = Time.get_ticks_msec()

    if not avail:
        return
    if plc == "UNAVAILABLE":
        return

    if plc != last_plc:
        last_plc = plc
        if WANT_STATES.has(plc) and not captured.has(plc):
            pending = plc
            pending_since = Time.get_ticks_msec()

func _process(_dt: float) -> bool:
    if Time.get_ticks_msec() - _start_time > max_runtime_ms:
        print("TIMEOUT captured=", captured.keys())
        quit(0)
        return true
    if not pending.is_empty():
        var since := Time.get_ticks_msec() - pending_since
        var animating := false
        if ui != null and ui._cell != null and ui._cell.has_method("is_animating"):
            animating = ui._cell.is_animating()
        var settle := 100 if pending == "IDLE" else 300
        var hard_cap := 380
        if since >= settle and (not animating or since >= hard_cap):
            _capture(pending)
            pending = ""
    var all_cycle := true
    for st in CYCLE_STATES:
        if not captured.has(st):
            all_cycle = false
            break
    if all_cycle:
        print("ALL_CYCLE_CAPTURED=", captured.keys())
        quit(0)
        return true
    return false
