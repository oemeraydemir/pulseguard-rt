# Submission checklist — QNX Global Hackathon (deadline 15 Dec 2026, 20:00 GMT+1)

Category: **Robotics & Medical**. Judging: Technological Implementation, Design, Potential Impact,
Innovation & AI Creativity.

## Required by the rules

| # | Requirement | Status | Where / note |
|---|---|---|---|
| 1 | Public GitHub/GitLab/Bitbucket repo created during the submission period | **DONE** | https://github.com/oemeraydemir/pulseguard-rt (public, MIT, tag `v1.1-hackathon`); created 2026-12-05, inside the period |
| 2 | Open-source license detectable at the top of the repo | **DONE** | MIT, `LICENSE` |
| 3 | All source, assets, build and run instructions to reproduce | **DONE** | `README.md`, `docs/BUILD_AND_TEST.md` |
| 4 | Proof it builds/runs on QNX 8.0 (not just named in README) | **DONE (guest VM)** | QNX-specific code in `src/`, `qcc` build in `tool/build_qnx_all.sh`, run instructions in `docs/BUILD_AND_TEST.md` |
| 5 | Text description of features and functionality | **DONE** | `submission/DEVPOST.md` |
| 6 | Demo video, < 3 min, public on YouTube, no third-party music/trademarks | **TODO** | shot list in `submission/DEVPOST.md` |
| 7 | Build and run instructions: QNX version, target, toolchain | **DONE** | `docs/BUILD_AND_TEST.md` |
| 8 | One category selected on the form | **DONE** | Robotics & Medical |
| 9 | Evidence of QNX use, with files/functions named | **DONE** | `submission/DEVPOST.md` → "Evidence of QNX use" |
| 10 | Component status stated per master run, Component 14 shown as BLOCKED | **DONE** | `submission/DEVPOST.md` -> "Status of the 15 planned components"; `docs/ERRATA_ROUND5B.md` |
| 11 | Virtual factory reported as SIMULATION scope, separate from QNX evidence | **DONE** | `submission/DEVPOST.md` -> "Virtual factory"; `docs/VIRTUAL_FACTORY_SCOPE.md`; `docs/FACTORY_REPLAY.md` |
| 12 | Submission text checked against the latest master report and for over-claims | **DONE** | `python tool/check_submission_claims.py` |
| 13 | Native C Virtual PLC QNX-guest result classified before any QNX claim | **DONE** | `evidence/vplc_guest/20261205T1740/vplc_guest_check.json` → `QNX_GUEST_OBSERVED`; classifier `python tool/check_vplc_guest_result.py <file>` |
| 14 | `virtual_cell -P vplc` QNX-guest integration result classified and bound | **DONE** | `evidence/vplc_cell_guest/20261205T2342/vplc_cell_guest_check.json` → `QNX_GUEST_OBSERVED` + `binding BOUND`; classifier `python tool/check_vplc_cell_guest_result.py <file> --require-bound` |

## Added 2026-12-06

| # | Item | Status | Where / note |
|---|---|---|---|
| 15 | SC10 invalid-sensor injection proven by real assertions (status, out-of-range status, sequence 0, future timestamp) | **DONE** | `tool/t_sorting_pipeline_detail.c` `test_sensor_invalid_injection` |
| 16 | Evidence runs bound to the exact source tree | **DONE** | `tool/source_manifest.py`, `docs/SOURCE_BINDING.md`; final runs `PGEV_20261206T142841Z_e418a6` and `PGEV_QNXG_20261206T142950Z_dfd20f` carry `source_tree` with the same `tree_sha256` (`316c0faf...`, 432 files) |
| 17 | QNX API usage listed with file:line | **DONE** | `docs/QNX_TECHNOLOGY_EVIDENCE.md` |
| 18 | RT numbers presented as VM measurements, not guarantees; `MsgSend` RTT measured | **DONE** | `docs/RT_EVIDENCE.md`; `PGEV_QNXG_20261206T142950Z_dfd20f` measured 2000 round trips per variant; five guest runs shown because the wake-up tail varies, including one where `SCHED_FIFO` was worse |
| 19 | State on the Devpost form what was built during the submission period | **TODO (form)** | text is in `submission/DEVPOST.md`; official period 2026-11-02 11:00 ET to 2026-12-15 14:00 ET, first work recorded 2026-11-13; one Overall + one Bonus + one Community Choice prize possible |

## Optional

| Item | Status | Where |
|---|---|---|
| Best Codelab / Tutorial bonus prize | **READY** | `CODELAB.md` (11 steps) + `codelab/` |

## Before pushing — do not skip

- [ ] `git init` in this directory and confirm `git status` shows **no** build output, no binaries, no
      `.godot/` cache. `.gitignore` already excludes them; verify rather than trust it.
- [ ] Confirm the repo contains **no** internal notes. Those live in the private working repository,
      not here.
- [ ] Run the CI file locally once (`.github/workflows/ci.yml`) so the first public push is green.
- [ ] Confirm no absolute developer path leaked: `grep -rn "C:/Users" . --include=*.md --include=*.sh --include=*.c --include=*.gd`
- [ ] `python tool/check_submission_claims.py` passes and `pip install -r requirements-sim.txt` was run before the master chain (S19 is BLOCKED without it).
- [ ] Tag the submission commit, e.g. `git tag -a v1.0-hackathon -m "QNX Global Hackathon submission"`.

## Claims discipline (reviewers will check)

This repository deliberately **does not** claim: physical HIL, hard-real-time latency guarantees,
SIL/IEC 61508 certification, or an authenticated production evidence tier. Every status statement is
labelled per `docs/EVIDENCE_LABELS.md`. Keep it that way in the video narration too — the "what is not
claimed" section is a feature, not a weakness.
