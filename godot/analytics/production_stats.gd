class_name ProductionStats
extends RefCounted

## STATISTICAL / HEURISTIC production analytics — NOT machine learning.
## Methods: Welford running mean/variance, z-score vs the PREVIOUS baseline,
## simple rate counting.  A z-score is NOT a probability and the thresholds are
## uncalibrated demo values, not industrial standards.  Input: display states
## (ProductionAdapter) from the active source; every summary carries that source.
## In the C demo recipe package weights are class-fixed constants, so weight
## "variation" reflects the package-class mix, not process drift.

const WARMUP_N := 8
const Z_FLAG := 3.0
const THROUGHPUT_WINDOW_MS := 60000

var source := ProductionAdapter.SRC_UNKNOWN
var w_n := 0
var w_mean := 0.0
var w_m2 := 0.0
var w_last_z := 0.0
var w_last := -1
var cyc_n := 0
var cyc_mean := 0.0
var cyc_m2 := 0.0
var cyc_last_ms := -1
var completions: Array = []        # wall-clock msec of completions (window counting)
var quality_total := 0
var quality_na := 0
var _cur_id := -1
var _cur_start_ms := -1
var _done_ids := {}

func reset(new_source: String) -> void:
	source = new_source
	w_n = 0; w_mean = 0.0; w_m2 = 0.0; w_last_z = 0.0; w_last = -1
	cyc_n = 0; cyc_mean = 0.0; cyc_m2 = 0.0; cyc_last_ms = -1
	completions = []; quality_total = 0; quality_na = 0
	_cur_id = -1; _cur_start_ms = -1; _done_ids = {}

static func _std(n: int, m2: float) -> float:
	return sqrt(m2 / float(n - 1)) if n > 1 else 0.0

func observe(state: Dictionary, now_ms: int) -> void:
	var step: int = int(state.get("step", -1))
	quality_total += 1
	if step < 0 or int(state.get("completed_cycles", -1)) < 0:
		quality_na += 1
		return
	var pkg: Dictionary = state["pkg"]
	var pid: int = int(pkg.get("id", -1))
	if bool(state.get("has_current", false)) and pid >= 0 and pid != _cur_id:
		_cur_id = pid
		_cur_start_ms = now_ms
	if step == SortingAdapter.PkgStep.PACKAGE_COMPLETE and pid >= 0 and not _done_ids.has(pid):
		_done_ids[pid] = true
		completions.append(now_ms)
		if _cur_start_ms >= 0:
			cyc_last_ms = now_ms - _cur_start_ms
			cyc_n += 1
			var d := float(cyc_last_ms) - cyc_mean
			cyc_mean += d / float(cyc_n)
			cyc_m2 += d * (float(cyc_last_ms) - cyc_mean)
		var wg: int = int(pkg.get("weight_g", -1))
		if wg >= 0:
			var sd := _std(w_n, w_m2)
			w_last_z = (float(wg) - w_mean) / sd if (w_n >= WARMUP_N and sd > 0.0) else 0.0
			w_last = wg
			w_n += 1
			var dw := float(wg) - w_mean
			w_mean += dw / float(w_n)
			w_m2 += dw * (float(wg) - w_mean)
	while not completions.is_empty() and now_ms - int(completions[0]) > THROUGHPUT_WINDOW_MS:
		completions.pop_front()

func summary(now_ms: int) -> Dictionary:
	var warm := w_n >= WARMUP_N
	return {
		"source": source,
		"method": "statistical (Welford mean/std, z-score, rate counting) — not ML; z is not a probability; thresholds uncalibrated",
		"weight": {"n": w_n, "mean_g": w_mean, "std_g": _std(w_n, w_m2), "last_g": w_last,
			"z_last": w_last_z, "phase": "MONITORING" if warm else "WARM-UP (%d/%d)" % [w_n, WARMUP_N],
			"flag": warm and absf(w_last_z) >= Z_FLAG},
		"cycle_time": {"n": cyc_n, "mean_ms": cyc_mean, "std_ms": _std(cyc_n, cyc_m2), "last_ms": cyc_last_ms},
		"throughput_per_min": completions.size(),
		"data_quality": {"states": quality_total, "not_available": quality_na},
		"timestamp_ms": now_ms,
	}
