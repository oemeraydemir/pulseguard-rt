class_name TelemetryRecorder
extends RefCounted

## OBSERVER-ONLY recorder of what the Cockpit's BridgeClient actually RECEIVED.  It has NO method that writes
## to the bridge, a socket, a PLC, a manager or any actuator.  Records are RECEIPTS and LINK observations on
## the Cockpit's own clock (Time.get_ticks_usec); values the bridge reported are kept as "reported", never as
## verified runtime state.  The bridge's own timestamps are target-clock data and are never compared with the
## Cockpit clock.  Bounded: when CAPACITY is exceeded the OLDEST record is dropped and `dropped` is counted
## (an export with dropped > 0 is imported by pgrt as COLLECTION_INCOMPLETE).  Export format:
## pgrt.telemetry.capture/1 (JSON Lines) consumed by tool/pgrt/telemetry_import.py.

const CAPACITY := 512
const SCHEMA := "pgrt.telemetry.capture/1"
const LINK_NAMES := ["DISCONNECTED", "CONNECTING", "CONNECTED", "ERROR", "RECONNECTING"]   # == BridgeClient.Status order
const REPORTED_KEYS := ["stale", "protective_state", "fault_active", "active_fault_seq", "highest_fault_seq",
	"condition_cleared", "actuator_result", "pending_cmd", "pending_cmd_seq", "plc_data_available", "plc_state",
	"manager_uptime_ms", "version", "actuator_provenance", "observer", "bridge_session", "completed_cycles", "current_cycle", "plc_fault_mask", "plc_snapshot_timestamp", "sorting_step", "package_id", "package_color", "package_weight_g", "package_destination", "cnt_A", "cnt_B", "cnt_C", "cnt_manual", "cnt_reject", "cnt_Y", "poll_seq", "timestamp", "last_valid_timestamp",
	"four_arm"]   # d13-four-arm/2 block kept VERBATIM (never reduced to a scalar) so pgrt can import the original structured observation

var source_label := "UNKNOWN"      # LIVE | FIXTURE | REPLAY | UNKNOWN (set by the owner; never inferred from values)
var records: Array = []
var dropped := 0
var rejected_lines := 0
var rx_total := 0
var _rx_seq := 0
var _link_n := 0
var _link_session := ""
var _prev_state := "DISCONNECTED"

func _now_ns() -> int:
	return Time.get_ticks_usec() * 1000

func _push(rec: Dictionary) -> void:
	records.append(rec)
	if records.size() > CAPACITY:
		records.pop_front()
		dropped += 1

func attach(client: Node, label: String) -> void:
	source_label = label if label in ["LIVE", "FIXTURE", "REPLAY"] else "UNKNOWN"
	client.status_changed.connect(on_status)
	client.raw_line_received.connect(on_raw_line)

## A new link session starts whenever the link (re)enters CONNECTING/CONNECTED from a down state, so a bridge
## restart or reconnect is never merged into the previous session's sequence.
func on_status(s: int, detail: String) -> void:
	var name: String = LINK_NAMES[s] if s >= 0 and s < LINK_NAMES.size() else "ERROR"
	if _link_session.is_empty() or (name == "CONNECTING" and _prev_state in ["DISCONNECTED", "ERROR"]):
		_link_n += 1
		_link_session = "link-%d-%d" % [_link_n, Time.get_ticks_msec()]
	_prev_state = name
	_push({"kind": "LINK", "host_rx_ns": _now_ns(), "link_session": _link_session, "state": name, "detail": detail.substr(0, 120)})

func on_raw_line(line: String, parsed_ok: bool) -> void:
	if not parsed_ok:
		rejected_lines += 1          # counted, never turned into a receipt
		return
	var data = JSON.parse_string(line.strip_edges())
	if typeof(data) != TYPE_DICTIONARY:
		rejected_lines += 1
		return
	if _link_session.is_empty():
		on_status(2, "implicit session (no status signal seen yet)")
	rx_total += 1
	_rx_seq += 1
	var rep := {}
	for k in REPORTED_KEYS:
		if data.has(k):
			rep[k] = data[k]
	_push({"kind": "RECEIPT", "host_rx_ns": _now_ns(), "link_session": _link_session, "rx_seq": _rx_seq,
		"raw_sha256": line.strip_edges().sha256_text(), "reported": rep})

## Link summary counted by THIS Cockpit from its own LINK records (observation, not process health).
func link_summary() -> Dictionary:
	var last := "UNKNOWN"
	var last_ns := -1
	var downs := 0
	var ups := 0
	var was_up := false
	var had_down_after_up := false
	for r in records:
		if str(r.get("kind", "")) != "LINK":
			continue
		var st := str(r.get("state", ""))
		last = st
		last_ns = int(r.get("host_rx_ns", -1))
		if st == "CONNECTED":
			if had_down_after_up:
				ups += 1            # a RE-connection (connected again after having been connected and lost)
				had_down_after_up = false
			was_up = true
		elif st in ["ERROR", "DISCONNECTED", "RECONNECTING"] and was_up:
			if not had_down_after_up:
				downs += 1
			had_down_after_up = true
	return {"last_state": last, "last_change_host_ns": last_ns, "disconnects": downs, "reconnects": ups, "link_sessions": _link_n}

func latest_bridge_observer() -> Dictionary:
	for i in range(records.size() - 1, -1, -1):
		var r: Dictionary = records[i]
		if str(r.get("kind", "")) == "RECEIPT":
			var o = (r.get("reported", {}) as Dictionary).get("observer", null)
			return o if typeof(o) == TYPE_DICTIONARY else {}
	return {}

func snapshot() -> Array:
	return records.duplicate(true)

var app_session_id := "app-%d-%d" % [int(Time.get_unix_time_from_system()), Time.get_ticks_msec()]
var _last_saved_sig := ""
var last_export_ok := false
var last_export_finalized := false
var last_export_error := 0          # 0 = none; otherwise Godot error code of the last FAILED export
var export_count := 0

## True when records/counters changed since the last successful export (autosave only writes when needed).
func dirty() -> bool:
	return _sig() != _last_saved_sig

func _sig() -> String:
	return "%d/%d/%d/%d" % [records.size(), _rx_seq, dropped, rejected_lines]

## Atomic export: write <path>.tmp, then rename over <path>.  A crash mid-write therefore never leaves a torn
## capture.  `finalized=false` marks a periodic autosave: if the application dies, the last autosave remains and
## pgrt imports it as an UNFINALIZED (incomplete) collection.  Only a clean shutdown writes finalized=true.
## The file is never "completed" by guessing: whatever was received is what is written.
func export_capture(path: String, finalized: bool = false) -> int:
	var dir := path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir):
		var mk := DirAccess.make_dir_recursive_absolute(dir)
		if mk != OK:
			return mk
	var tmp := path + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_line(JSON.stringify({"kind": "HEADER", "schema": SCHEMA, "source_label": source_label, "dropped": dropped,
		"capacity": CAPACITY, "rejected_lines": rejected_lines, "finalized": finalized, "link_sessions": _link_n, "app_session_id": app_session_id,
		"producer": "godot TelemetryRecorder (observer-only)",
		"clock": "Cockpit process Time.get_ticks_usec*1000 (not comparable with target or other hosts)"}))
	for r in records:
		f.store_line(JSON.stringify(r))
	f.flush()
	f.close()
	var rn := DirAccess.rename_absolute(tmp, path)
	if rn != OK:
		return rn
	_last_saved_sig = _sig()
	last_export_ok = true
	last_export_finalized = finalized
	export_count += 1
	return OK
