extends SceneTree

## Task 5.6 LIVE screenshot capture driver.
##
## Connects the REAL cockpit (main.tscn) to the running QNX telemetry bridge,
## watches the live PLC stream, and writes one PNG per distinct observed PLC
## state (plus the SAFE_STATE_ACTIVE protective freeze).  Images are real
## renders of the 3D viewport, captured from actual JSON snapshots — they are
## NOT simulated or timer-driven.
##
## Run (non-headless, so rendering works):
##   godot --path . --script res://tests/live_shot_capture.gd
## Environment: COCKPIT_HOST / COCKPIT_PORT (default 192.168.56.103:7777).

var OUT_DIR := OS.get_environment("SHOT_OUT") if OS.get_environment("SHOT_OUT") != "" else "user://shots"
const WANT_STATES := ["IDLE", "APPROACH", "GRIP", "LIFT", "CARRY",
                      "PLACE", "RELEASE", "RETURN"]
# The 7 recurring cycle states (IDLE is a cold-start-only transient).  The run
# exits once all seven are captured.
const CYCLE_STATES := ["APPROACH", "GRIP", "LIFT", "CARRY",
                       "PLACE", "RELEASE", "RETURN"]

var ui: Node = null
var captured := {}
var last_plc := ""
var safe_captured := false
var unavail_captured := false
var last_write := {}          # state -> ticks when last written
var pending := ""
var pending_since := 0
var started := false
var max_runtime_ms := 150_000
var _nsnap := 0
var _dbg := true

func _initialize():
    DirAccess.make_dir_recursive_absolute(OUT_DIR)
    # The cockpit auto-connects to the bridge when COCKPIT_AUTOCONNECT=1;
    # its defaults are already 192.168.56.103:7777.  Rely on that.
    ui = load("res://main.tscn").instantiate()
    root.add_child(ui)
    # Give the scene a frame to build its layout, then wire the snapshot signal.
    _wire.call_deferred()
    _start_time = Time.get_ticks_msec()

func _wire():
    if ui == null:
        return
    ui.client.snapshot_received.connect(_on_snap)
    ui.client.status_changed.connect(_on_status)

var _start_time := 0

func _on_status(s: int, detail: String):
    print("STATUS ", s, " ", detail)
    if s == BridgeClient.Status.CONNECTED and not started:
        started = true

func _capture(name: String):
    var path := OUT_DIR.path_join(name + ".png")
    var img := ui.get_viewport().get_texture().get_image()
    if img == null:
        print("CAPTURE_FAIL no_image ", name)
        return
    var err := img.save_png(path)
    print("CAPTURE ", name, " -> ", path, " err=", err)
    captured[name] = true

func _on_snap(snap: Dictionary):
    var plc := str(snap.get("plc_state", "UNAVAILABLE"))
    var avail: bool = bool(snap.get("plc_data_available", false))
    var prot := str(snap.get("protective_state", "UNKNOWN"))
    if _dbg:
        print("SNAP plc=", plc, " avail=", avail, " prot=", prot)
    _nsnap += 1

    if prot == "SAFE_STATE_ACTIVE" and not safe_captured:
        safe_captured = true
        _capture("SAFE_STATE_ACTIVE")

    # Requirement 5.6 #9: missing PLC telemetry must freeze the model and
    # display "PLC DATA UNAVAILABLE".  Capture that visual state once when the
    # cell snapshot becomes unavailable.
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
        # The arm interpolates toward the target pose of the latest PLC state.
        # Capture only after it has stopped moving so each screenshot reflects the
        # FINAL pose of that state (GRIP vs LIFT vs CARRY differ in joint angles,
        # not just timing), instead of a mid-transition frame.  With the fast
        # animation the arm settles in ~0.23 s; the PLC dwells ~0.5 s, so a
        # 300 ms settle is safely after the arm stops and before the next state.
        var animating := false
        if ui != null and ui._cell != null and ui._cell.has_method("is_animating"):
            animating = ui._cell.is_animating()
        # IDLE is a brief (~60 ms) cold-start transient; capture it quickly.
        var settle := 100 if pending == "IDLE" else 300
        var hard_cap := 380  # just under the shortest dwell; force if needed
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
