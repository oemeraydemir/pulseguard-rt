# PulseGuard RT — Hackathon Gap Report (2026-12-06)

EVIDENCE BOUNDARY: everything below is tied to a recorded run on this machine or to
the user's Linux CI run. `SIMULATION`, `QNX_GUEST_OBSERVED`, `HOST_MODEL_TEST` and
`PHYSICAL` are kept separate. No hardware, real-time-target, production-key or
QNX Hypervisor result is claimed.

## 1. What was actually run

| Run | Evidence | Result |
|---|---|---|
| Full master chain | `CIKAN/master_20261206T002932Z/SUMMARY.md` | RC=0, 29 stages: **25 PASS / 3 BLOCKED / 1 SKIPPED / 0 FAILED**. Components COMPLETE 3,5,6,7,12,13,15; INCOMPLETE 1,2,4,8,9,10,11; BLOCKED 14. |
| Host + Godot end-to-end | `CIKAN/e2e_host_20261206T0140/PGEV_20261206T003720Z_236990/summary.json` | **21 PASS / 0 FAIL / 4 BLOCKED**. Host C tests, Godot headless suites, factory replay, cockpit and evidence explorer. |
| QNX 8.0 guest battery | `CIKAN/qnx_guest_e2e/PGEV_QNXG_20261206T010110Z_87d1ea/summary.json` | **4 PASS / 0 FAIL / 0 BLOCKED**, `hash=MATCH`: lifecycle, SAFE_STOP/ACK/recovery battery, task3 cell suite, rt_bench default+FIFO on the isolated VirtualBox guest. |
| Native Virtual PLC | `evidence/vplc_guest/20261205T1740/vplc_guest_check.json` | 12/12 PASS, `QNX_GUEST_OBSERVED`, `binding BOUND`. |
| `virtual_cell -P vplc` | `evidence/vplc_cell_guest/20261205T2342/vplc_cell_guest_check.json` | 13/13 PASS, `QNX_GUEST_OBSERVED`, `binding BOUND`. |
| SAFE_STOP latch follow-up | `evidence/vplc_cell_guest/20261206T0036_h5_followup/` | 14/14 PASS on guest; `holding[5]=1` while state-probe `safe` field is arm status. NOT hash-bound. |
| Receipt-drop convergence | S14b in master run | 23 checks / 0 fail. |
| Hypervisor static/build | S17a–S17e in master run | 55/55 static test PASS; images built and hash-bound. Boot is BLOCKED. |
| Submission claims | `python tool/check_submission_claims.py` | 0 problems; both strict guest classifiers BOUND. |

User's Linux CI run: wire 58/0, PLC model 21/0, `t_rt`, `rt_bench`, virtual PLC 16/16,
C parity 6/6, Modbus C server 13/13, host-POSIX 9/9, vplc-cell 6/6, claims 0 problems.
Their `pg_master` after the S03 fix: 0 FAILED. Differences from this Windows run are
environmental (no qcc/Godot guest there), not contradictory.

## 2. Component-by-component status

| # | Component | Status in this run | Evidence / remaining gap |
|---:|---|---|---|
| 1 | Product & system architecture | INCOMPLETE | All required software stages PASS. Open owner decision: named design approval and traceability of NM requirements. Cannot be closed by code. |
| 2 | Sorting application & four-arm plant | INCOMPLETE | Sorting/plant model PASS in S03/S18 and host evidence. Physical plant, lane geometry, conveyor/divert and sensor placement do not exist. |
| 3 | Five QNX processes | COMPLETE | qcc build + guest startup + live bridge PASS in S08/S10/S11 and guest battery. |
| 4 | Real-time behavior, clock, scheduling | INCOMPLETE | S12 and guest `rt_bench` produce measured numbers, but a VirtualBox guest is not a hard real-time target. p99≤20 ms / max≤40 ms acceptance needs the owner's target. |
| 5 | IPC, wire protocol, ACK, safety FSM | COMPLETE | S04/S06/S13/S14/S14b PASS; guest SAFE_STOP/ACK/recovery battery PASS. |
| 6 | Cross-build & reproducibility | COMPLETE | S04/S08/S09 PASS; x86_64 and aarch64le builds, build identity and hashes. |
| 7 | Deployment & lifecycle | COMPLETE | S09/S10/S15 PASS; guest start/stop/restart and latch reconciliation PASS. |
| 8 | PGRT evidence & provenance | INCOMPLETE | Integrity verification PASS; authenticated target binding needs an owner-provided PRODUCTION key. `VERIFIED` here means bundle integrity only. |
| 9 | IoT telemetry & bridge | INCOMPLETE | Software and live guest bridge PASS. Physical lane depth and field data are unknown; telemetry remains read-only. |
| 10 | PLC adapter | INCOMPLETE | SIMULATED and native Virtual PLC paths PASS on QNX guest. No physical PLC, address, protocol/tag map. |
| 11 | Four-arm Godot digital twin | INCOMPLETE | Headless suites and 2D/3D replay PASS. Display-only; no robot arm/HIL or live physical sync. |
| 12 | Replay & incident navigation | COMPLETE | S05/S07 PASS; deterministic trace hashes recomputed in Godot. |
| 13 | Cockpit & Evidence Explorer | COMPLETE | S07/S16 PASS; labels keep VERIFIED/BLOCKED/SIMULATED/NOT MEASURED apart. |
| 14 | QNX Hypervisor | BLOCKED | Static/build/artifact stages PASS, images hash-bound. Boot/service/isolation BLOCKED: no hypervisor HOST, BSP, licence attestation or H1 authorization. VirtualBox QNX guest is **not** QNX Hypervisor. |
| 15 | Offline AI advisory | COMPLETE | Advisory path PASS with SIMULATION data; no protective authority, no fabricated conclusions. |

**There is no honest way to make all 15 COMPLETE in this environment.** Components
1, 2, 4, 8, 9, 10, 11 and 14 need owner input or hardware; closing them in code would
be evidence fabrication.

## 3. Real defects found and fixed in this session

1. `tool/pg_evidence_run.py` treated MinGW's `t_*.exe` as a missing artifact → 10 false FAILs. Now resolves the real artifact and hashes it.
2. `tool/pg_evidence_run.py` could not parse `<label> PASS - detail` lines → phase-1 guest battery counted 0 assertions and was marked FAIL. Parser fixed.
3. `tool/host_shim_bridge/` lacked Windows socket/signal headers → bridge host test could not compile. Added host-only shims for `sys/socket.h`, `sys/select.h`, `netinet/in.h`, `net/if.h`, `arpa/inet.h`, `ifaddrs.h`, `signal.h`, and extended `sys/mman.h`; link adds `-lws2_32` only on Windows. QNX builds never see these shims.
4. `tool/pg_guest_evidence.py` looked for `qcc` on PATH → all guest stages BLOCKED. Now resolves the installed SDP like `pg_master`.
5. `tool/pg_guest_evidence.py` did not pass `-lsocket` when building `virtual_cell` → build FAIL after the VPLC backend. Fixed.
6. `tool/pg_guest_evidence.py` trusted OpenSSH warning banners in captured output and hash files; now forces `LogLevel=ERROR`.
7. QNX guest has neither `sha256sum` nor `shasum` → hash binding was `NOT VERIFIED`. Added `openssl dgst -sha256` fallback; final run is `hash=MATCH`.
8. `tool/guest_run_task3_tests.sh` inherited a persistent protective latch from an earlier run → 37 false SAFE_STOP/RESUME failures. Each run now uses an isolated latch file.

After these fixes: host/Godot evidence 21/0, QNX guest evidence 4/0 with `hash=MATCH`.

## 4. Hackathon submission gaps that remain outside the code

- **Public repository URL / push**: the local repo is ready (`main`, `v1.0-hackathon`), but no remote is configured and nothing has been pushed. Required by the rules.
- **Demo video (<3 min, public YouTube)**: not produced. Must show the project on the QNX 8.0 guest: `pulseguard_ctl.sh up`, fault injection, SAFE_STOP + ACK, Godot cockpit. Do not say "hard real-time", "physical PLC" or "Hypervisor ran".
- **Codelab URL**: add to the bonus-prize field if entering.
- **Category**: choose one (Developer Tooling & Host Tools is the strongest fit given the evidence).
- **License**: MIT is present and visible at repo root — satisfied.
- **Build/run instructions**: QNX 8.0, VirtualBox x86_64 guest, qcc SDP 8.0, MinGW host compiler and Godot 4.x are documented in `docs/BUILD_AND_TEST.md` and `README.md`.

## 5. What to tell the judges

Say: "PulseGuard RT runs five QNX 8.0 processes and a Virtual PLC/SAFE_STOP confirmation chain on an isolated QNX guest; builds are hash-bound and replay/cockpit evidence is reproducible." Do not say all 15 components are complete, that timing is hard real-time, that a physical PLC/robot moved, or that QNX Hypervisor booted.
