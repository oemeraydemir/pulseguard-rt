# QNX Implementation Completion — 2026-11-21 (finalize)

Status summary of the QNX-specific implementation work on PulseGuard RT in
`QNX-clean` (treated as source-of-truth). This is the
close-out for the "complete the QNX implementation" request.

---

## 1. Implemented (this phase)

| Capability | Where | Status | Qualification |
|---|---|---|---|
| Real-time hardening applied to ALL five processes | `src/prt_rt.h` opt-in, wired via `prt_rt_setup(...)` | `SOURCE-PRESENT` | in-source; opt-in (`PRT_RT=1`), fail-soft; not runtime read-back verified |
| Sensor-path FIFO/mlock default priority 38 | `src/sensor_sim.c` | `SOURCE-PRESENT` | in-source; not runtime verified |
| Watchdog FIFO/mlock default priority 56 | `src/rt_controller.c` | `SOURCE-PRESENT` | in-source; not runtime verified |
| Safety-authority FIFO/mlock default priority 54 | `src/safe_state_manager.c` | `SOURCE-PRESENT` | in-source; not runtime verified |
| (pre-existing) virtual_cell priority 40 | `src/virtual_cell.c` | `SOURCE-PRESENT` | pre-existing, unchanged |
| (pre-existing) telemetry_bridge priority 20 | `src/telemetry_bridge.c` | `SOURCE-PRESENT` | pre-existing, unchanged |
| QNX link dependency `-lsocket` for telemetry_bridge | build script + `src/telemetry_bridge.c` | `BUILD-VERIFIED` | link resolved during cross-build; not runtime |
| Coherent cross-build path, all five processes, both confirmed architectures | `tool/build_qnx_all.sh` | `BUILD-VERIFIED` | x86_64 + aarch64le ELF64 outputs produced |
| Host-side lifecycle → pgrt v2 collection adapter | `tool/pgrt/lifecycle_bundle.py` + `LOG_COLLECTION` / `COLLECTION_INCOMPLETE` (schema v2) | `SYNTHETIC-VERIFIED` | host-side; verifier-clean on synthetic fixtures; adapter/import timestamp contract; collection-record integrity checks; NOT runtime-verified |
| Guest-side lifecycle observations (structured JSONL) | `tool/guest_qnx_run_5proc.sh` + `src/prt_rt_clock.c` | `SOURCE-PRESENT` + `BUILD-VERIFIED` | helper cross-built (both arches); `RUNTIME-VERIFIED` NOT obtained (no authorized target) |
| QNX-native monotonic-clock helper | `src/prt_rt_clock.c` | `BUILD-VERIFIED` | both arches cross-built; NOT runtime-verified |

Prior phases already implemented and present in-tree: named-channel IPC
(`name_attach`/`name_open`), pulse-based messaging (`MsgSendPulse`,
`MsgReceive`, `_PULSE_CODE_*`), bounded `MsgReceive` via `TimerTimeout`, manager
state queries (`MsgSend`/`MsgReply` + `prt_state_query_t`), disconnect handling
(`ConnectDetach`/`_PULSE_CODE_COIDDEATH`), heartbeat session tracking
(`prt_hb_session.h`), SAFE_STOP/STOPPED + resume/ack semantics (cell CMD/ACK
pack/unpack), manager restart/re-sync (reconcile), and the pgrt v2 evidence
pipeline (tiers, `QNX_KINDS`, ssh transport, verifier).

## 2. Changed files (this phase — by actual diff)

1. **`src/sensor_sim.c`** — added `#include "prt_rt.h"`; added
   `prt_rt_setup("sensor_sim", 38);` right after the unbuffered-stdout setup.
2. **`src/rt_controller.c`** — added `#include "prt_rt.h"`; added
   `prt_rt_setup("rt_controller", 56);` right after the unbuffered-stdout setup.
3. **`src/safe_state_manager.c`** — added `#include "prt_rt.h"`; added
   `prt_rt_setup("safe_state_manager", 54);` right after the unbuffered-stdout
   setup.
4. **`tool/build_qnx_all.sh`** (NEW) — canonical build for all five processes on
   both confirmed architectures (`-Vgcc_ntox86_64`, `-Vgcc_ntoaarch64le`),
   `-lsocket` for telemetry_bridge, fresh unique stamp output dir, non-empty +
   ELF64 checks.
5. **`docs/BUILD_AND_TEST.md`** — §3/§5.1 updated: all five sources, confirmed
   variants, `-lsocket` requirement, RT-hardening note, and the `build_qnx_all.sh`
   invocation.
6. **`src/prt_rt_clock.c`** (NEW) — minimal QNX-native monotonic-clock helper:
   `clock_gettime(CLOCK_MONOTONIC, ...)`, prints `OK <mono_ns>` or
   `ERROR <msg>`; exit 0 on success, non-zero on failure. Cross-compiled for both
   confirmed architectures (build-verified), not runtime-verified.
7. **`tool/guest_qnx_run_5proc.sh`** (modified) — emits structured guest lifecycle
   JSONL (`lifecycle.observations.jsonl`) at actual observation points (launch
   spawn, liveness, SIGTERM, force-slain, final presence) with target monotonic
   timestamps from the clock helper, clock domain "target", observer provenance
   `harness:guest_qnx_run_5proc`, and a per-run session id. Nil on helper failure;
   never emits success before a result is known; never emits a PID when absent;
   preserves existing plain-text logs.
8. **`tool/qnx_deploy_run.sh`** (modified) — deploys the clock helper alongside the
   five binaries + guest runner (when built); pulls back `lifecycle.observations.jsonl`;
   records its facts in `collection.json`.
9. **`tool/pgrt/lifecycle_bundle.py`** (modified) — adapter/import timestamp
   contract (host monotonic is captured when the adapter runs — at import time,
   after collection — and is reused for the event; it is NOT collection-time
   evidence, because the deploy wrapper records host wall-clock UTC at collection
   but no monotonic there. Host monotonic and host wall-clock UTC are kept
   separate; the payload carries `host_import_wall_utc`); reads and verifies the
   recorded `collection.json` against actual disk state (existence, regular file,
   SHA-256 from actual bytes, byte size, line count), detects
   missing/unreadable/malformed/mismatch and represents it honestly (integrity
   MATCH/MISMATCH; `COLLECTION_INCOMPLETE` + `NOTE` on malformed metadata);
   preserves raw logs byte-for-byte.

The RT hardening additions preserve the documented `prt_rt.h` contract: **opt-in**
(`PRT_RT=1`), **fail-soft** (if unset/refused, baseline scheduling; prints
`** DEGRADED **` when a requested feature is not active), and **silent when
unset**. No wire protocol or safety decision is changed. The `prt_rt_setup`
call applies to the calling (main) thread; for `rt_controller` this is the
watchdog thread, which is the thread whose priority matters.

## 3. Build commands and outcomes (HISTORICAL — verified in an earlier pass, NOT rerun in this documentation task)

Environment: `QNX_BASE` set from the installed SDK (SDP 8.0.0), source via
`qnxsdp-env.sh`. Variants confirmed from SDK with `qcc -V`:
`12.2.0,gcc_ntox86_64` (default) and `12.2.0,gcc_ntoaarch64le`.

Command: `bash tool/build_qnx_all.sh`

Outcome (fresh run):

| Target | Binary | Result |
|---|---|---|
| x86_64 | sensor_sim / rt_controller / safe_state_manager / virtual_cell / telemetry_bridge | all **OK**, ELF64 |
| aarch64le | sensor_sim / rt_controller / safe_state_manager / virtual_cell / telemetry_bridge | all **OK**, ELF64 |

Output dirs (unique stamps):
- `build/qnx-cross/x86_64/<stamp>/` — 5 ELF64 binaries
- `build/qnx-cross/aarch64le/<stamp>/` — 5 ELF64 binaries

Verified build stamps: `20261121T1846` and, more recently, `20261121T185345`
(see `docs/QNX_INTEGRATION_FINALIZE_20261121.md` for the latest build record and
hash manifest). Build acceptance: a successful compile/link establishes **build
readiness only** — not runtime behavior, timing, QNX guest execution, or physical
safety.

## 4. Remaining external dependencies (outside this work)

- **Authorized QNX runtime target** (`authorized_isolated=true`) for actual guest
  execution, real-time measurement, and evidence capture. Not present in this
  environment; runtime verification and timing (e.g. `PRT_RT=1 tool/rt_bench`)
  are therefore **NOT RUN / BLOCKED**.
- A supported QNX guest with SSH reachability for pgrt's `SshTransport`
  (currently configured for `qnx-qemu`, authorized_isolated=false).
- Real hardware / modified BSP for any physical safety claim (virtual-cell model
  only; no physical safety is claimed).

## 5. Status statement

- **Implemented (source):** all five processes RT-hardened (opt-in); coherent
  two-arch build path; `-lsocket` resolved; host-side lifecycle→pgrt v2
  collection adapter (`tool/pgrt/lifecycle_bundle.py` + `LOG_COLLECTION` /
  `COLLECTION_INCOMPLETE` schema types) — verified verifier-clean on synthetic
  fixtures; the guest clock helper (`src/prt_rt_clock.c`) and guest structured
  observation emission are source-present and the helper is cross-build-verified.
  See the finalize doc §10/§11 for the source-backed rationale, statuses, and
  the remaining guest-side clock limitation.
- **Build-ready / BUILD-VERIFIED:** the five processes build via
  `tool/build_qnx_all.sh`; the clock helper (`src/prt_rt_clock.c`) is
  cross-built separately for x86_64 and aarch64le (ELF64), verified via a
  focused qcc cross-build (recorded in the finalize doc §4). None are
  runtime-verified.
- **SYNTHETIC-VERIFIED:** the host-side adapter passed the synthetic fixture
  (`build/fixtures/validate_lifecycle_synthetic.py`, labelled `SYNTHETIC TEST
  DATA`). This is bundle-integrity verification of synthetic data, NOT a QNX
  runtime run.
- **Runtime-verified (2026-11-21 implementation deliverables):** NONE. The five
  RT-hardened processes and the clock helper were not executed on QNX; no tests
  ran for them; `authorized_isolated=true` was not set (requires explicit
  confirmation). QNX runtime for these deliverables remains `BLOCKED / NOT RUN`.
  This does not erase earlier historical Stage A evidence: the Sprint-0
  feasibility probes (G1–G4, 2026-11-15) were executed on a live QNX 8.0.0
  guest — QNX process/IPC runtime ran for real, while virtual-cell
  motion/ACK/zero-motion verification remained simulated (see
  `docs/SPRINT0_QNX_FEASIBILITY.md`).
- **Not measured / NOT MEASURED:** scheduling/timing, mlock/FIFO read-back on a
  real QNX guest, SAFE_STOP/STOPPED/ack timing, heartbeat/communication-loss
  latency, manager restart/re-sync timing, QNX latency/jitter, evidence capture
  on target.
- **Guest JSONL → pgrt schema events:** NOT IMPLEMENTED (raw artifact, no import
  contract in source).

**Probe/tier semantics (source-level):** the `QNX_TARGET` tier is NOT
established by persisting a probe file. In `tool/pgrt/lifecycle_bundle.py`, the
tier becomes `QNX_TARGET` only if a **caller-supplied** `probe` dict is passed
whose `uname` string contains `QNX`; that dict is then written to
`target/probe.json`. The verifier (`tool/pgrt/evidence.py` `_collect`) confirms
the tier only by checking that `target/probe.json` exists, is a dict, has
`tier == QNX_TARGET`, and has `uname` containing `QNX` — it does not
independently bind the probe to the run. The live `probe()` in
`tool/pgrt/targets.py` (which runs `uname -s` and `uname -a` on an authorized
target) is a separate path and is not invoked by the adapter. Whether the
supplied probe belongs to the same target/run/session being represented is
**NOT verified by source** (`UNVERIFIED`): the adapter trusts the supplied probe,
and neither the adapter nor the verifier ties it to that run/session. Persistence
alone therefore proves neither QNX identity nor session matching. The synthetic
fixture's `QNX_TARGET` case uses a synthetic probe dict and is
bundle-integrity verification of synthetic data — it is NOT real QNX identity
verification. If the probe is absent or fails these checks, the tier stays
`BLOCKED`.

No historical evidence was modified; no `PACKAGE_SHA256.txt` regeneration; no
git clean/reset/commit/push.
