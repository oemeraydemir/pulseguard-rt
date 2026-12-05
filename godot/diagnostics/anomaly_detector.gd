class_name AnomalyDetector
extends RefCounted

## Local, deterministic, ADVISORY statistical anomaly detector for the cockpit.
##
## HONEST LABEL: this is an online STATISTICAL / UNSUPERVISED baseline (warm-up
## Welford statistics, then an EWMA mean/variance baseline, z-scores and an
## EWMA trend test) plus a few RULE-based observations.  It is NOT a trained
## machine-learning model and no neural network is involved.  Every finding
## carries `method` = "statistical" or "rule".
##
## BOUNDARY: pure observer.  Input = telemetry snapshots + caller-supplied local
## receive time.  Output = findings (data).  It has no I/O, no sockets, no clock,
## no randomness; it can never influence the protective path, the PLC, or any
## recovery decision.  A finding is NOT a protective fault and NOT a root cause.
##
## FEATURES (all measurable from existing telemetry, nothing fabricated):
##   interval_ms  local arrival spacing of consecutive snapshots (bridge poll
##                cadence + transport; NOT a sensor heartbeat, NOT PLC scan time)
##   jitter_ms    |interval - previous interval|
##   progress     manager_uptime_ms and plc_snapshot_timestamp advancing / stalling
##   stale flag, PLC fault mask, protective state, highest_fault_seq changes
##
## SCORE: for statistical findings `score` is the z-score (standard deviations
## above the learned baseline) - a mathematically defined quantity, not a
## probability.  Rule findings have score = null.  No confidence percentage is
## ever produced.
##
## MEMORY: fixed-size state + findings ring (HISTORY_CAP).  In-memory only: lost
## on cockpit restart (no persistence, so no corruption handling is needed).

const WARMUP_N := 30            # samples before statistical findings are allowed
const BASE_ALPHA := 0.02        # baseline adaptation rate (after warm-up)
const FAST_ALPHA := 0.25        # fast EWMA used for the trend test
const Z_POINT := 6.0            # single-sample threshold (sigma)
const Z_TREND := 4.0            # EWMA trend threshold (in EWMA sigma)
const TREND_MIN_RUN := 3        # consecutive trend exceedances required
const MIN_STD_MS := 10.0        # std floor (avoids z blow-up on a very regular baseline; untuned on real data)
const STALL_RUN := 3            # consecutive samples with unchanged counter
const GAP_WINDOW := 60          # samples
const GAP_RECURRENCE := 3       # gap events inside the window -> "recurring"
const FAULT_WINDOW := 600       # samples
const FAULT_RECURRENCE := 3
const RECOVER_N := 10           # clear-after N consecutive normal samples (derived codes)
const INVALID_RUN_DEGRADED := 3
const HISTORY_CAP := 50

const SEV_INFO := "INFO"
const SEV_WARNING := "WARNING"
const SEV_CRITICAL := "CRITICAL"

# kind separates what a finding IS (task 4.4)
const KIND_SNAPSHOT := "observed_snapshot"      # reserved: plain current value
const KIND_TRANSITION := "detected_transition"
const KIND_ANOMALY := "inferred_anomaly"
const KIND_PROTECTIVE := "confirmed_protective_event"
const KIND_PLC_FAULT := "observed_plc_fault"
const KIND_RECOVERY := "recovery"
const KIND_QUALITY := "data_quality"

var _feat_interval: Dictionary = _feat_new()
var _feat_jitter: Dictionary = _feat_new()

var _prev_t := -1
var _prev_interval := -1.0
var _prev_up := -1
var _prev_plc_ts := -1
var _prev_highest_seq := -1
var _up_stall := 0
var _plc_stall := 0
var _sample_idx := 0
var _invalid_run := 0
var _invalid_total := 0
var _gap_events: Array = []     # sample indices of gap events (bounded by window pruning)
var _fault_events: Array = []   # sample indices of highest_fault_seq advances

# active derived conditions: code -> {"since": t_ms, "ok_run": int}
var _active: Dictionary = {}
var _findings: Array = []
var _next_id := 1
var _findings_total := 0

static func _feat_new() -> Dictionary:
	return {"n": 0, "mean": 0.0, "m2": 0.0, "var": 0.0, "fast": 0.0, "fast_init": false, "run": 0}

# ---------------------------------------------------------------- statistics

static func _feat_std(f: Dictionary) -> float:
	return maxf(sqrt(maxf(float(f["var"]), 0.0)), MIN_STD_MS)

static func _feat_warm(f: Dictionary) -> bool:
	return int(f["n"]) >= WARMUP_N

## Evaluates x against the CURRENT baseline (before updating it) and updates the
## fast EWMA / run counter.  Returns {"z": float, "trend_z": float, "trend": bool}.
static func _feat_eval(f: Dictionary, x: float) -> Dictionary:
	var res := {"z": 0.0, "trend_z": 0.0, "trend": false}
	if not bool(f["fast_init"]):
		f["fast"] = x
		f["fast_init"] = true
	else:
		f["fast"] = FAST_ALPHA * x + (1.0 - FAST_ALPHA) * float(f["fast"])
	if _feat_warm(f):
		var sd := _feat_std(f)
		res["z"] = (x - float(f["mean"])) / sd
		var ewma_sd := sd * sqrt(FAST_ALPHA / (2.0 - FAST_ALPHA))
		res["trend_z"] = (float(f["fast"]) - float(f["mean"])) / ewma_sd
		if float(res["trend_z"]) >= Z_TREND:
			f["run"] = int(f["run"]) + 1
		else:
			f["run"] = 0
		res["trend"] = int(f["run"]) >= TREND_MIN_RUN
	return res

## Baseline update.  During warm-up: Welford on every valid sample.  After
## warm-up: EWMA mean/variance, but only from samples judged normal, so an
## anomaly cannot teach the baseline that it is normal.
static func _feat_learn(f: Dictionary, x: float, normal: bool) -> void:
	if not _feat_warm(f):
		var n := int(f["n"]) + 1
		f["n"] = n
		var d := x - float(f["mean"])
		f["mean"] = float(f["mean"]) + d / float(n)
		f["m2"] = float(f["m2"]) + d * (x - float(f["mean"]))
		if n > 1:
			f["var"] = float(f["m2"]) / float(n - 1)
		return
	if not normal:
		return
	var dd := x - float(f["mean"])
	f["mean"] = float(f["mean"]) + BASE_ALPHA * dd
	f["var"] = (1.0 - BASE_ALPHA) * (float(f["var"]) + BASE_ALPHA * dd * dd)

# ------------------------------------------------------------------- control

## Call when the TCP link was lost / re-established: spacing across a
## reconnect is not a measurement.  The learned baseline is kept.
func reset_continuity() -> void:
	_prev_t = -1
	_prev_interval = -1.0
	_prev_up = -1
	_prev_plc_ts = -1
	_up_stall = 0
	_plc_stall = 0
	_feat_interval["run"] = 0
	_feat_interval["fast_init"] = false
	_feat_jitter["run"] = 0
	_feat_jitter["fast_init"] = false

func findings() -> Array:
	return _findings.duplicate(true)

func active_codes() -> Array:
	var k: Array = _active.keys()
	k.sort()
	return k

func is_warm() -> bool:
	return _feat_warm(_feat_interval)

func summary() -> Dictionary:
	return {
		"phase": "MONITORING" if is_warm() else "LEARNING",
		"samples": int(_feat_interval["n"]),
		"warmup_n": WARMUP_N,
		"interval_mean_ms": float(_feat_interval["mean"]),
		"interval_std_ms": _feat_std(_feat_interval),
		"jitter_mean_ms": float(_feat_jitter["mean"]),
		"jitter_std_ms": _feat_std(_feat_jitter),
		"active": active_codes(),
		"findings_total": _findings_total,
		"findings_kept": _findings.size(),
		"invalid_samples": _invalid_total,
		"method": "statistical baseline (EWMA/z-score) + rules; not a trained ML model",
	}

# ------------------------------------------------------------------ findings

func _emit(out: Array, t_ms: int, kind: String, code: String, sev: String, method: String,
		obs: String, evidence: Dictionary, expl: String, score, dq: String, cleared := false) -> void:
	var f := {
		"id": _next_id, "t_ms": t_ms, "kind": kind, "code": code, "severity": sev,
		"method": method, "observation": obs, "evidence": evidence,
		"explanation": expl, "score": score,
		"score_unit": "z (std devs above learned baseline)" if score != null else "none",
		"data_quality": dq, "cleared": cleared,
	}
	_next_id += 1
	_findings_total += 1
	_findings.append(f)
	if _findings.size() > HISTORY_CAP:
		_findings.pop_front()
	out.append(f)

## Edge-trigger helper for sustained conditions.
## `clear_after`: consecutive false samples needed to clear (1 = immediate).
func _track(out: Array, t_ms: int, code: String, cond: bool, clear_after: int,
		on_raise: Callable, dq: String) -> void:
	if cond:
		if not _active.has(code):
			_active[code] = {"since": t_ms, "ok_run": 0}
			on_raise.call()
		else:
			_active[code]["ok_run"] = 0
	elif _active.has(code):
		_active[code]["ok_run"] = int(_active[code]["ok_run"]) + 1
		if int(_active[code]["ok_run"]) >= clear_after:
			var dur: int = t_ms - int(_active[code]["since"])
			_active.erase(code)
			_emit(out, t_ms, KIND_RECOVERY, code, SEV_INFO, "rule",
				"%s no longer observed" % code,
				{"duration_ms": dur, "clear_after_samples": clear_after},
				"Condition absent for %d consecutive samples. Observed duration %d ms." % [clear_after, dur],
				null, dq, true)

func _prune(arr: Array, window: int) -> void:
	while arr.size() > 0 and _sample_idx - int(arr[0]) >= window:
		arr.pop_front()

# ---------------------------------------------------------------- main entry

## Feed ONE telemetry observation.  `t_ms` = cockpit-local receive time (must be
## non-decreasing); `snap` = normalized dict from BridgeSnapshot.parse_line, or
## anything else (counted as an invalid sample).  Returns findings emitted by
## THIS sample (also appended to the bounded history).
func observe_sample(t_ms: int, snap) -> Array:
	var out: Array = []
	_sample_idx += 1

	# ---- invalid-sample handling: never feeds features ----
	var valid: bool = snap is Dictionary and snap.has("stale") and snap.has("protective_state") \
		and t_ms >= 0 and (_prev_t < 0 or t_ms >= _prev_t)
	if not valid:
		_invalid_total += 1
		_invalid_run += 1
		_track(out, maxi(t_ms, 0), "DATA_QUALITY_DEGRADED", _invalid_run >= INVALID_RUN_DEGRADED, 1,
			func(): _emit(out, maxi(t_ms, 0), KIND_QUALITY, "DATA_QUALITY_DEGRADED", SEV_WARNING, "rule",
				"%d consecutive invalid telemetry samples" % _invalid_run,
				{"invalid_run": _invalid_run, "invalid_total": _invalid_total},
				"Samples were malformed or out of order; they were excluded from every statistic. Findings may lag until valid data resumes.",
				null, "DEGRADED"), "DEGRADED")
		return out
	_invalid_run = 0
	_track(out, t_ms, "DATA_QUALITY_DEGRADED", false, 1, func(): pass, "OK")

	var stale: bool = bool(snap["stale"])
	var warm := is_warm()
	var dq := "STALE_INPUT" if stale else ("OK" if warm else "WARMUP")

	# ---- direct observations (rules) ----
	_track(out, t_ms, "STALE_DATA", stale, 1,
		func(): _emit(out, t_ms, KIND_TRANSITION, "STALE_DATA", SEV_WARNING, "rule",
			"Bridge reports the manager snapshot as stale",
			{"stale": true},
			"The telemetry bridge could not obtain a fresh manager snapshot; the values shown are the last valid ones. This is a manager-reachability observation, not a TCP disconnect and not proof of a protective-core failure.",
			null, dq), dq)

	var pst := str(snap.get("protective_state", ""))
	_track(out, t_ms, "PROTECTIVE_SAFE_STATE", pst == "SAFE_STATE_ACTIVE", 1,
		func(): _emit(out, t_ms, KIND_PROTECTIVE, "PROTECTIVE_SAFE_STATE", SEV_INFO, "rule",
			"Protective manager reports SAFE_STATE_ACTIVE",
			{"protective_state": pst, "actuator_result": str(snap.get("actuator_result", "")),
				"active_fault_seq": int(snap.get("active_fault_seq", 0))},
			"Reported by the independent protective manager. This detector did not cause, confirm or evaluate it.",
			null, dq), dq)

	var fm := int(snap.get("plc_fault_mask", -1))
	_track(out, t_ms, "PLC_FAULT_LATCHED", fm > 0, 1,
		func(): _emit(out, t_ms, KIND_PLC_FAULT, "PLC_FAULT_LATCHED", SEV_CRITICAL, "rule",
			"PLC reports a latched fault: %s" % ",".join(BridgeSnapshot.plc_fault_names(fm)),
			{"plc_fault_mask": fm, "plc_state": str(snap.get("plc_state", ""))},
			"PLC-originated fault latch, separate from the manager's protective state. The PLC itself stops; there is no runtime reset path.",
			null, dq), dq)

	var hs := int(snap.get("highest_fault_seq", -1))
	if _prev_highest_seq >= 0 and hs > _prev_highest_seq:
		_fault_events.append(_sample_idx)
		_emit(out, t_ms, KIND_TRANSITION, "FAULT_SEQ_ADVANCED", SEV_INFO, "rule",
			"Manager highest_fault_seq advanced %d -> %d" % [_prev_highest_seq, hs],
			{"from": _prev_highest_seq, "to": hs},
			"A new protective fault sequence number was observed between two sampled snapshots (sampling may merge several events).",
			null, dq)
	_prev_highest_seq = hs
	_prune(_fault_events, FAULT_WINDOW)
	_track(out, t_ms, "FAULT_RECURRENCE", _fault_events.size() >= FAULT_RECURRENCE, RECOVER_N,
		func(): _emit(out, t_ms, KIND_ANOMALY, "FAULT_RECURRENCE", SEV_WARNING, "rule",
			"%d fault-sequence advances within %d samples" % [_fault_events.size(), FAULT_WINDOW],
			{"events": _fault_events.size(), "window_samples": FAULT_WINDOW},
			"Repeated protective faults in a short span. Possible causes (not confirmed): intermittent sensor, unstable producer, repeated test injection.",
			null, dq), dq)

	# ---- progress counters (only meaningful with fresh data) ----
	var up := int(snap.get("manager_uptime_ms", -1))
	if up >= 0 and not stale and _prev_up >= 0:
		if up < _prev_up:
			_emit(out, t_ms, KIND_TRANSITION, "COUNTER_REGRESSION", SEV_WARNING, "rule",
				"manager_uptime_ms went backwards %d -> %d" % [_prev_up, up],
				{"previous": _prev_up, "current": up, "counter": "manager_uptime_ms"},
				"Consistent with a manager restart (not confirmed; could also be a bridge/clock anomaly).",
				null, dq)
			_up_stall = 0
		elif up == _prev_up:
			_up_stall += 1
		else:
			_up_stall = 0
	if up >= 0 and not stale:
		_prev_up = up
	_track(out, t_ms, "MANAGER_PROGRESS_STALL", _up_stall >= STALL_RUN, RECOVER_N,
		func(): _emit(out, t_ms, KIND_ANOMALY, "MANAGER_PROGRESS_STALL", SEV_WARNING, "rule",
			"manager_uptime_ms unchanged for %d consecutive snapshots" % _up_stall,
			{"consecutive": _up_stall, "uptime_ms": up},
			"Telemetry keeps arriving while the manager clock does not advance. Possible causes (not confirmed): bridge reusing an old snapshot, manager not scheduled.",
			null, dq), dq)

	var plc_ok: bool = bool(snap.get("plc_data_available", false))
	var pts := int(snap.get("plc_snapshot_timestamp", -1))
	if plc_ok and _prev_plc_ts >= 0:
		if pts < _prev_plc_ts:
			_emit(out, t_ms, KIND_TRANSITION, "COUNTER_REGRESSION", SEV_WARNING, "rule",
				"plc_snapshot_timestamp went backwards %d -> %d" % [_prev_plc_ts, pts],
				{"previous": _prev_plc_ts, "current": pts, "counter": "plc_snapshot_timestamp"},
				"Consistent with a virtual_cell restart (not confirmed).", null, dq)
			_plc_stall = 0
		elif pts == _prev_plc_ts:
			_plc_stall += 1
		else:
			_plc_stall = 0
	if plc_ok:
		_prev_plc_ts = pts
	else:
		_prev_plc_ts = -1
		_plc_stall = 0
	_track(out, t_ms, "PLC_PROGRESS_STALL", _plc_stall >= STALL_RUN, RECOVER_N,
		func(): _emit(out, t_ms, KIND_ANOMALY, "PLC_PROGRESS_STALL", SEV_WARNING, "rule",
			"plc_snapshot_timestamp unchanged for %d consecutive snapshots" % _plc_stall,
			{"consecutive": _plc_stall, "plc_snapshot_timestamp": pts},
			"The cell's PLC update time is not advancing. Possible causes (not confirmed): PLC thread not scheduled, cell hung, bridge serving a cached value.",
			null, dq), dq)

	# ---- statistical features (interval cadence + jitter) ----
	if _prev_t >= 0:
		var interval := float(t_ms - _prev_t)
		var ev_i := _feat_eval(_feat_interval, interval)
		var normal_i := true
		if warm:
			var z: float = ev_i["z"]
			if z >= Z_POINT:
				normal_i = false
				_gap_events.append(_sample_idx)
				_emit(out, t_ms, KIND_ANOMALY, "INTERVAL_GAP", SEV_WARNING, "statistical",
					"Snapshot arrived %.0f ms after the previous one (learned mean %.0f ms)" % [interval, float(_feat_interval["mean"])],
					{"interval_ms": interval, "baseline_mean_ms": float(_feat_interval["mean"]),
						"baseline_std_ms": _feat_std(_feat_interval), "samples": int(_feat_interval["n"])},
					"Telemetry cadence was interrupted. Possible causes (not confirmed): bridge poll delay, manager/cell query timeout, network or guest scheduling stall. This is a cadence observation, not a measurement of PLC scan time.",
					z, dq)
			if bool(ev_i["trend"]):
				normal_i = false
		_prune(_gap_events, GAP_WINDOW)
		_track(out, t_ms, "RECURRING_INTERRUPTIONS", _gap_events.size() >= GAP_RECURRENCE, RECOVER_N,
			func(): _emit(out, t_ms, KIND_ANOMALY, "RECURRING_INTERRUPTIONS", SEV_WARNING, "statistical",
				"%d cadence interruptions within the last %d samples" % [_gap_events.size(), GAP_WINDOW],
				{"gap_events": _gap_events.size(), "window_samples": GAP_WINDOW},
				"Interruptions are recurring rather than isolated. Correlation with other findings does not establish a cause.",
				float(ev_i["z"]), dq), dq)
		_track(out, t_ms, "INTERVAL_DRIFT", warm and bool(ev_i["trend"]), RECOVER_N,
			func(): _emit(out, t_ms, KIND_ANOMALY, "INTERVAL_DRIFT", SEV_WARNING, "statistical",
				"Snapshot interval trending above baseline (fast EWMA %.1f ms vs mean %.1f ms)" % [float(_feat_interval["fast"]), float(_feat_interval["mean"])],
				{"fast_ewma_ms": float(_feat_interval["fast"]), "baseline_mean_ms": float(_feat_interval["mean"]),
					"baseline_std_ms": _feat_std(_feat_interval), "run": int(_feat_interval["run"])},
				"Cadence is slowing gradually. Possible causes (not confirmed): rising load on the QNX guest or host, growing queueing delay.",
				float(ev_i["trend_z"]), dq), dq)
		_feat_learn(_feat_interval, interval, normal_i and not stale)

		if _prev_interval >= 0.0:
			var jit := absf(interval - _prev_interval)
			var ev_j := _feat_eval(_feat_jitter, jit)
			var normal_j := not (warm and bool(ev_j["trend"]))
			_track(out, t_ms, "JITTER_INCREASE", warm and bool(ev_j["trend"]), RECOVER_N,
				func(): _emit(out, t_ms, KIND_ANOMALY, "JITTER_INCREASE", SEV_WARNING, "statistical",
					"Cadence jitter above learned baseline (fast EWMA %.1f ms vs mean %.1f ms)" % [float(_feat_jitter["fast"]), float(_feat_jitter["mean"])],
					{"fast_ewma_ms": float(_feat_jitter["fast"]), "baseline_mean_ms": float(_feat_jitter["mean"]),
						"baseline_std_ms": _feat_std(_feat_jitter), "run": int(_feat_jitter["run"])},
					"Snapshot spacing has become less regular than during learning. Possible causes (not confirmed): scheduling contention, bursty network.",
					float(ev_j["trend_z"]), dq), dq)
			_feat_learn(_feat_jitter, jit, normal_j and normal_i and not stale)
		_prev_interval = interval
	_prev_t = t_ms
	return out
