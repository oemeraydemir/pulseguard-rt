# QNX Integration Finalize — 2026-11-21

Final delivery record for the "complete and integrate the QNX implementation" pass,  
performed in the task workspace `QNX-clean`. This is a  
report of **actual source/configuration changes**, not a plan.

---

## 0. Starting state (independently verified)

- Working directory: `QNX-clean`. **Not a Git repo**  
  (no `.git`). No branch/HEAD/status exist; baseline recorded by hashes below.
- QNX SDK: `$QNX_BASE` present; `qcc -V` (from the SDK itself)  
  confirms variants `12.2.0,gcc_ntox86_64` (default) and  
  `12.2.0,gcc_ntoaarch64le`.
- VirtualBox 7.2.22 present; one registered VM **`noname`**, state **saved**  
  (not running), guest OS type "Other/Unknown (64-bit)", host-only NIC, no USB  
  passthrough, no shared folders. This does **not** verify QNX 8.0.
- `config/pulseguard/targets.json`: `qnx-qemu` has `authorized_isolated:false`.
- pgrt v2 package present (`tool/pgrt/`), runner/verifier/schema/transport  
  functional; Godot Evidence Explorer consumes schema-v2 bundles  
  (`godot/evidence/evidence_reader.gd` normalize_v2, `evidence_index.gd`).

## 1. Concrete gaps found and how addressed

| # | Gap                                                                                                                                                                                                              | Address                                                                                                                                                                                                                                                                                                                                 |
| - | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1 | No software-only lifecycle orchestration for all **five** processes (existing guest runner only covered three Sprint-1 processes; `virtual_cell` and `telemetry_bridge` were never started/stopped by a harness) | Added `tool/guest_qnx_run_5proc.sh` (guest, POSIX sh): starts all five in dependency order (safe_state_manager → virtual_cell → rt_controller → sensor_sim → telemetry_bridge), runs a fixed integer duration, stops via SIGTERM then `slay`. Explicitly **not** a supervisor: no retries, no auto-recovery, no safe-state enforcement. |
| 2 | No reproducible host-side deploy+run path that reuses the existing connection config                                                                                                                             | Added `tool/qnx_deploy_run.sh` (host): reads the `qnx-qemu` connection from `targets.json` (no hard-coded credentials), deploys only the five binaries + runner, runs the guest lifecycle via SSH, pulls raw logs into a unique local results dir. Refuses to connect (exit 42) unless `authorized_isolated=true`.                      |
| 3 | Stale/unverifiable VM documentation plus private connection details in distributable docs                                                                                                                        | Corrected `docs/BUILD_AND_TEST.md` §2 to distinguish **configured/reported** from **verified in the earlier 2026-11-21 pass**; removed the literal host IP and SSH key path from the doc (they live only in `targets.json`); documented the VM saved-state and the BLOCKED runtime status.                                       |
| 4 | Build script not robust to the restricted-filesystem "fresh dir invisible to native linker" quirk                                                                                                                | Hardened `tool/build_qnx_all.sh` with a corrective retry (re-create + verify output dir once) matching the pattern already used by `codelab/scripts/build.sh`. Verified end-to-end.                                                                                                                                                     |

No wire-protocol fields, message layouts, priorities, timeouts, heartbeat periods,  
or restart policies were invented or changed. The event semantics already present  
in source were verified: `ZERO_MOTION_VERIFIED`/`SAFE_STOPPED` are emitted only  
when the model is actually STOPPED with motion disabled (simulated);  
`RESUME_RECEIVED` is receipt-only; the manager never auto-clears a fault; ACK must  
match the pending request seq; timeout is never an ACK; telemetry_bridge flags  
stale on query failure and never reuses a previous cell value as current.

## 2. Files changed (with hashes)

The tables below are **HISTORICAL** hash records from earlier passes, retained
for provenance and NOT asserted as current in this documentation task. They
separate hashes from the earlier source/doc/status correction and the close-gaps
pass from those recorded in the final correction pass; every value reflects the
file state at the time of that earlier pass. Current digests are computed from
the saved files and reported only in the delivery report, never embedded here.

### Historical (earlier passes — retained for the record, NOT current)

| File                                             | Change                                                                           | SHA-256 (at that pass)                                             |
| ------------------------------------------------ | -------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| `tool/guest_qnx_run_5proc.sh`                    | NEW — five-process guest lifecycle harness                                       | `71fc8e9a34d2d826041ca3204d78ce2f9fd6dad286b4216201e58539495660c0` |
| `tool/qnx_deploy_run.sh`                         | NEW — host deploy+run wrapper (authorized-isolated gate)                         | `fbcf3ddcb621e8e6329d8c88ccac6ed86637b88435f64147dd55987354e5dc8a` |
| `tool/build_qnx_all.sh`                          | hardened retry (existing file, modified)                                         | `d6117215a855cd15abdce15a69f9e4e3924662153596e030a509b6110331beb8` |
| `docs/BUILD_AND_TEST.md`                         | §2 VM status corrected + private details removed; §5.7 lifecycle/deploy commands | `ee9dc6a401e9595a97f7261c602f08c8c24734ffc9b5390105384a2202cc7154` |
| `docs/QNX_IMPLEMENTATION_COMPLETION_20261121.md` | prior-pass completion doc (unchanged that pass)                                  | `d30d463a421995b51457c6ddcacd9eb8d97ed398e1734212e9a689affaa49a39` |
| `tool/guest_qnx_run_5proc.sh`                   | prior correction: PID-scoped cleanup, traps, liveness-only reporting             | `e85c58b637248b9cc7d4fe10bb583dc238322490cbb489d975d35869184135f9` |
| `tool/qnx_deploy_run.sh`                        | prior correction: ARCH mapping, fail-fast checks, completeness, gate preserved    | `3033a93f3f8159b913369659b13de0b7b79da5cc58b73af64ae8e993eaf36638` |

### Close-gaps pass (2026-11-21, HISTORICAL — guest helper + guest JSONL + adapter v1)

| File                                             | Change                                                                           | SHA-256 (at that pass)                                             |
| ------------------------------------------------ | -------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| `src/prt_rt_clock.c`                            | NEW — QNX-native monotonic-clock helper (`CLOCK_MONOTONIC`), `OK <mono_ns>`/`ERROR` | `28e92d7e41bf42c6e4802f4cfdc015dc995e2a8c30afe071c8c94e58794d10c9` |
| `tool/guest_qnx_run_5proc.sh`                   | guest-side structured lifecycle JSONL emission + clock-helper use                 | `88818eb7ba9625c647bfbb95578839de1b7ced3610bf4c64bd5e290be8bccea9` |
| `tool/qnx_deploy_run.sh`                        | deploy clock helper; pull guest JSONL; record it in `collection.json`             | `8e7a89c0b36c8fd6d7507b3562534a8f15db2120411d359af597ad0a9eef33cd` |

### Final correction pass (HISTORICAL — hashes recorded in an earlier pass, NOT current)

| File                                             | Change                                                                           | SHA-256 (at that pass)                                             |
| ------------------------------------------------ | -------------------------------------------------------------------------------- | ------------------------------------------------------------------ |
| `tool/pgrt/lifecycle_bundle.py`                 | timestamp contract corrected to adapter/import observation (host monotonic captured at adapter run time, not collection); payload key renamed `host_import_wall_utc`; probe persisted to `target/probe.json` when supplied (claim 9); integration-record integrity checks retained | `24a73673f43bafc539c3d1b9fb2a6e0bbc34ca523f3c09d2932d08561429e043` |
| `build/fixtures/validate_lifecycle_synthetic.py` | fixture updated to the rename key + corrected "adapter-time" wording + claim-9 tier/probe checks | `f2f990d8c46db5dbedd0c0bb54453cb3976795bc08258ace98e899189542ad12` |
| `docs/BUILD_AND_TEST.md`                         | timestamp wording corrected to adapter/import observation; §5.7 status aligned; §5.6 marked as recorded (not rerun); user-specific SDK/VM paths replaced with `$QNX_BASE` / `<VM_DISK_PATH>` | `3a4ff24558925e67f0413110a3d4f8fb48a036f68bd6fb43af9a0e00a26d4fb7` |
| `docs/QNX_IMPLEMENTATION_COMPLETION_20261121.md` | §1 table rebuilt as an exact 4-column Markdown table (Capability / Where / Status / Qualification); timestamp wording corrected; probe/tier note corrected to mark same-run/session association `UNVERIFIED`; user-specific SDK path replaced with `$QNX_BASE` | `78b3b35b5e5851136a3f5a7253999253b8914d40f6cc79fa4a6e97b52daefd03` |

(Source files `src/*.c` were already modified in the earlier RT-hardening pass —  
`prt_rt_setup` calls — and are unchanged except the new `src/prt_rt_clock.c` above.)

> Note: the hash of **this** document
> (`QNX_INTEGRATION_FINALIZE_20261121.md`) is intentionally **not** embedded
> above. Embedding a document's own digest in its body changes the bytes, so any
> embedded value would never equal the final digest of the file containing it.
> The external digest of this document is reported separately in the delivery
> summary, computed from the saved file. Every other row above is a historical
> SHA-256 of its referenced file as recorded at the time of that earlier pass;
> no row above is asserted to be the current digest.

**Probe/tier semantics (source-level):** the `QNX_TARGET` tier is NOT
established by persisting a probe file (see the claim-9 row above). In
`tool/pgrt/lifecycle_bundle.py`, the tier becomes `QNX_TARGET` only if a
**caller-supplied** `probe` dict is passed whose `uname` string contains
`QNX`; that dict is then written to `target/probe.json`. The verifier
(`tool/pgrt/evidence.py` `_collect`) confirms the tier only by checking that
`target/probe.json` exists, is a dict, has `tier == QNX_TARGET`, and has
`uname` containing `QNX` — it does not independently bind the probe to the run.
The live `probe()` in `tool/pgrt/targets.py` (which runs `uname -s` and
`uname -a` on an authorized target) is a separate path and is not invoked by the
adapter. Whether the supplied probe belongs to the same target/run/session
being represented is **NOT verified by source** (`UNVERIFIED`): the adapter
trusts the supplied probe, and neither the adapter nor the verifier ties it to
that run/session. Persistence alone therefore proves neither QNX identity nor
session matching. The synthetic fixture's `QNX_TARGET` case uses a synthetic
probe dict and is bundle-integrity verification of synthetic data — not real
QNX identity verification. See
`docs/QNX_IMPLEMENTATION_COMPLETION_20261121.md` §5.

## 3. Build commands and outcomes per architecture (HISTORICAL cross-build)

This section records the earlier cross-build pass (not rerun in the final
correction pass). It is `BUILD-VERIFIED` for those binaries only; it does not
establish runtime behavior.

Environment: `QNX_BASE=$QNX_BASE`; source `qnxsdp-env.sh`; `qcc`  
12.2.0. Command:

```
STAMP=20261121T185345 bash tool/build_qnx_all.sh   # (stamp dir pre-created)
```

Additions; **new unique stamp `20261121T185345`**:

| Target    | Variant              | Binaries                                                                      | Result                            |
| --------- | -------------------- | ----------------------------------------------------------------------------- | --------------------------------- |
| x86_64    | `-Vgcc_ntox86_64`    | sensor_sim, rt_controller, safe_state_manager, virtual_cell, telemetry_bridge | all **OK**, ELF64, e_machine=0x3e |
| aarch64le | `-Vgcc_ntoaarch64le` | same                                                                          | all **OK**, ELF64, e_machine=0xb7 |

Flags: `-O2 -Wall -Wextra`; `-lsocket` for `telemetry_bridge` only.  
Output: `build/qnx-cross/{x86_64,aarch64le}/20261121T185345/` (BUILD_LOG.txt per  
dir). Hashes: `build/qnx-cross/SHA256_20261121T185345.txt` (10 binaries).

## 4. Focused tests / checks actually run

**Checks run in the earlier source/doc/status correction pass (2026-11-21)
— recorded for provenance; NOT rerun in the final documentation-repair pass:**

| Check | Command | Exit | Actual output |
| --- | --- | --- | --- |
| Python compile (changed pgrt) | `python -m py_compile pgrt/lifecycle_bundle.py pgrt/schema.py pgrt/events.py pgrt/evidence.py` | 0 | `PY_COMPILE_OK` |
| Python import (changed pgrt) | `python -c "import pgrt.lifecycle_bundle, pgrt.schema, pgrt.events, pgrt.evidence"` | 0 | `IMPORT_OK` |
| Lifecycle adapter synthetic | `python build/fixtures/validate_lifecycle_synthetic.py` | 0 | `ALL SYNTHETIC FIXTURE CHECKS PASSED` (incl. claim-9 probe/tier checks) |
| Markdown fence/table/content | fence-count + table-column + empty-fence + code-block-content scan | 0 | fences even; no empty fences; all tables column-consistent |

**Checks from earlier passes (recorded for completeness; NOT rerun in the current documentation task):**

| Check | Command | Exit | Log |
| --- | --- | --- | --- |
| pgrt verifier/config suite | `python tool/test_pgrt.py` | 0 | `test_runs/20261121T1853_focused_verify.log` (39 ran; 11 pass; 28 skipped BLOCKED no-gcc) |
| qnx-qemu tier probe | `python -c "... probe('qnx-qemu', ...)"` | 0 | `tier=BLOCKED`, reason `authorized_isolated=false`, no connect |
| Deploy gate | `bash tool/qnx_deploy_run.sh` | 42 | console; BLOCKED message, no network I/O |
| RFC syntax (deploy + guest) | `bash -n tool/qnx_deploy_run.sh tool/guest_qnx_run_5proc.sh` | 0 | console |
| Clock helper cross-build | `qcc … -Vgcc_ntox86_64/-Vgcc_ntoaarch64le -o …/prt_rt_clock src/prt_rt_clock.c` | 0 | `build/qnx-cross/{x86_64,aarch64le}/20261121T1955/prt_rt_clock`, ELF64 both arches |

**Documentation-repair pass (HISTORICAL, 2026-11-21 — earlier pass, not the current documentation task):** documentation-only structural checks — Markdown fence balance and empty-fence scan, table column-consistency, user-specific Windows path scan, stale timestamp-terminology scan, and cross-reference consistency across the three docs. None of the commands in the tables above was executed in that pass; no QNX target/VM boot/connect, no binary deploy, no guest process execution, no new cross-build, no broad pgrt suite rerun. Historical PASS results above are not reused as current-task checks.

## 5. VM/target state and evidence used

- VirtualBox **7.2.22** (`VBoxManage --version`).
- `VBoxManage list vms` → `"noname"` registered; `list runningvms` → empty.
- `VBoxManage showvminfo noname` → state **saved** (since 2026-11-18); Guest OS  
  "Other/Unknown (64-bit)"; memory 2048 MB; NIC1 Host-only (virtio, cable  
  connected); USB filters none;   shared folders none; disk  
  `<VM_DISK_PATH>`.
- Evidence basis: read-only VirtualBox introspection. No guest boot, no SSH, no  
  binary execution. QNX 8.0 not verified on the target.

## 6. Runtime evidence (if any) or exact blocker

**No QNX runtime evidence obtained for the 2026-11-21 integration deliverables.**  
Exact blocker: the only configured QNX target (`qnx-qemu`) has  
`authorized_isolated:false`, and the VM is saved with an unverified guest OS.  
Both the pgrt `probe` and the new `qnx_deploy_run.sh` gate refuse to connect.  
Runtime execution/verification of these deliverables is **BLOCKED / NOT RUN**.  
(Earlier Sprint-0 stage-A feasibility probes — G1–G4, 2026-11-15 — were executed  
on a live QNX 8.0.0 guest; that is separate historical evidence, not a run of  
these five deliverables.)

## 7. Remaining decisions/dependencies (not yet implemented/verified)

- **Runtime on QNX** — requires an authorized, isolated QNX 8.0 target with  
  confirmed `uname`; then run the existing software-only pgrt QNX scenarios  
  (no physical I/O). Until then: not verified, timings `NOT MEASURED`.
- **Evidence-integrated (runner-native path A)** — `SOURCE-PATH PRESENT`, but  
  not exercised end-to-end because no authorized target ran. The runner's QNX  
  scenario variant execution is the step that would produce a genuine v2 bundle.
- **Lifecycle→bundle integration (path B)** — `PARTIAL`. The host-side adapter is  
  implemented (`tool/pgrt/lifecycle_bundle.py` + `LOG_COLLECTION`/  
  `COLLECTION_INCOMPLETE` schema types; verifier-clean on synthetic fixtures;  
  adapter/import timestamp contract — see §10; collection-record integrity checks  
  against `collection.json`). The guest-side observation helper is now implemented  
  and cross-build-verified (`src/prt_rt_clock.c` + structured  
  `lifecycle.observations.jsonl` from `tool/guest_qnx_run_5proc.sh`), but the  
  guest-side observations remain a raw, separate structured artifact — they are  
  not converted into pgrt schema events (their timestamp source is a cross-built  
  helper, not a runtime-verified QNX clock; and the host-side adapter has no  
  contract to import them). Still open: (a) a real authorized/verified QNX run to  
  produce actual logs (and run the guest helper) to convert, and (b) an authorized  
  runtime to verify the clock helper's output before any target timestamp could  
  ever be claimed as verified. Authorized target execution is therefore not the  
  only missing integration dependency.
- **`PRT_RT` FIFO/mlock read-back** on a real guest (scheduling/timing) is  
  `NOT MEASURED`.
- Physical actuator safety: not claimed; `virtual_cell` is a model.

## 8. Final working-tree state

- Workspace `QNX-clean` is unchanged in provenance (no commits/pushes; no  
  `git clean`/reset/checkout/stash/delete/move/rename; `PACKAGE_SHA256.txt`  
  untouched; historical evidence untouched; no overlay applied).
- New artifacts: build outputs in `build/qnx-cross/.../20261121T185345/`,  
  hash manifest `build/qnx-cross/SHA256_20261121T185345.txt`, build log  
  `test_runs/20261121T1853_focused_verify.log`.
- Statuses: **Implemented** (lifecycle + deploy + doc corrections, plus prior RT  
  hardening, the host-side lifecycle→bundle adapter, the guest clock helper, and  
  guest-side structured observation emission) · **Build-ready** (both  
  confirmed architectures, verified — including the new clock helper) ·  
  **Runtime-verified** NONE / `NOT RUN` /  
  `BLOCKED` · **Evidence-integrated** runner-native path `SOURCE-PATH PRESENT`  
  but `END-TO-END NOT VERIFIED`; five-process lifecycle→bundle integration  
  **PARTIAL** — host-side `LOG_COLLECTION`/`COLLECTION_INCOMPLETE` events +  
  `tool/pgrt/lifecycle_bundle.py` adapter implemented and verifier-clean, with  
  adapter/import timestamp contract and collection-integrity checks; guest-side process  
  observations (PID/liveness/termination) emitted as structured JSONL and  
  cross-build-supported, but NOT converted to schema events and NOT runtime-verified ·  
  **Not measured** (all QNX timing/jitter).


---

## 9. Source-backed system-boundary table (2026-11-21)

Classifications are based on the files actually present in this workspace. A  
document statement alone is not treated as implementation.

| System                          | Component                                                 | Classification                           | Source / evidence                                                                                                                                                                            |
| ------------------------------- | --------------------------------------------------------- | ---------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Four-arm cell**               | Godot visual representation                               | `IMPLEMENTED` (visual model)             | `godot/smart_cell.tscn`, `godot/scenes/*_cell_3d.tscn`, `godot/fixtures/` (host visual / fixture, not runtime motion)                                                                        |
|                                 | Host-side model (four-zone sorting)                       | `IMPLEMENTED` (host model)               | `src/sorting_pipeline.h`, `src/sorting_sensor_adapter.h`, scenario `config/pulseguard/scenarios/four_zone_sorting.json`, target `host-model`                                                 |
|                                 | QNX process implementation                                | `IMPLEMENTED` (build-ready only)         | `src/virtual_cell.c` (QNX process, `prt_cell` channel) — cross-compiled, not runtime-run                                                                                                     |
|                                 | PLC model / adapter (C)                                   | `IMPLEMENTED` (model/shim)               | `src/plc_model.h`, `src/cell_pipeline_plc.h`, `src/cell_plc.h`, `src/sorting_plc.h`, `src/cell_sorting_plc.h`                                                                                |
|                                 | Physical PLC / robot / AMR hardware                       | `NOT PRESENT`                            | no hardware driver, no verified hardware interface                                                                                                                                           |
| **PLC & physical control**      | Real PLC protocol/adapter/hardware                        | `NOT PRESENT`                            | only C model/shims above; no physical control path enabled                                                                                                                                   |
|                                 | Host tests / simulations                                  | `IMPLEMENTED`                            | `src/*plc*`, tool regressions (host-only); distinct from physical control                                                                                                                    |
| **QNX**                         | QNX-specific processes                                    | `IMPLEMENTED` (build-ready)              | `src/sensor_sim.c`, `src/rt_controller.c`, `src/safe_state_manager.c`, `src/virtual_cell.c`, `src/telemetry_bridge.c`; QNX IPC (`name_attach`/`name_open`/pulses)                            |
|                                 | Host-side tools                                           | `IMPLEMENTED`                            | `tool/pgrt/`, `tool/pulseguard.py`, `tool/build_qnx_all.sh`, `tool/qnx_deploy_run.sh`, `tool/guest_qnx_run_5proc.sh`                                                                         |
|                                 | Runtime execution on a QNX guest                          | `BLOCKED` / `NOT RUN`                    | no authorized, verified QNX 8.0 target; VM saved & unverified                                                                                                                                |
| **Godot Cockpit**               | Data sources                                              | observer + fixture/replay viewer         | `godot/evidence/evidence_index.gd`, `evidence_reader.gd` (read v2 bundles); `godot/bridge_client.gd` (optional live TCP)                                                                     |
|                                 | Control interface?                                        | No — observer/fixture viewer             | no control/actuation from Godot                                                                                                                                                              |
|                                 | Source-status labels (`LIVE`/`FIXTURE`/`STALE`/`UNKNOWN`) | `IMPLEMENTED`                            | `godot/evidence/evidence_reader.gd`, `evidence_index.gd`                                                                                                                                     |
| **IoT / telemetry**             | Transport / protocol / direction                          | `IMPLEMENTED` (source-configured)        | `src/telemetry_bridge.c`: TCP server (default port 7777) **configured** to bind to the discovered host-only subnet address (via `discover_hostonly_ip`), not `INADDR_ANY` unless `-a 0.0.0.0` is given; queries manager + cell via `prt_safe`/`prt_cell`; direction QNX → bridge → TCP clients |
|                                 | Configured vs. verified active binding                   | configured only; NOT a verified live endpoint | `configured` bind address/interface is not proof of an active runtime listener or a contacted endpoint; no listener was observed and no connection was made in this task. Source configuration ≠ verified active binding. |
| **Virtualization / Hypervisor** | VirtualBox                                                | present (7.2.22)                         | `VBoxManage --version`; VM `noname`                                                                                                                                                          |
|                                 | VM `noname`                                               | `NOT VERIFIED` (saved)                   | `VBoxManage showvminfo`: state **saved**; guest OS "Other/Unknown (64-bit)"; host-only NIC; no USB/shared folders                                                                            |
|                                 | QEMU                                                      | `NOT PRESENT` on PATH                    | no `qemu-system-*` found; `qnx-qemu` is a config/kind label, not a running QEMU                                                                                                              |
|                                 | QNX Hypervisor                                            | `NOT PRESENT`                            | no hypervisor implementation/config; `godot/hypervisor/hv_status.gd` is a Godot status view, not a hypervisor                                                                                |

Notes: the virtual-cell model is a **model**, not physical motion or physical  
safety verification. The four-cell visual is a Godot/fixture/host representation,  
not evidence of four real PLC-controlled arms.

## 10. Evidence-flow map (source-backed)

| Stage                                      | Status                                              | Source path (file/function)                                                                                                                             | Notes                                                                                                                                                                                                                                                                        |
| ------------------------------------------ | --------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1. Guest process logs are produced         | `SOURCE-PATH PRESENT`                               | `tool/guest_qnx_run_5proc.sh` writes `$RUN_DIR/<proc>.log`                                                                                              | plain-text logs; operational lifecycle only                                                                                                                                                                                                                                  |
| 2. Logs collected on host                  | `SOURCE-PATH PRESENT`                               | `tool/qnx_deploy_run.sh` → `scp` of each `<proc>.log` into `build/deploy/<ARCH>/<stamp>/<ts>/`                                                          | completeness reported (5/5)                                                                                                                                                                                                                                                  |
| 3. Logs converted to pgrt v2 bundle        | `PARTIAL` (host-side adapter)                       | `tool/pgrt/lifecycle_bundle.py` consumes the host collection dir and emits `LOG_COLLECTION`/`COLLECTION_INCOMPLETE` events (host clock); verifier-clean; adapter/import timestamp contract (host monotonic captured at adapter run time, not at collection); integrity checks vs `collection.json` | guest-side process facts (PID/liveness/termination) are emitted by the guest script as a **raw, separate** structured JSONL (`lifecycle.observations.jsonl`) and are NOT converted into pgrt schema events (no runtime-verified target clock; host adapter has no import contract). No genuine bundle until an authorized target run collects real logs. The runner's QNX **scenario variants** produce bundles via `_exec` (`events_jsonl`) + `_ingest` |
| 4. Bundle checked by verifier              | `SOURCE-PATH PRESENT` (for runner-produced bundles) | `tool/pgrt/evidence.py: verify_report`; `tool/pg_evidence_verify.py`                                                                                    | integrity/consistency only (`VERIFIED` ≠ scenario outcome)                                                                                                                                                                                                                   |
| 5. Godot Evidence Explorer displays bundle | `SOURCE-PATH PRESENT`                               | `godot/evidence/evidence_index.gd` (list/load), `evidence_reader.gd` (`normalize_v2`), `godot/evidence/evidence_explorer.gd`                            | reads schema-v2 `events/events.jsonl` + `summary.json`                                                                                                                                                                                                                       |

### Lifecycle→bundle integration: host-side implemented; guest-side not (source-backed)

The pgrt v2 ingestion contract requires structured, schema-conforming events.  
The five-process lifecycle `.log` files are plain human-readable text, and no  
source-defined mapping turns their lines into validated event types, so those  
logs are never converted directly. Instead, a small **host-side** adapter records  
only the observations the host genuinely makes when it reads the collected files  
(at adapter/import time).

**Implemented (this task):**

- `tool/pgrt/schema.py` — added two backward-compatible, observed lifecycle event  
  types: `LOG_COLLECTION` and `COLLECTION_INCOMPLETE` (both in `EVENT_TYPES` and  
  `OBSERVED_TYPES`, so they require an observer-source prefix and cannot be  
  claimed by the runner).
- `tool/pgrt/lifecycle_bundle.py` — adapter that consumes a host collection dir  
  (as produced by `tool/qnx_deploy_run.sh`) and emits `LOG_COLLECTION` events  
  (`collected`? lines, sha256, size, host wall-clock UTC) and  
  `COLLECTION_INCOMPLETE` when logs are missing; copies raw logs byte-for-byte  
  into `raw/`; builds a schema-v2 bundle via the existing  
  `evidence.new_run_dir`/`EventLog`/`write_manifest` machinery. Timestamp
  contract is **adapter/import observation**: the host monotonic timestamp is
  captured when the adapter runs (`now_ns()`), i.e. at import time after
  collection has completed, and passed to the emitter (reused, not minted
  separately). It is NOT collection-time evidence — the deploy wrapper records
  host wall-clock UTC at collection (`created_host_wall_utc`) but captures no
  monotonic at that moment, so the event's monotonic is honestly labeled an
  adapter-time observation (payload key `host_import_wall_utc`). No monotonic
  timestamp is ever fabricated for earlier observations. The adapter
  does **not** blindly trust `collection.json`: for every expected process it
  verifies actual disk facts (existence, regular file, SHA-256 from actual
  bytes, size, line count) and compares them to the recorded values, detecting
  missing/unreadable/malformed metadata and value mismatches (integrity
  `MATCH`/`MISMATCH`), representing inconsistency honestly via
  `COLLECTION_INCOMPLETE` (integrity) and `NOTE` events.
- `tool/qnx_deploy_run.sh` — writes a host-side `collection.json` observation  
  record (per-process collected/lines/sha256, host UTC, plus guest observation
  file facts) alongside the raw logs.
- Guest-side observations: `src/prt_rt_clock.c` is a minimal QNX-native helper
  (`clock_gettime(CLOCK_MONOTONIC, ...)`, output `OK <mono_ns>`/`ERROR`),
  cross-compiled for both confirmed architectures (build-verified, not
  runtime-verified). `tool/guest_qnx_run_5proc.sh` emits a separate structured
  `lifecycle.observations.jsonl` at each actual observation point (launch
  spawn, liveness, SIGTERM, force-slain, final presence) using target monotonic
  timestamps from the helper, clock domain "target", observer provenance
  `harness:guest_qnx_run_5proc`, and a session id. It never emits success before
  a result is known, never emits a PID when absent, never treats `kill -0` as
  readiness, never treats SIGTERM/forced termination as proof of exit/absence,
  and emits null timestamps on helper failure (no wall/host/invented value).
  These guest observations remain a raw artifact; they are not imported into the
  pgrt bundle (whose events are all host-clock).
- All pgrt bundle events are host-clock (`domain="host"`, observer prefix  
  `harness:lifecycle_bundle`); the bundle tier is `BLOCKED` unless a  
  caller-supplied probe whose `uname` contains `QNX` is provided (its association  
  with this run/session is `UNVERIFIED` — see §2). These events never imply  
  SAFE_STOP / STOPPED / ACK / heartbeat / zero motion / recovery / flow  
  resumption / latency.
- Focused checks: a synthetic fixture (`SYNTHETIC TEST DATA`, separate temp dir)  
  validating (1) only lifecycle event types (no safety/protocol), (2) all events
  host-clock with observer prefix, (3) adapter/import timestamp contract, (4) integrity
  MATCH on honest collections and MISMATCH on tampered metadata, (5) missing-log
  representation, (6) raw-log byte-for-byte preservation, and (7) verifier
  `VERIFIED` as integrity-only with grade `SYNTHETIC_TEST_DATA`; passed. The
  pgrt suite (`tool/test_pgrt.py`) ran with 39 tests, 0 failures (28 skipped:
  BLOCKED no host gcc).

**Not implemented (source-backed limitation):**

- Guest-origin process observations (launch PID, `kill -0` liveness, SIGTERM /  
  forced-termination results) are now emitted by the guest script as a **raw,
  separate** structured `lifecycle.observations.jsonl`, but they are NOT
  represented as pgrt schema events: `validate_event` requires an integer  
  `t_mono_ns`, and the only guest clock available is a *cross-built* (not
  runtime-verified) helper. Inventing or claiming a verified timestamp is
  forbidden, and the host-side adapter has no contract to import guest JSONL.
  Runtime verification of the clock helper on an authorized QNX guest remains
  open.
- No genuine bundle is produced in this task: there is no authorized/verified QNX  
  target, so `qnx_deploy_run.sh` refuses to connect (gate preserved) and no real  
  lifecycle logs exist to convert. The tier is honestly `BLOCKED`.
- The runner-native QNX scenario path (A) is unchanged and remains  
  `SOURCE-PATH PRESENT` but `RUNTIME-NOT-VERIFIED`.

**End-to-end:** `END-TO-END NOT VERIFIED` — no authorized QNX 8.0 target run  
produced a genuine bundle in this task; the host-side adapter is implemented and  
verifier-clean, but no real collection exists to convert. No synthetic/fake QNX  
bundle was created; host-model, fixture/replay, QNX-target, and blocked results  
remain distinct. Historical bundles are unmodified.

---

## 11. Project status by area (source-backed, 2026-11-21)

Classification dimensions: `SOURCE-PRESENT`, `BUILD-VERIFIED`,
`SYNTHETIC-VERIFIED`, `RUNTIME-VERIFIED`, `BLOCKED`, `NOT PRESENT`,
`UNVERIFIED`. Each claim cites the actual source/configuration path. A
document statement is not treated as implementation. Separate dims are listed
per row; a row may carry several.

| Area | State (dimension) | Source / config evidence | Missing capability / prerequisite to close |
|---|---|---|---|
| **QNX runtime** | `BUILD-VERIFIED` (cross-compiled, both confirmed arches) · `RUNTIME-VERIFIED` NOT obtained | `tool/build_qnx_all.sh`; `src/*.c` (sensor_sim, rt_controller, safe_state_manager, virtual_cell, telemetry_bridge) + `src/prt_rt_clock.c`; build outputs `build/qnx-cross/<arch>/<stamp>/` ELF64 | no authorized, verified QNX 8.0 target executed any binary; VM is saved & guest OS unverified; `authorized_isolated:false`. Prerequisite: owner-authorize an isolated QNX 8.0 target; confirm `uname -s`=QNX; then run. |
| QNX timing/jitter | `NOT MEASURED` | no target measurements exist | requires authorized target runtime measurement |
| **Lifecycle & evidence (host-side adapter)** | `SOURCE-PRESENT` · `SYNTHETIC-VERIFIED` | `tool/pgrt/lifecycle_bundle.py`; `tool/pgrt/schema.py` (`LOG_COLLECTION`/`COLLECTION_INCOMPLETE`); `tool/qnx_deploy_run.sh` writes `collection.json`; `build/fixtures/validate_lifecycle_synthetic.py` (synthetic) passed | a genuine QNX run to produce real logs; then the host adapter can convert them. No genuine bundle produced yet. |
| Guest JSONL observations | `SOURCE-PRESENT` (raw, separate artifact) · `RUNTIME-VERIFIED` NOT obtained | `src/prt_rt_clock.c` (build-verified); `tool/guest_qnx_run_5proc.sh` writes `lifecycle.observations.jsonl` | guest helper not run on an authorized QNX target; JSONL not imported into pgrt schema events (no import contract in source). |
| Guest JSONL → pgrt schema events | `NOT IMPLEMENTED` | no import code path exists (adapter copies JSONL raw to `raw/` only, does not parse it) | would require a defined import contract + runtime-verified target clock |
| Genuine QNX bundle | `BLOCKED / NOT RUN` | `tool/qnx_deploy_run.sh` gate (exit 42) when `authorized_isolated != true` | authorized target |
| **Four-arm cell** | Godot visual `SOURCE-PRESENT`; host sorting model `SOURCE-PRESENT` (`src/sorting_pipeline.h`, `src/sorting_sensor_adapter.h`, scenario `config/pulseguard/scenarios/four_zone_sorting.json`); QNX virtual-cell process `BUILD-VERIFIED` (`src/virtual_cell.c`); PLC model/shim `SOURCE-PRESENT` (`src/*plc*.h`); physical arms `NOT PRESENT` | `godot/smart_cell.tscn`, `godot/scenes/*_cell_3d.tscn`, `godot/fixtures/` | the visual/model is not four real PLC-controlled arms; physical motion/safety not implemented |
| **PLC & physical control** | `NOT PRESENT` (real PLC) · `SOURCE-PRESENT` (host shims/simulations) | `src/*plc*.h`, tool regressions (host-only) | no real PLC protocol/adapter/driver or hardware interface; no HIL. Prerequisite: define & implement a real PLC interface + hardware. |
| **IoT / telemetry** | `SOURCE-PRESENT` (address-configured) · active listener `UNVERIFIED` | `src/telemetry_bridge.c` (default port 7777, configured bind to discovered host-only subnet; not `INADDR_ANY` unless `-a`) | source configuration ≠ verified active binding/endpoint; no live telemetry observed in this task. Do not claim a live connection. |
| **Digital twin / Godot Cockpit** | `SOURCE-PRESENT` (reader/explorer) · observer only | `godot/evidence/evidence_reader.gd` (`parse_summary`/`normalize_v2`), `evidence_index.gd`, `evidence_explorer.gd`, `godot/bridge_client.gd` (optional live TCP) | reads schema-v2 bundles and fixtures/replays; no control/actuation. End-to-end live QNX rendering `NOT VERIFIED` (no real QNX bundle exists to render). Do not report fixture/replay as live QNX/PLC. |
| **Virtualization / Hypervisor** | VirtualBox `PRESENT` (host tool) · VM `noname` `UNVERIFIED` (saved, guest OS "Other/Unknown (64-bit)") · QEMU `NOT PRESENT` on PATH · QNX Hypervisor `NOT PRESENT` | `VBoxManage` introspection; `config/pulseguard/targets.json` (`qnx-qemu` kind label); `godot/hypervisor/hv_status.gd` (a status view, not a hypervisor) | no hypervisor implementation/config; the saved VirtualBox VM is NOT a verified QNX 8.0 guest and NOT a QNX Hypervisor. Separate project scope/dependency. |

