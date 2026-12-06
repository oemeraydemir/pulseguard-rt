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
| QNX `MsgSend` round trip | **MEASURED** in `PGEV_QNXG_20261206T140742Z_d81142`: 2000 round trips per variant, guest clock, unloaded — see "MsgSend round trip" below |
| Command-ACK latency, heartbeat jitter | **NOT MEASURED** |
| 41 wire-format assertions | EXECUTION-TESTED on host via `tool/host_shim` (CI) |

Note: VirtualBox timing is not hard real-time; report numbers as "QNX 8.0 guest in VM".

## Guest measurement (VirtualBox QNX 8.0 x86_64, isolated non-production VM)

Six runs produced by `tool/pg_guest_evidence.py`; guest clock, **unloaded**,
1000 Hz request, 10 s, 10 000 samples per variant. Binary hashes host == guest (`MATCH`) in all.

| Wake-up latency (ms) | run | p50 | p95 | p99 | p99.9 | max | mean |
|---|---|---:|---:|---:|---:|---:|---:|
| default scheduling | `PGEV_QNXG_20261206T010110Z_87d1ea` | 2.85 | 9.41 | 33.46 | 104.43 | 114.43 | 4.31 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.63 | 8.77 | 10.03 | 26.00 | 35.98 | 3.43 |
| default scheduling | `PGEV_QNXG_20261206T065547Z_3f6463` | 2.78 | 10.12 | 201.10 | 291.06 | 301.05 | 8.28 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.56 | 9.51 | 110.60 | 200.58 | 210.57 | 5.65 |
| default scheduling | `PGEV_QNXG_20261206T070318Z_72a3a3` | 2.75 | 12.05 | 67.07 | 118.06 | 128.05 | 5.34 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.74 | 9.03 | 10.94 | 27.82 | 33.53 | 3.54 |
| default scheduling | `PGEV_QNXG_20261206T140742Z_d81142` | 3.33 | 28.76 | 227.67 | 317.63 | 327.62 | 10.25 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.83 | 9.62 | 52.80 | 91.04 | 101.03 | 4.61 |
| default scheduling | `PGEV_QNXG_20261206T142950Z_dfd20f` | 3.29 | 10.31 | 37.68 | 53.14 | 61.08 | 4.84 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.77 | 9.66 | 129.48 | 219.45 | 229.44 | 6.57 |
| default scheduling | `PGEV_QNXG_20261206T144447Z_acd59f` | 3.13 | 12.18 | 107.89 | 197.84 | 207.83 | 6.45 |
| `PRT_RT=1` (`SCHED_FIFO`, read-back true) | same run | 2.67 | 8.68 | 9.94 | 20.96 | 30.95 | 3.41 |

How to read this, and how not to:

- These are **milliseconds on a general-purpose VM**, not microseconds. The mean wake-up latency
  is milliseconds even with `SCHED_FIFO`.
- The engineering targets in `config/pulseguard/rt_acceptance.json` (p99 <= 20 ms, max <= 40 ms,
  >= 1000 samples) are **numerically met by the FIFO variant in two of five runs**
  (`87d1ea`, `72a3a3`, `acd59f`) and **not met in `3f6463`, `d81142` and `dfd20f`**. The target is
  **not met by default scheduling in any run.** None of this is a hard-real-time guarantee or an acceptance on a
  real-time target; a VM can be preempted by its host at any time. The spread between runs is the
  clearest evidence that no bound can be claimed here.
- `PRT_RT=1` improves p99 and max in **five of six runs** (33.5 -> 10.0, 201.1 -> 110.6,
  67.1 -> 10.9, 227.7 -> 52.8, 107.9 -> 9.9 ms) but **made p99 and max worse in `dfd20f`**
  (37.7 -> 129.5 ms p99, 61.1 -> 229.4 ms max). That run is reported, not dropped. The honest summary is that asking for
  `SCHED_FIFO` is accepted by the kernel and usually helps, but on a general-purpose VM it cannot be
  relied on to help: the host scheduler remains in charge. This is why the repo claims no bound.
- Three runs meet the p99 target under FIFO (`87d1ea`, `72a3a3`, `acd59f`) and three do not
  (`3f6463`, `d81142`, `dfd20f`), which is exactly why a single run proves nothing. Any single run can look like success;
  only the set is meaningful, so the set is what is published.
- No run was discarded. The inconvenient ones (`3f6463`, `d81142`, `dfd20f`) are part of the table
  because dropping them is how a timing claim turns into a lie.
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
| default scheduling | `PGEV_QNXG_20261206T140742Z_d81142` | 6.23 | 119.60 | 750.00 |
| `PRT_RT=1` (`SCHED_FIFO`) | same run | 4.03 | 87.71 | 410.56 |
| default scheduling | `PGEV_QNXG_20261206T142950Z_dfd20f` | 6.03 | 113.91 | 898.83 |
| `PRT_RT=1` (`SCHED_FIFO`) | same run | 5.20 | 105.42 | 396.85 |
| default scheduling | `PGEV_QNXG_20261206T144447Z_acd59f` | 4.95 | 102.53 | 815.18 |
| `PRT_RT=1` (`SCHED_FIFO`) | same run | 4.52 | 96.53 | 293.16 |

The `MsgSend` figure is the most stable of the measured quantities: mean 4.03–10.54 µs across
all six runs and both scheduling variants, i.e. single-digit microseconds for a same-node synchronous
round trip. The tails (p99, max) move by an order of magnitude between runs and should be read as
VM scheduling noise, not as a property of the QNX message path.

Earlier runs without `-i` recorded `ipc_rtt_us n=0`; those are **not** measurements. The values above
are unloaded guest timings, not a latency bound for the loaded safety path.

