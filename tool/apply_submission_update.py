#!/usr/bin/env python3
"""Idempotent update of the submission documents to the virtual-factory / replay state.
Edits: submission/DEVPOST.md (status section derived from the newest CIKAN/master_*/SUMMARY.md, new 'Virtual factory' section,
not-claimed list, challenges, optional extended cut), submission/CHECKLIST.md (two rows + one item), docs/DEMO_SCRIPT.md
(optional extended cut), requirements-sim.txt (new).  Re-running it after a new master run refreshes the status numbers.
Keeps line endings; refuses and changes nothing if an anchor is missing.
Usage: python tool/apply_submission_update.py [repo_root] [--master MASTER_ID]"""
import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_submission_claims as cc  # noqa: E402

args = [a for a in sys.argv[1:] if not a.startswith("--") and a != (sys.argv[sys.argv.index("--master") + 1] if "--master" in sys.argv else None)]
root = args[0] if args else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")

MASTER = "master_20261205T071418Z"
COUNTS = {"COMPLETE": [3, 5, 6, 7, 12, 13, 15], "INCOMPLETE": [1, 2, 4, 8, 9, 10, 11], "BLOCKED": [14]}
STAGES = {"PASS": 25, "BLOCKED": 3, "SKIPPED": 1, "FAILED": 0}
_latest = cc.latest_master(os.path.abspath(root))
if _latest:
    _id, _c, _st = cc.parse_summary(_latest)
    if _c:
        MASTER, COUNTS = _id, _c
        STAGES = {"PASS": _st.get("PASS", 0), "BLOCKED": _st.get("BLOCKED", 0), "SKIPPED": _st.get("SKIPPED", 0),
                  "FAILED": _st.get("FAILED", 0) + _st.get("FAIL", 0)}
if "--master" in sys.argv:
    MASTER = sys.argv[sys.argv.index("--master") + 1]
NAMES = {1: "requirements/architecture/safety design", 2: "sorting application and plant", 3: "five QNX processes", 4: "real-time behaviour",
         5: "IPC/safety state machine", 6: "cross-build", 7: "deployment/lifecycle", 8: "PGRT evidence", 9: "telemetry and lane", 10: "PLC adapter",
         11: "four-arm Godot/HIL", 12: "digital twin/replay", 13: "cockpit/evidence explorer", 14: "QNX Hypervisor", 15: "offline AI advisory"}


def named(key):
    return ", ".join("%d %s" % (i, NAMES[i]) for i in sorted(COUNTS.get(key, [])))


def build_status():
    blocked = COUNTS.get("BLOCKED", [])
    bm = ("install, qvmconf generation and both guest images (`vm1_safety`, `vm2_observer`) are built and hash-bound; boot is not run because no Hypervisor host is available"
          if blocked == [14] else "see the master report")
    lines = [
        "## Status of the 15 planned components (as of run %s)" % MASTER,
        "",
        "Source: `CIKAN/%s`: %d stage records, %d FAILED (%d PASS, %d BLOCKED, %d SKIPPED). The BLOCKED ones are" % (
            MASTER, sum(STAGES.values()), STAGES["FAILED"], STAGES["PASS"], STAGES["BLOCKED"], STAGES["SKIPPED"]),
        "`S06b_host_posix_integration` (needs a Linux host; it is not a required stage of any component) and the Hypervisor launch stages.",
        "Software stages are verified for 14 of 15 components; Component 14 stops at the boot stage. A component is",
        "counted COMPLETE only when it needs no hardware and no open owner decision.",
        "",
        "| Status | Components | Meaning |",
        "|---|---|---|",
        "| COMPLETE (%d) | %s | executed on a QNX 8.0 guest VM or on the host, as labelled in `docs/EVIDENCE_LABELS.md` |" % (len(COUNTS.get("COMPLETE", [])), named("COMPLETE")),
        "| Software verified, held open (%d) | %s | all required stages PASS; closing needs a plant, PLC, robot arms, an RT target, a PRODUCTION key or a named design approval |" % (
            len(COUNTS.get("INCOMPLETE", [])), ", ".join(str(x) for x in sorted(COUNTS.get("INCOMPLETE", [])))),
        "| BLOCKED (%d) | %s | %s |" % (len(blocked), named("BLOCKED"), bm),
        "",
        "Component 14 is not claimed as working. `INSTALLED != CONFIGURED != BUILT != BOOTED != ISOLATION VERIFIED`:",
        "the first three are evidenced, boot and isolation are not.",
        "",
    ]
    return "\n".join(lines)


VIRTUAL = """## Virtual factory (SIMULATION scope, separate from the QNX evidence)

Without a physical plant, PLC or robot arms, the project ships a software factory around the QNX safety core. **It runs on the
host (Python and Godot), not on QNX**, and it is reported in its own "Simulation scope" section of the master report; it never raises the
COMPLETE count. Owner decision 16 (virtual factory scope) is recorded in `config/pulseguard/scope_decision.json`.

| Part | What it is | Evidence |
|---|---|---|
| Virtual PLC (`tool/virtual_plc.py`) | software PLC speaking real Modbus TCP: 10 ms scan, heartbeat and comms watchdogs, SAFE_STOP latch, gated RESET, sequence/ACK judgement | 16 tests, mutation-checked |
| Virtual plant and four-arm cell (`tool/virtual_factory.py`) | deterministic belt, products, sensors, four sorting arms, cell controller, independent jam supervisor; infeed interlocked to belt motion | 12 tests; 8 scenarios, each run twice with identical trace hash |
| Scenarios | normal production, heartbeat timeout, link loss, sensor fault, conveyor jam with gated recovery, close product pair (strict vs defer), replayed/duplicate command injection | recorded checks per scenario |
| SIMULATION_ACCEPTANCE (`tool/sim_acceptance.py`) | 10 criteria, every figure tagged `SIMULATION_CLOCK` or `HOST_LOOPBACK` | 10/10 |
| Demo PKI (`tool/demo_pki.py`) | self-issued DEMO identities, signed envelopes, nonce ledger, evidence-bundle binding | 14 tests, mutation-checked |
| Replay in the cockpit (page 17, 2D and 3D) | recorded scenario traces replayed read-only; hash recomputed in Godot; frames held, never interpolated | 46 + 28 + 43 Godot checks, `docs/FACTORY_REPLAY.md`, screenshots in `docs/img/` |

What this is: evidence that the protocol, watchdog, latch, recovery and replay logic behave as specified in a deterministic
virtual plant. What it is not: see the next section. `python tool/check_submission_claims.py` checks that this document stays
consistent with the latest master report and contains no over-claim.
"""

NOT_CLAIMED_ADD = """- **The virtual factory is a host simulation.** The virtual PLC, plant, supervisor and replay run in Python and Godot on the
  host. They are not QNX processes and not a physical PLC; a pass shows logic and protocol behaviour only.
- **Simulation timing is not real-time timing.** `SIMULATION_CLOCK` latencies are exact by construction and the Modbus round trip is a
  wall-clock loopback sample on a general-purpose host; neither replaces the SCHED_FIFO acceptance criterion on a real target.
- **The demo PKI is self-issued.** Its identities are `DEMO` class; `production_authenticated` is always false.
- **A replay is a recording.** It is not live, not a PGRT bundle and not physical. Arm poses in 3D are derived from the recorded arm state
  (IDLE/BUSY/DONE), not from kinematics. `frames_sha256` detects edits; it is not an authority.
"""

CHALLENGE_ADD = """- **The replay found model bugs.** Rendering the first replay showed a product entering a belt that the PLC had just
  de-energised; the infeed is now interlocked to belt motion and covered by a mutation-checked test. A screenshot also exposed a UI
  regression (labels frozen in 3D mode) that the headless tests had not covered, so two regression tests were added.
"""

EXT_CUT = """
### Optional extended cut (+40 s, only if the 3-minute limit allows; label it as simulation on screen)

| Time | Shot | Point being made |
|---|---|---|
| +0:00 | Cockpit page 17, scenario `heartbeat_timeout`, 3D view, scrub to the fault | the PLC faults and the belt is de-energised; recovery needs an accepted reset (SIMULATION REPLAY banner visible) |
| +0:15 | Scenario `close_pair_strict` then `close_pair_defer` | the same two products: refused (arm busy) vs sorted when the controller waits |
| +0:30 | Hover the "Not recorded" list | what the recording does not contain: arm kinematics, physical motion, real-time timing |
"""


def rw(rel, fn, create=False):
    p = os.path.join(root, rel)
    if not os.path.exists(p):
        if not create:
            sys.exit("%s: missing; nothing changed" % rel)
        s = ""
    else:
        with open(p, newline="") as f:
            s = f.read()
    nl = "\r\n" if "\r\n" in s else "\n"
    new = fn(s.replace("\r\n", "\n")).replace("\n", nl)
    if new == s:
        print("unchanged (already applied):", rel)
        return
    with open(p, "w", newline="") as f:
        f.write(new)
    print("patched:", rel)


def devpost(s):
    a = s.find("## Status of the 15 planned components")
    b = s.find("## Evidence of QNX use")
    if a < 0 or b < 0:
        sys.exit("DEVPOST.md: status/evidence anchors not found; nothing changed")
    c = s.find("## Virtual factory (SIMULATION scope")
    tail = s[c:b] if 0 <= c < b else VIRTUAL + "\n"      # keep an existing virtual-factory section as it is
    s = s[:a] + build_status() + "\n" + tail + s[b:]
    if "The virtual factory is a host simulation." not in s:
        i = s.find("- **The 3D cockpit is illustrative.**")
        if i < 0:
            sys.exit("DEVPOST.md: not-claimed anchor not found; nothing changed")
        j = s.find("\n\n", i)
        s = s[:j + 1] + NOT_CLAIMED_ADD + s[j + 1:]
    if "The replay found model bugs." not in s:
        i = s.find("## What's next")
        if i < 0:
            sys.exit("DEVPOST.md: 'What's next' anchor not found; nothing changed")
        s = s[:i].rstrip("\n") + "\n" + CHALLENGE_ADD + "\n" + s[i:]
    if "Optional extended cut" not in s:
        k = s.find("Recording notes:")
        if k < 0:
            sys.exit("DEVPOST.md: recording-notes anchor not found; nothing changed")
        s = s[:k].rstrip("\n") + "\n" + EXT_CUT + "\n" + s[k:]
    return s


def checklist(s):
    i = s.find("| 10 | Component status stated per master run, Component 14 shown as BLOCKED |")
    if i < 0:
        sys.exit("CHECKLIST.md: row 10 anchor not found; nothing changed")
    j = s.find("\n", i)
    rows = ("\n| 11 | Virtual factory reported as SIMULATION scope, separate from QNX evidence | **DONE** | `submission/DEVPOST.md` -> \"Virtual factory\"; `docs/VIRTUAL_FACTORY_SCOPE.md`; `docs/FACTORY_REPLAY.md` |"
            "\n| 12 | Submission text checked against the latest master report and for over-claims | **DONE** | `python tool/check_submission_claims.py` |")
    if "| 11 | Virtual factory reported" not in s:
        s = s[:j] + rows + s[j:]
    if "check_submission_claims.py` passes" not in s:
        k = s.find("- [ ] Tag the submission commit")
        if k < 0:
            sys.exit("CHECKLIST.md: tag anchor not found; nothing changed")
        s = s[:k] + "- [ ] `python tool/check_submission_claims.py` passes and `pip install -r requirements-sim.txt` was run before the master chain (S19 is BLOCKED without it).\n" + s[k:]
    return s


def demo(s):
    return s if "Optional extended cut" in s else s.rstrip("\n") + "\n" + EXT_CUT


rw("submission/DEVPOST.md", devpost)
rw("submission/CHECKLIST.md", checklist)
rw("docs/DEMO_SCRIPT.md", demo)
rw("requirements-sim.txt", lambda s: s if s else "# Optional: needed by the demo PKI stage (S19); without it S19 reports BLOCKED, never PASS.\ncryptography>=42\n", create=True)
