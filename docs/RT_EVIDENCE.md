# Real-time evidence — status and how to produce it

**Why this exists:** the protective path claims bounded, deterministic behaviour. A claim needs numbers.

## What was added (IMPLEMENTED, host-compiled)
- `src/prt_rt.h` — opt-in `SCHED_FIFO` + `mlockall` for all five processes (`PRT_RT=1`, `PRT_RT_PRIO=n`).
  Default priorities: rt_controller 56 > safe_state_manager 54 > virtual_cell 40 > sensor_sim 38 >
  telemetry_bridge 20 — the observer path can never starve the protective path. Fail-soft if the OS refuses.
- `tool/rt_bench.c` — wake-up latency (µs, p50/p99/p99.9/max) at a chosen rate under N busy threads,
  plus QNX `MsgSend` round-trip time. JSON output.
- `tool/qnx_rt_evidence.sh` — **DISABLED**: the loaded benchmark previously destabilised the QNX guest. `rt_bench -L` now refuses to run without `PRT_BENCH_ALLOW_LOAD=1`. Only a short unloaded run is considered safe until a redesigned benchmark is approved.

## Evidence status (honest)
| Claim | Label |
|---|---|
| tool builds with `-Wall -Wextra -Werror` on host | EXECUTION-TESTED (Linux host; **not QNX evidence**) |
| `PRT_RT=1` outcome per feature, FIFO verified by read-back | EXECUTION-TESTED (Linux host, root and non-root) |
| QNX jitter / IPC RTT numbers | **PENDING** — run `tool/qnx_rt_evidence.sh` on the QNX 8.0 guest |
| 41 wire-format assertions | EXECUTION-TESTED on host via `tool/host_shim` (CI) |

Run on the guest, then paste the two JSON files into `docs/evidence/` and the table above.
Note: VirtualBox timing is not hard real-time; report numbers as "QNX 8.0 guest in VM".
