# RT_CLOCK_CONTRACTS — PulseGuard RT real-time and clock contracts

Status: authoritative RT/clock contract (2026-11-21). It distinguishes **requested RT configuration** from **verified runtime behavior**. No timing measurements are created here; measurement status is reported as NOT MEASURED until a target run occurs (owner decision D1).

---

## 1. RT setup behavior (requested configuration)

`src/prt_rt.h` provides opt-in RT hardening gated by `PRT_RT=1`, implemented by `prt_rt_setup(who, prio)`:

- `mlockall()` — memory locking (prevent paging).
- `pthread_setschedparam(..., SCHED_FIFO, prio)` — FIFO real-time scheduling.

Per-process call sites and requested priorities (verified in source):

| Process | `prt_rt_setup` call | Requested priority |
|---|---|---|
| `sensor_sim` | present | 38 |
| `rt_controller` | present | 56 |
| `safe_state_manager` | present | 54 |
| `virtual_cell` | present | 40 |
| `telemetry_bridge` | present | 20 |

Fail-soft behavior: if `PRT_RT` is not defined / setup fails, the process continues in normal (non-RT) scheduling; RT is an optimization, not a prerequisite for correctness.

## 2. Scheduling configuration

- `SCHED_FIFO` with the per-process priorities above.
- `virtual_cell` runs a PLC loop + actuator/query receiver sharing a priority-inheritance (`PTHREAD_PRIO_INHERIT`) world mutex; the PLC thread is created after `prt_rt_setup()` with default attributes.
- **UNVERIFIED on QNX:** whether the PLC thread inherits `SCHED_FIFO 40` from `main` (QNX default is inherit-scheduling). Confirm with `pidin` on a target. Priority is per-thread; process-level priority alone proves nothing.

## 3. Memory locking

- `mlockall()` requested for all five processes when `PRT_RT=1`.
- Not runtime-verified until executed on a real QNX guest (D1).

## 4. Degraded configuration behavior

- If RT setup is not active, processes run under normal scheduling but still function logically (fail-soft, documented).
- `virtual_cell` scan uses the **nominal** period as `dt` (not measured); after a scheduling stall it runs "slower than wall-clock" rather than raising spurious interlock timeouts.

## 5. Monotonic clock contracts

- Shared reference: `CLOCK_MONOTONIC` (via `clock_gettime(CLOCK_MONOTONIC, ...)` → ms).
- `event_ts` = producer-side event timestamp at production time.
- `arrival_ts` = receiver-side timestamp when event/ACK arrives, same clock reference.
- `epoch_id` = producer/system execution epoch, defined at process startup; not carried in pulse payloads.
- Cross-process comparability: depends on both sides using the same clock object and a common kernel epoch — **UNVERIFIED pending confirmation on QNX 8.0.0** (see `INTERFACE_CONTRACTS.md` §0).
- Guest monotonic timestamps for lifecycle observations come from the clock helper `src/prt_rt_clock.c` (separate focused cross-build; not built by `build_qnx_all.sh`).

## 6. Host and target clock domains

- **Host (adapter/import time):** `now_ns()` captured when the adapter runs (`lifecycle_bundle.py` import time), not at collection; host wall-clock UTC `created_host_wall_utc` kept separate; payload carries `host_import_wall_utc`.
- **Target (guest):** monotonic from `prt_rt_clock`.
- **Rule:** host monotonic and host wall-clock UTC are never compared with target clocks or used to compute cross-domain latency. No historical timestamp is fabricated.

## 7. Timestamp provenance

- Adapter/import observations are import-time evidence, not collection-time.
- `event_ts` vs `arrival_ts` are not interchangeable: `arrival_ts` reflects transport latency + receiver capture; `event_ts` reflects producer time.
- Ordering/freshness authority is the monotonic sequence within the current producer attach, not the timestamp.

## 8. Measurement limitations

- No latency/jitter measurements exist for the current (2026-11-21) runtime: `qnx_latency_jitter` and `safe_stop_to_ack` are **NOT MEASURED** in the synthetic bundle (`summary.json`).
- Real-time claims require target evidence (D1), which is currently BLOCKED/NOT RUN.
- VM-relative timings from the historical Stage A (2026-11-15) are not representative of a supported physical real-time target.
