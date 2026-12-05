# BUILD_AND_TEST — PulseGuard RT environment, build & test

This document records the **actual** build/test environment and commands, plus the repository hygiene policy. It distinguishes what exists today from what is proposed for future phases.

> **Version note:** the documented/installed QNX is **8.0.0** (not 8.0.5). If a newer version is proposed later, it will be labeled `PROPOSED`; this document will not silently change the environment to 8.0.5.

---

## 1. Host environment (verified from the current environment)

- Host OS: **Windows 11**.
- Virtualization: **VirtualBox** hosting the QNX guest.
- QNX toolchain: **QNX SDP 8.0** installed at `$QNX_BASE` (`host/win64/x86_64`). PATH for `qcc` is set via `cygpath -u` in the host wrapper scripts (Git Bash).
- Build invoked through Git Bash / the host wrapper scripts; `qcc` = gcc 12.2.0 cross-compiler.

## 2. QNX target (configured/reported vs. verified in the earlier 2026-11-21 pass)

**Configured/reported** (from `config/pulseguard/targets.json`, target `qnx-qemu`):
a QNX guest under VirtualBox/QEMU, host-only network, deployment dir
`/data/home/root/`, SSH connection (host/user/key) defined in that file. The
pgrt `SshTransport` reads these values; they are **not** repeated here.

**Verified in the earlier 2026-11-21 pass (recorded; NOT rerun in this documentation task):**
- VirtualBox 7.2.22 is present; one VM **`noname`** is registered.
- VM state: **saved** (not running); guest OS type reported by VirtualBox as
  "Other/Unknown (64-bit)" — this does **not** verify QNX 8.0.
- NIC is Host-only (`VirtualBox Host-Only Ethernet Adapter`), virtio, cable
  connected; USB passthrough and shared folders: **none**.
- VM disk image: `<VM_DISK_PATH>` (host path, outside repo).

The QNX runtime execution of the five RT-hardened implementation processes is
**BLOCKED / NOT RUN**: the target is **not marked `authorized_isolated=true`** and
the current VM is **saved** with its guest OS reported as "Other/Unknown
(64-bit)" (identity not re-confirmed). Execution stays blocked until an
authorized, isolated QNX 8.0 target is available and its `uname` is confirmed.
The `qnx_deploy_run.sh` wrapper refuses to connect until `authorized_isolated`
is true. (Earlier Sprint-0 stage-A feasibility probes — G1–G4, 2026-11-15 —
were executed on a live QNX 8.0.0 `noname` guest and are separate, historical
evidence; see `docs/SPRINT0_QNX_FEASIBILITY.md` and `docs/EVIDENCE_G3_G4.md`.)

## 3. Compiler and known build requirements

- Compiler: `qcc` (cross-compile to QNX x86_64 ELF, interpreter `/usr/lib/ldqnx-64.so.2`).
- Compiler variants confirmed from the installed SDK via `qcc -V`: `12.2.0,gcc_ntox86_64` (default) and `12.2.0,gcc_ntoaarch64le`. Builds use `-Vgcc_ntox86_64` / `-Vgcc_ntoaarch64le` explicitly; they are not assumed.
- Flags used in the project: `qcc -O2 -Wall -Wextra` (some older build lines use `-O2 -Wall`).
- Sources: `src/sensor_sim.c`, `src/rt_controller.c`, `src/safe_state_manager.c`, `src/telemetry_bridge.c`, `src/virtual_cell.c`, shared headers `src/prt_proto.h`, `src/prt_hb_session.h`, `src/prt_rt.h`. Plus the guest monotonic-clock helper `src/prt_rt_clock.c` (small QNX C binary; `clock_gettime(CLOCK_MONOTONIC, ...)`, prints `OK <mono_ns>` or `ERROR <msg>`).
- `src/telemetry_bridge.c` uses `getifaddrs`/`freeifaddrs`/`inet_ntoa` and MUST link `-lsocket` on QNX (verified: without it the link fails with undefined `getifaddrs`/`__inet_ntoa`).
- Real-time hardening is opt-in via `src/prt_rt.h` (`PRT_RT=1`): `mlockall` + `SCHED_FIFO` at per-process default priorities (see `prt_rt.h`). All five processes now include it and call `prt_rt_setup(...)`.
- Binaries are built host-side and transferred to the guest via SCP.

## 4. Repository path

- This task uses the workspace `QNX-clean` as the source-of-truth. The workspace
  has **no Git metadata** (no `.git`), so there is no tracked/untracked
  distinction; file baselines are kept by SHA-256 (see the finalize doc §2).

## 5. Known build/test commands

> **Status of §5:** These commands reflect the repository contents on the date of documentation. They were **NOT executed** during the documentation pass. A command being present in this document is not evidence that it was executed. Files needed for §5.2 and §5.4 (`tool/run_test_state_machine.sh`, `tool/guest_test_state_machine.sh`, `tool/t_state_machine.c`) exist in the working tree, but this workspace has **no Git metadata**, so they are not captured by version control and must be preserved manually for reproducibility.

### 5.1 Build all five processes for both supported architectures (host)

The canonical, reproducible build is `tool/build_qnx_all.sh` (it verifies output
dirs, checks compiler status, and best-effort checks ELF64 magic):

```
bash tool/build_qnx_all.sh                 # x86_64 + aarch64le
ARCHS="x86_64" bash tool/build_qnx_all.sh  # one arch
```

Output: `build/qnx-cross/<arch>/<stamp>/<proc>` with a unique stamp per run
(`<proc>` ∈ sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge).

Equivalent explicit commands (x86_64; aarch64le uses `-Vgcc_ntoaarch64le`):
```
qcc -O2 -Wall -Wextra -Vgcc_ntox86_64 -o out/sensor_sim src/sensor_sim.c
qcc -O2 -Wall -Wextra -Vgcc_ntox86_64 -o out/rt_controller src/rt_controller.c
qcc -O2 -Wall -Wextra -Vgcc_ntox86_64 -o out/safe_state_manager src/safe_state_manager.c
qcc -O2 -Wall -Wextra -Vgcc_ntox86_64 -o out/virtual_cell src/virtual_cell.c
qcc -O2 -Wall -Wextra -Vgcc_ntox86_64 -lsocket -o out/telemetry_bridge src/telemetry_bridge.c
qcc -O2 -Wall -Wextra -Vgcc_ntox86_64 -o out/prt_rt_clock src/prt_rt_clock.c
```

The clock helper `src/prt_rt_clock.c` is **not** built by `build_qnx_all.sh`
(which compiles only the five protective processes above). It is cross-compiled
separately for both confirmed architectures into unique stamp dirs — recorded as
a distinct focused cross-build, not as an output of `build_qnx_all.sh` — and it
is **not** runtime-verified until executed on a real QNX guest. It is the source
of target monotonic timestamps for the guest lifecycle observations (§5.7).

### 5.2 Build test/ordering tools (host)
```
qcc -O2 -Wall -Wextra -o tool/t_state_machine tool/t_state_machine.c
qcc -O2 -Wall -Wextra -o tool/t_abs tool/t_abs.c
qcc -O2 -Wall -Wextra -o tool/t_loop tool/t_loop.c
qcc -O2 -Wall -Wextra -o probes/probe_timer probes/probe_timer.c
qcc -O2 -Wall -Wextra -o probes/probe_pulse probes/probe_pulse.c
qcc -O2 -Wall -Wextra -o probes/probe_msg probes/probe_msg.c
qcc -O2 -Wall -Wextra -o probes/probe_send_timeout probes/probe_send_timeout.c
```

### 5.3 Sprint 1 / 1.5 demo (host wrapper → deploys → runs on guest)
```
bash tool/run_sprint1_demo.sh
```
Guest-side runner: `tool/guest_run_sprint1_demo.sh` (hermetic cleanup before each scenario; runs S1/S2/S3).

### 5.4 State-machine ordering tests (cases 1–9)
```
bash tool/run_test_state_machine.sh
```
Guest-side runner: `tool/guest_test_state_machine.sh`. Verdict lines grepped from the manager log (`RESET ACCEPTED` / `RESET REJECTED` / `REJECTED: stale PROTECT` ...).

> **Verification of §5 (earlier documentation pass; NOT rerun in this documentation task):** §5.1–§5.4 are populated with actual commands (not empty, not placeholders), cross-checked against the repository at that time. Open consistency item: `tool/run_test_state_machine.sh`, `tool/guest_test_state_machine.sh`, and `tool/t_state_machine.c` exist in the working tree, but this workspace has **no Git metadata** (no `.git`), so there is no tracked/untracked distinction to rely on. These three files are not captured by any version control here and must be preserved manually before a fresh reconstruction can reproduce §5.2/§5.4.

### 5.5 Sprint 0 probes
See `docs/SPRINT0_QNX_FEASIBILITY.md` and `docs/EVIDENCE_G3_G4.md` for D1–D4/G1–G4 transcripts.

### 5.6 Four-zone model and Dispatch host regressions

The commands below are **recorded**, repo-relative procedures (all inputs exist in-tree). They were executed earlier with Visual Studio 2022 MSVC 14.44.35207 x64 from a Developer Command Prompt, using `/nologo /std:c11 /O2 /TC`; they are **not rerun** in this documentation pass. Keep executables and object files outside the repository:
```
cl /nologo /std:c11 /O2 /TC /Fo"%TEMP%\t_sorting_pipeline.obj" tool\t_sorting_pipeline.c /Fe"%TEMP%\t_sorting_pipeline.exe"
"%TEMP%\t_sorting_pipeline.exe"
cl /nologo /std:c11 /O2 /TC /Fo"%TEMP%\t_sorting_pipeline_detail.obj" tool\t_sorting_pipeline_detail.c /Fe"%TEMP%\t_sorting_pipeline_detail.exe"
"%TEMP%\t_sorting_pipeline_detail.exe"
cl /nologo /std:c11 /O2 /TC /I tool\host_shim /Fo"%TEMP%\t_cell_pipeline_plc.obj" tool\t_cell_pipeline_plc.c /Fe"%TEMP%\t_cell_pipeline_plc.exe"
"%TEMP%\t_cell_pipeline_plc.exe"
cl /nologo /std:c11 /O2 /TC /Fo"%TEMP%\trace_gen_pipeline.obj" tool\trace_gen_pipeline.c /Fe"%TEMP%\trace_gen_pipeline.exe"
"%TEMP%\trace_gen_pipeline.exe" > "%TEMP%\pipeline_fixture.generated.jsonl"
fc /b "%TEMP%\pipeline_fixture.generated.jsonl" godot\fixtures\pipeline_fixture.jsonl
python tool\check_pipeline_trace.py godot\fixtures\pipeline_fixture.jsonl
python tool\check_pipeline_fixture_struct.py godot\fixtures\pipeline_fixture.jsonl
```
The PLC host regression needs the repository's `tool\host_shim`; it does not run a QNX target or contact a PLC.

### 5.7 QNX process lifecycle and deploy (software-only, corrected 2026-11-21)

Two scripts provide the five-process startup/shutdown and deployment path,
reusing the existing `targets.json` connection (no hard-coded credentials). The
five-process **raw-log path (B)** is distinct from the **pgrt QNX scenario
evidence path (A)**; see `docs/QNX_INTEGRATION_FINALIZE_20261121.md` §10.

- `tool/guest_qnx_run_5proc.sh` — guest-side lifecycle harness. Starts all five
  processes in dependency order (safe_state_manager → virtual_cell →
  rt_controller → sensor_sim → telemetry_bridge), lets them run for a fixed
  integer duration, then stops them. Cleanup is **PID-scoped**: a normal
  SIGTERM to each PID, then force-`slay -f <pid>` by PID (QNX `slay` matches by
  process ID or name; `-f` forces on matches — see the installed SDP doc
  `.../neutrino.utilities/topic/s/slay.html`). It never kills by process name.
  An EXIT trap cleans up on abnormal exit and INT/TERM/HUP traps are one-shot
  (no recursion). Launch liveness is reported as "LAUNCHED — READINESS NOT
  CONFIRMED" via `kill -0`; launch, termination, and cleanup are **not** claimed
  as readiness or as a safe state (no SAFE_STOP / STOPPED / zero-motion claims).
  It is a lifecycle harness, not a supervisor: no retries, no auto-recovery, no
  safe-state enforcement, and it does not bundle evidence. It also appends
  structured, separately-named observations to
  `$RUN_DIR/lifecycle.observations.jsonl` at each actual observation point
  (launch spawn, liveness, SIGTERM, force-slain, final presence) using the
  guest clock helper `prt_rt_clock` for target monotonic timestamps; these are
  lifecycle facts only and never imply readiness, safety, or protocol events.
- `tool/qnx_deploy_run.sh` — host wrapper. `ARCH` selects the matching binary
  dir (`build/qnx-cross/<ARCH>`), it fails fast if any of the five binaries is
  missing, deploys the five binaries + guest runner + the clock helper (when
  present in the build dir), runs the guest script via SSH, and pulls the raw
  logs and the guest `lifecycle.observations.jsonl` into a unique results
  directory, reporting log collection as complete/partial/missing. It
  **refuses to connect** (exit 42) unless `authorized_isolated=true`. A non-zero
  guest exit or incomplete log collection is reported as incomplete, never as a
  successful run. In addition, the wrapper writes a host-side `collection.json`
  observation record (per-process collected/lines/sha256, host UTC, plus the
  guest observation file facts). `tool/pgrt/lifecycle_bundle.py` converts such a
  collection directory into a schema-v2 bundle with `LOG_COLLECTION` /
  `COLLECTION_INCOMPLETE` events (host clock; tier `BLOCKED` without a verified
  QNX target). These events are host-side observations only and never imply
  readiness or safety.
  **Timestamp contract (adapter/import observation):** the host monotonic
  timestamp on these events is captured when the adapter runs (`now_ns()`), i.e.
  at import time after collection has completed — it is NOT collection-time
  evidence, because the deploy wrapper records host wall-clock UTC at collection
  (`created_host_wall_utc`) but no monotonic at that moment. Host monotonic and
  host wall-clock UTC are kept separate (the event payload carries
  `host_import_wall_utc`); they are never compared with target clocks or used to
  compute cross-domain latency. No historical timestamp is fabricated. The
  adapter recomputes SHA-256 / byte size / line count from the actual files and
  compares them with `collection.json` (missing/unreadable/malformed/mismatch
  are kept distinguishable), and raw logs are copied byte-for-byte into `raw/`.

```
bash tool/qnx_deploy_run.sh [BUILD_DIR] [DURATION]   # ARCH=x86_64 (default)
ARCH=aarch64le bash tool/qnx_deploy_run.sh
```

With the current config (`authorized_isolated=false`) this exits 42 / BLOCKED
without connecting.

## 6. QNX guest execution requirements

- Run as root on `/data/home/root/` after SCP + `chmod +x`.
- Processes use unbuffered stdout (`setvbuf(stdout, NULL, _IONBF, 0)`) so logs survive `slay`/kill.
- Use integer-only sleeps in shell scripts (QNX shell decimal `sleep 0.3` is not reliable).
- Use monotonic clocks (`CLOCK_MONOTONIC`) and absolute periodic loops.
- Cleanup is **PID-scoped**: normal `kill -TERM <pid>` (per recorded PID), then force-`slay -f <pid>` by PID — never by process name (see §5.7). Verify `/dev/name/local/` is empty between scenarios.

## 7. Host-side Godot test

- The read-only Dispatch fixture contract can be checked without a display:
  ```
  & '<path-to-godot-console.exe>' --headless --path godot --script res://tests/headless_dispatch_contract_test.gd --quit-after 600
  ```
- This validates fixture/Dispatch behavior only; it is not a QNX or physical-device test.

## 8. Godot host project

- The Godot project exists under `godot/` and is a host application, not a QNX process.
- The offline pipeline-3 fixture is explicitly marked `FIXTURE`; package inspection evidence is `SIMULATED`.
- The existing bridge still reports `pipeline3: NOT_CONFIGURED`. The cockpit is an observer and does not issue PLC, robot, or AMR commands.
- `IMPLEMENTED`: `godot/tests/render_dispatch_evidence_20261117.tscn` is a graphical fixture-capture scene. Open it in Godot 4.7.2 and use **Run Current Scene (F6)**; its script refuses to overwrite an existing output directory and targets `godot/artifacts/hackathon_reshoot_20261117_225248/`.
- `UNVERIFIED`: this capture scene has not completed a graphical run in the current worktree. Its planned PNGs require opening and inspecting the images before visual acceptance can be claimed.

## 9. Future Hypervisor feasibility requirements (`PROPOSED` / `BLOCKED`)

- Feasibility evidence must include (all required, not just a boot screen):
  1. A verified supported host platform.
  2. QNX Hypervisor host successfully booted.
  3. Ubuntu 22.04 Linux guest successfully booted.
  4. Usable guest operation.
  5. Observable host–guest communication.
  6. A defined guest-failure scenario.
  7. Evidence that the QNX host and protective process remain operational during that tested guest failure.
- Clearly distinguish a **supported physical target** from VirtualBox/QEMU experimentation. A QEMU experiment must not be presented as proof of real hardware support.
- Raspberry Pi 5 BSP availability does not imply QNX Hypervisor 8.0 support on that board.
- No Hypervisor implementation is started by this task.

## 10. Repository hygiene policy

Goal: keep the repository suitable for multiple AI agents.

- The long-term repository should primarily contain: C source/headers, build scripts, test scripts, Godot source/assets actually required, architecture/interface documentation, configuration files, and small reproducible test fixtures.
- Keep large generated or environment-specific outputs **outside** the source repository where practical:
  - QNX VM disk images, QNX IFS images, compiled binaries, object files, build caches, Linux guest disk images, temporary logs, Godot generated cache, downloaded SDK installers.
- **Do not put large VM images or generated binaries into the source repository merely to make them available to another agent.** A new agent should be able to obtain the source, read the contract, reproduce the build/tests, and continue without multi-gigabyte artifacts.
- **This task does not delete, move, compress, or rewrite any existing files, and does not modify `.gitignore`.**
- Future cleanup is a **separate, explicitly authorized task** with a preservation strategy (back up before removing; never silently delete).
- Note: the repository has previously been observed at ~3 GB; much of this is expected to be generated/environment-specific and is **not** required for a new agent to build and test.

## 11. Test suites and how results are reported (added 2026-11-21)

- pgrt developer tool: `python3 tool/test_pgrt.py` (39 tests). Tests that build C code need `gcc` on PATH; without it they are
  reported as SKIPPED with reason "BLOCKED: no gcc" - never PASS, never FAIL. 39/39 OK (0 skipped) was measured on Ubuntu 24.04, gcc 13.3, Python 3.12.
- Godot headless suite: `python3 godot/tests/run_headless_suite.py --godot <godot-4.7.2>`. Classes: PASS (exit 0), BLOCKED (exit 77, only
  `needs_live_bridge` tests without a reachable QNX bridge), FAIL, UNLISTED. Inventory: `godot/tests/TEST_STATUS.json`. Measured: 20 PASS, 1 BLOCKED, 0 FAIL.
- QNX cross builds: the tool sources `build.qnx_sdp_env` (config/pulseguard/targets.json) itself; qcc need not be on PATH.
- Nothing here is QNX runtime evidence. QNX execution and real-time measurement were NOT RUN in this environment and remain `NOT MEASURED`; the QNX target is `BLOCKED` (not `authorized_isolated`).
