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
| QNX wake-up latency, unloaded, VirtualBox guest | **MEASURED** — see "Guest measurement" below (not a guarantee) |
| QNX `MsgSend` round trip | **MEASURED** in `PGEV_QNXG_20261206T070318Z_72a3a3`: 2000 round trips per variant, guest clock, unloaded — see "MsgSend round trip" below |
| Command-ACK latency, heartbeat jitter | **NOT MEASURED** |
| 41 wire-format assertions | EXECUTION-TESTED on host via `tool/host_shim` (CI) |

Note: VirtualBox timing is not hard real-time; report numbers as "QNX 8.0 guest in VM".

## Guest measurement (VirtualBox QNX 8.0 x86_64, isolated non-production VM)

Three runs produced by `tool/pg_guest_evidence.py`; guest clock, **unloaded**,
1000 Hz request, 10 s, 10 000 samples per variant. Binary hashes host == guest (`MATCH`) in all.

| Wake-up latency (ms) | run | p50 | p95 | p99 | p99.9 | max | mean |
|---|---|---:|---:|---:|---:|---:|---:|
| default scheduling | `PGEV_QNXG_20261206T010110Z_87d1ea` | 2.85 | 9.41 | 33.46 | 104.43 | 114.43 | 4.31 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.63 | 8.77 | 10.03 | 26.00 | 35.98 | 3.43 |
| default scheduling | `PGEV_QNXG_20261206T065547Z_3f6463` | 2.78 | 10.12 | 201.10 | 291.06 | 301.05 | 8.28 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.56 | 9.51 | 110.60 | 200.58 | 210.57 | 5.65 |
| default scheduling | `PGEV_QNXG_20261206T070318Z_72a3a3` | 2.75 | 12.05 | 67.07 | 118.06 | 128.05 | 5.34 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.74 | 9.03 | 10.94 | 27.82 | 33.53 | 3.54 |

How to read this, and how not to:

- These are **milliseconds on a general-purpose VM**, not microseconds. The mean wake-up latency
  is milliseconds even with `SCHED_FIFO`.
- The engineering targets in `config/pulseguard/rt_acceptance.json` (p99 <= 20 ms, max <= 40 ms,
  >= 1000 samples) are **numerically met by the FIFO variant in two of three runs** and **not met in
  `PGEV_QNXG_20261206T065547Z_3f6463`**. None of these is a hard-real-time guarantee or acceptance
  on a real-time target; a VM can be preempted by its host at any time. The spread between runs is
  the clearest evidence that no bound can be claimed here.
- `PRT_RT=1` improves p99 and max in every run (33.5 -> 10.0, 201.1 -> 110.6, 67.1 -> 10.9 ms),
  showing that the scheduling request is honoured and helps. That is the only comparison this setup
  supports.
- Command-ACK latency and heartbeat jitter remain **NOT MEASURED**.
- No SIL, IEC 61508 or certification claim is made.

## MsgSend round trip (unloaded, guest clock)

2000 synchronous round trips per variant through `rt_bench -i 2000`:

| `MsgSend` round trip (µs) | run | mean | p99 | max |
|---|---|---:|---:|---:|
| default scheduling | `PGEV_QNXG_20261206T065547Z_3f6463` | 10.54 | 219.95 | 795.22 |
| `PRT_RT=1` (`SCHED_FIFO`) | same run | 5.09 | 128.78 | 560.53 |
| default scheduling | `PGEV_QNXG_20261206T070318Z_72a3a3` | 9.60 | 209.56 | 706.78 |
| `PRT_RT=1` (`SCHED_FIFO`) | same run | 5.92 | 124.05 | 577.08 |

Earlier runs without `-i` recorded `ipc_rtt_us n=0`; those are **not** measurements. The values above
are unloaded guest timings, not a latency bound for the loaded safety path.

