# Component 4 — RT clock, scheduling, latency, jitter, acceptance (2026-11-30)

**Status: INCOMPLETE.** Source/instrumentation/evaluator work is done and host-tested. Nothing in this document was run with `qcc` or on the QNX guest
(NOT RUN). No owner-approved numerical RT criterion exists, so acceptance is **BLOCKED** by design. Nothing here is a safety or certification claim.

## 1. Findings (from the actual source)
1. **Why `SCHED_FIFO=no`.** The unloaded 100 Hz run (`pg_master` S12) started `rt_bench` *without* `PRT_RT=1`. `prt_rt_setup()` returns 0 silently when
   `PRT_RT` is unset, so FIFO was **never requested**. The old output could not tell "not requested" from "refused". No evidence says the OS refused it.
2. **No deployment enables RT.** All five processes call `prt_rt_setup()` (rt_controller 56, safe_state_manager 54, virtual_cell 40, sensor_sim 38,
   telemetry_bridge 20), but it is opt-in (`PRT_RT=1`) and no launcher/deploy script in the tree sets it. The deployed processes therefore run with default
   scheduling. Enabling it in the deployment is a configuration decision (and changes scheduling of protective processes) — **not made here**.
3. **Clock path.** Every protective/telemetry timestamp comes from `prt_now_ms()` = `CLOCK_MONOTONIC` (observation records carry `"clock":"CLOCK_MONOTONIC"`);
   loops use `clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)`; no `CLOCK_REALTIME`/`time()`/`gettimeofday()` is used in `src/`.
4. **Defect fixed.** `prt_now_ms()` ignored the `clock_gettime()` result, so a failed read returned an *uninitialised* value. It now returns the defined value 0,
   counts the failure (`prt_clock_fail_count`), and a checked variant `prt_now_ms_checked()` exists. Healthy-path behaviour is unchanged.
5. **`rt_bench` measurement defects fixed:** early wake-ups were clamped to 0 (looked like perfect samples) → now invalid and counted; `clock_nanosleep` errors,
   failed clock reads and backwards clock steps were not checked → now invalid and counted; an unwritable `-o` file was silent → now exit 5; the percentile
   index used floor(n·p) → nearest-rank (a floating-point artefact at p99.9 was found by the new test and fixed); no p95, no jitter, no scheduling/clock identity in the JSON → added.
6. **Timer granularity (hypothesis, not a finding).** p50 ≈ 3.3 ms at 100 Hz unloaded is far above scheduler latency and looks like timer-tick/VM granularity; the old
   output could not show it. v2 reports `clock.res_ns` and (QNX) `timer_tick_ns` so the next target run can confirm or refute it. `tool/t_clock_cost.c` (existing) covers clock-read cost.

## 2. What changed (files)
| File | Change |
|---|---|
| `src/prt_proto.h` | checked monotonic read, defined failure value, failure counter, test injection hook `PRT_CLOCK_GETTIME` |
| `src/prt_rt.h` | `prt_rt_status_t`, pure `prt_rt_classify_fifo()`, `prt_rt_setup_ex()` (same behaviour as `prt_rt_setup`; priority range-checked, never clamped) |
| `src/prt_rt_stats.h` (new) | nearest-rank percentiles, summary (p50/p95/p99/p99.9/max/stddev/misses), invalid-sample accounting, timestamp checks |
| `tool/rt_bench.c` | v2: scheduling/clock/load identity, validity accounting, JSON `prt_rt_bench/2` (all v1 keys kept), `-J`, bounded `-D` duty profile with watchdog + hard abort |
| `tool/rt_acceptance.py` (project evaluator, extended) | additionally understands the rt_bench v2 lines/JSON: invalid samples, status, clock validity, scheduling state, load profile. Verdict vocabulary unchanged. The undecided criterion stays in `config/pulseguard/rt_acceptance.json` (no second criterion file, no second evaluator) |
| `tool/t_rt_stats.c`, `tool/t_rt_acceptance_v2_selftest.py` (new) | host tests (C checks + 11 Python tests; the existing evaluator tests stay in `test_pgrt.py`) |
| `tool/pg_master.py` | **not changed by this work**: the project's S12 already runs the two unloaded configurations (baseline / `PRT_RT=1`) and calls `rt_acceptance.py`; the v2 `rt_bench` keeps every output line it parses |
| `tool/run_rt_component4.sh` (new) | WorkBuddy runner (optional `--with-duty-load`) |
| `tool/qnx_rt_evidence.sh` | comment update only (stays disabled) |

## 3. Evidence classes (never mix)
* **UNLOADED / scheduling not requested** — the historical measurement (p50 3,281 µs · p99 36,959 µs · max 91,019 µs · n=1000, `SCHED_FIFO=no`). Preserved as unloaded
  history, computed with the *old* percentile index; not recomputed, not relabelled as loaded or as RT acceptance.
* **UNLOADED / SCHED_FIFO requested** — new run B; JSON says ACTIVE or the exact refusal.
* **LOADED_BOUNDED_DUTY** — new, opt-in only. **LOADED_SATURATING_UNAPPROVED** — the old `-L N` pattern; refused without `PRT_BENCH_ALLOW_LOAD=1`.

## 4. Bounded load profile (`rt_bench -D P`, 1..50 %)
One load thread with *explicit* lowest-priority attributes (never inherited from the measuring thread; creation failure ⇒ refuse), burning P % of every 10 ms.
Guards: needs `PRT_BENCH_ALLOW_LOAD=1`; `SIGALRM` watchdog (duration + grace, process exit 124); hard abort when a single wake-up exceeds `-A` µs (status ABORTED, exit 3);
bounded duration. It touches no watchdog, latch or protective process; the runner refuses to start while any `prt_*` process runs on the guest. **Not executed on the guest.**

## 5. Acceptance — owner input needed (exact)
No numerical RT criterion exists in the requirements or project documents (`docs/REQUIREMENTS_TRACEABILITY.md` lists latency as NM). `config/pulseguard/rt_acceptance.json` has `approved: null` and only a
**PROPOSED_NOT_APPROVED** block (p99 <= 20 ms, max <= 40 ms, FIFO required, >= 1000 samples; rationale and risk are in that file). `tool/rt_acceptance.py` returns
**ACCEPTANCE_CRITERION_MISSING** (exit 2) for every measurement until the owner fills `approved` with `approved_by` and the limits (optionally `require_load_profile`, `require_sched_fifo`, `min_samples`).
Nothing was added or changed in that criterion file by this work. Verdicts: PASS / FAIL / ACCEPTANCE_CRITERION_MISSING / INVALID_MEASUREMENT.

## 6. Open finding — clock-failure policy (owner/safety decision, not changed)
If `clock_gettime(CLOCK_MONOTONIC)` ever failed, `prt_now_ms()` returns 0 and `prt_wd_expired()` treats "now < last" as *not expired* (documented behaviour for a backwards clock).
A fail-closed policy (e.g. treat a clock failure as expired / enter safe state) would change protective behaviour and needs the owner. It does not occur on a healthy QNX 8 target.

## 7. Verification status
| Check | Result |
|---|---|
| `t_rt_stats` (host C) | PASS (exit 0) |
| `t_rt_acceptance_v2_selftest.py` | 11 tests OK; `test_pgrt.py` 54 tests OK |
| Host C regression (`stage_c_regression` logic), before vs after | 24 PASS → 25 PASS, 0 FAIL, 15 BLOCKED (QNX-only, unchanged) |
| `rt_bench` host runs (unloaded, FIFO request, duty load, refusal, hard abort, bad `-o`) | behaved as specified; **host, not QNX evidence** |
| `rt_bench.c` with `-D__QNX__` + stub headers | syntax OK (not a qcc build) |
| qcc cross-build, guest runs, ABI on target | **NOT RUN** |

## 8. WorkBuddy commands
`bash tool/run_rt_component4.sh` (runs A and B, unloaded; writes decision files via rt_acceptance.py) · `bash tool/run_rt_component4.sh --with-duty-load` (adds C, opt-in). Then report the three `*.decision.json` and exit codes.
Master: `python tool/pg_master.py` (S12 now records both unloaded runs and their acceptance decisions).
