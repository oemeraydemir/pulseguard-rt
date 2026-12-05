class_name DeviceHealth
extends RefCounted

## Read-only device / process health derived ONLY from telemetry that the bridge
## really delivers, plus the cockpit's own receive timestamps.  No I/O, no
## sockets, no time source: the caller passes `now_ms` (testable, deterministic).
##
## What is observable today (see docs/EDGE_IOT_AI_PROPOSAL.md):
##   telemetry_link      cockpit<->bridge TCP + message age
##   safe_state_manager  bridge `stale` flag + manager_uptime_ms progression
##   virtual_cell        plc_data_available + plc_snapshot_timestamp progression
## NOT observable (no observer path): sensor_sim, rt_controller -> always UNKNOWN.
##
## States (never conflated):
##   ONLINE        recent data AND progression observed
##   STALE         data exists but is old / not progressing / flagged stale
##   DISCONNECTED  the producing endpoint is known to be unreachable
##   UNKNOWN       cannot be determined (no data, or observing path is down)
## Identity here is a LABEL for display, not authentication.

const STATE_ONLINE := "ONLINE"
const STATE_STALE := "STALE"
const STATE_DISCONNECTED := "DISCONNECTED"
const STATE_UNKNOWN := "UNKNOWN"

const LINK_STALE_MS := 1500      # no JSON line for this long while TCP is up
const PROGRESS_STALL_MS := 1500  # counter unchanged for this long

var _connected := false
var _ever_connected := false
var _last_msg_ms := -1
var _snap: Dictionary = {}
var _snap_count := 0

# manager uptime progression
var _mgr_uptime := -1
var _mgr_change_ms := -1
var _mgr_updates := 0
var _mgr_restarts := 0
# cell timestamp progression
var _plc_ts := -1
var _plc_change_ms := -1
var _plc_updates := 0
var _plc_regressions := 0

func on_link(connected: bool, now_ms: int) -> void:
	_connected = connected
	if connected:
		_ever_connected = true
	else:
		# Progress baselines are meaningless across a reconnect.
		_mgr_uptime = -1
		_plc_ts = -1

func observe(snap: Dictionary, now_ms: int) -> void:
	_snap = snap
	_snap_count += 1
	_last_msg_ms = now_ms
	var up := int(snap.get("manager_uptime_ms", -1))
	if up >= 0 and not bool(snap.get("stale", false)):
		if _mgr_uptime < 0:
			_mgr_change_ms = now_ms
		elif up > _mgr_uptime:
			_mgr_change_ms = now_ms
			_mgr_updates += 1
		elif up < _mgr_uptime:
			_mgr_restarts += 1          # uptime went backwards: manager restarted
			_mgr_change_ms = now_ms
		_mgr_uptime = up
	if bool(snap.get("plc_data_available", false)):
		var ts := int(snap.get("plc_snapshot_timestamp", -1))
		if _plc_ts < 0:
			_plc_change_ms = now_ms
		elif ts != _plc_ts:
			_plc_change_ms = now_ms
			if ts > _plc_ts:
				_plc_updates += 1
			else:
				_plc_regressions += 1
		_plc_ts = ts
	else:
		_plc_ts = -1

func _dev(id: String, name: String, st: String, age_ms: int, progress: int, detail: String, source: String) -> Dictionary:
	return {
		"id": id, "name": name, "type": "live telemetry source",
		"state": st, "age_ms": age_ms, "progress": progress,
		"detail": detail, "source": source,
	}

func evaluate(now_ms: int) -> Array:
	var out: Array = []

	# --- telemetry link (transport) ---
	var msg_age := -1 if _last_msg_ms < 0 else now_ms - _last_msg_ms
	var ls := STATE_UNKNOWN
	var ld := "no connection attempted yet"
	if _connected:
		if msg_age < 0:
			ls = STATE_UNKNOWN
			ld = "TCP up, no JSON line yet"
		elif msg_age > LINK_STALE_MS:
			ls = STATE_STALE
			ld = "TCP up but no data for %d ms" % msg_age
		else:
			ls = STATE_ONLINE
			ld = "receiving JSON lines"
	elif _ever_connected:
		ls = STATE_DISCONNECTED
		ld = "TCP link lost (transport only; says nothing about the protective core)"
	out.append(_dev("telemetry_link", "Telemetry bridge link", ls, msg_age, _snap_count, ld, "cockpit TCP client"))

	var link_ok := _connected and _last_msg_ms >= 0 and msg_age <= LINK_STALE_MS
	var no_obs := "observation path down (bridge link) - state unknown"

	# --- safe_state_manager ---
	var ms := STATE_UNKNOWN
	var md := no_obs
	var m_age := -1
	if link_ok and not _snap.is_empty():
		if bool(_snap.get("stale", false)):
			ms = STATE_STALE
			md = "bridge reports manager unreachable; values are last valid"
		elif _mgr_uptime < 0:
			ms = STATE_UNKNOWN
			md = "no manager_uptime_ms in telemetry (older bridge?)"
		else:
			m_age = now_ms - _mgr_change_ms
			if m_age > PROGRESS_STALL_MS:
				ms = STATE_STALE
				md = "manager uptime not advancing for %d ms" % m_age
			else:
				ms = STATE_ONLINE
				md = "responding; uptime %d ms" % _mgr_uptime
				if _mgr_restarts > 0:
					md += " (restart observed x%d)" % _mgr_restarts
	out.append(_dev("safe_state_manager", "Safe-state manager (prt_safe)", ms, m_age, _mgr_updates, md, "manager snapshot via bridge"))

	# --- virtual_cell (PLC) ---
	var cs := STATE_UNKNOWN
	var cd := no_obs
	var c_age := -1
	if link_ok and not _snap.is_empty():
		if not bool(_snap.get("plc_data_available", false)):
			cs = STATE_DISCONNECTED
			cd = "bridge cannot query the cell"
		else:
			c_age = now_ms - _plc_change_ms
			if c_age > PROGRESS_STALL_MS:
				cs = STATE_STALE
				cd = "PLC snapshot timestamp frozen for %d ms" % c_age
			else:
				cs = STATE_ONLINE
				cd = "scanning; PLC %s" % str(_snap.get("plc_state", "?"))
			var fm := int(_snap.get("plc_fault_mask", -1))
			if fm > 0:
				cd += " | PLC FAULT " + ",".join(BridgeSnapshot.plc_fault_names(fm))
	out.append(_dev("virtual_cell", "Virtual cell / PLC (prt_cell)", cs, c_age, _plc_updates, cd, "cell snapshot via bridge"))

	# --- not observable ---
	out.append(_dev("rt_controller", "RT controller", STATE_UNKNOWN, -1, 0,
		"no observer path in current telemetry", "none"))
	out.append(_dev("sensor_sim", "Sensor simulator", STATE_UNKNOWN, -1, 0,
		"heartbeat flows only to rt_controller; not exported", "none"))
	return out
