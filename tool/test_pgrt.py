#!/usr/bin/env python3
"""Unit/integration tests for the PulseGuard developer tool (pgrt).

The 'fake QNX' transport used here executes host binaries locally and answers `uname -s` with QNX.
It exists ONLY to test the tool's own logic (tier gating, provenance guards, verification).  Nothing
it produces is evidence about QNX, and its bundles live in temp directories that are deleted.
Run:  python3 tool/test_pgrt.py
"""
import copy, json, os, shutil, subprocess, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pgrt.config import load_targets, load_scenarios, load_run_profile, validate_scenario, validate_target
from pgrt.schema import ConfigError, validate_event, is_isolated_address
from pgrt.events import EventLog, latency_ns, now_ns
from pgrt.targets import Transport, probe
from pgrt.runner import Runner
from pgrt import evidence as ev
from pgrt.io import read_json, write_json, write_text, read_lines

def _probe_cc():
    """Compiler resolution + capability probe used ONLY to decide whether a C-dependent test can run here.

    'shutil.which("gcc")' is the wrong gate: this project resolves the host compiler through pg_master.find_cc(), which also
    finds a portable MinGW installed OUTSIDE PATH.  Using PATH alone made these tests SKIP on a machine that does have a
    working compiler, so the code path was never exercised.

    TWO capabilities are probed, because the suite needs two different things and one gate for both mis-reports the gap:

      plain  - a working C compiler.  This is all that tool/t_sorting_pipeline.c, tool/t_hb_session.c and
               tool/t_evidence_events.c need, i.e. the builds used by every PGRT/verifier/replay test here.
      posix  - a compiler that can also build tool/rt_bench.c.  That file uses SIGALRM / alarm() / getuid(), which MinGW
               genuinely does not provide, so the RT-scenario tests stay BLOCKED on Windows - with an accurate reason.

    The earlier single probe compiled `#include <sys/mman.h>` with NO include path.  That is not what any build in this
    repository does: every host-model build that touches prt_rt.h passes the project's own documented `-I tool/host_shim`
    (see config/pulseguard/scenarios/rt_wakeup_latency.json), and that shim reports mlockall() as ENOSYS on purpose.  The
    old probe therefore rejected a MinGW that in fact builds these tests, and 40 tests were skipped as "no usable
    compiler" - 38 of them for a header they never include.  The probe now mirrors the real build flags."""
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import pg_master
        cc = pg_master.find_cc()
    except Exception:
        cc = shutil.which("gcc")
    if not cc:
        return False, False, "no C compiler found (PATH and the portable MinGW locations)"
    shim = os.path.join(os.path.dirname(os.path.abspath(__file__)), "host_shim")
    d = tempfile.mkdtemp(prefix="ccprobe_")
    try:
        def try_build(name, src, extra=()):
            p = os.path.join(d, name + ".c")
            with open(p, "w") as f:
                f.write(src)
            r = subprocess.run([cc] + list(extra) + ["-o", os.path.join(d, name), p], capture_output=True, text=True)
            if r.returncode == 0:
                return None
            err = (r.stderr or r.stdout or "").strip()
            return err.splitlines()[-1][:200] if err else "unknown"
        e = try_build("plain", '#include <stdio.h>\nint main(void){return 0;}\n')
        if e:
            return False, False, "compiler %s cannot build plain C: %s" % (cc, e)
        # Probe the REAL source, not a synthetic snippet: the question is "can this host build the RT scenario", and
        # tool/rt_bench.c carries its own documented compat layer for the four symbols MinGW lacks.  Probing a snippet
        # instead would answer a question no build asks, and would re-block tests that in fact run here.
        bench = os.path.join(os.path.dirname(os.path.abspath(__file__)), "rt_bench.c")
        if not os.path.isfile(bench):
            return True, False, "rt_bench.c not found; RT-scenario tests cannot be considered runnable"
        r = subprocess.run([cc, "-O1", "-I", shim, "-o", os.path.join(d, "rtprobe"), bench, "-lm", "-lpthread"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            err = (r.stderr or r.stdout or "").strip()
            return True, False, "compiler %s builds plain C but not tool/rt_bench.c: %s" % (cc, err.splitlines()[-1][:200] if err else "unknown")
        return True, True, cc
    finally:
        shutil.rmtree(d, True)


# Compiler-dependent tests are SKIPPED (BLOCKED), never FAILED, when the capability they need is absent.  The reason string
# distinguishes "no compiler at all" from "compiler cannot build the POSIX RT tool", so a reader can tell a machine gap from
# a code defect.  A skipped case is still never counted as a pass (see stage_pgrt in pg_master.py).
HAVE_GCC, HAVE_POSIX_CC, CC_WHY = _probe_cc()


def _ensure_cc_on_path():
    """Put the resolved host compiler's DIRECTORY on PATH for the RUNNER's builds.

    pg_master.find_cc() deliberately resolves a compiler that may live OUTSIDE PATH (the portable MinGW), and the probe
    above uses that resolver.  The scenario builds, however, run the target's plain `cc` name ("gcc") through the same
    shell the runner uses, which looks it up on PATH.  Without this, running `python tool/test_pgrt.py` directly on a
    machine whose MinGW is not on PATH produced 10 FAILURES and 3 ERRORS that looked like product defects ("gcc: command
    not found", bundles with 5 files instead of 9) although the code was fine - the suite simply built nothing.  It only
    passed when launched through pg_master.py, which appends that directory to PATH itself.  The suite must be honest when
    run directly too.

    APPEND, never prepend, and never overwrite an existing PATH entry: the portable MinGW bin directory also ships native
    Win32 coreutils that shadow the MSYS ones used by the shell, which would break the build/run pipelines.  Appending is
    enough because nothing else on PATH provides "gcc" on a host where which("gcc") is None."""
    if not HAVE_GCC or not CC_WHY or os.pathsep in CC_WHY:
        return
    cc_dir = os.path.dirname(os.path.abspath(CC_WHY))
    if not os.path.isdir(cc_dir):
        return
    parts = [p for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    if any(os.path.normcase(os.path.abspath(p)) == os.path.normcase(cc_dir) for p in parts):
        return
    os.environ["PATH"] = os.environ.get("PATH", "") + os.pathsep + cc_dir


_ensure_cc_on_path()

# Sources whose build needs POSIX beyond plain C.  Used to decide, per scenario, whether a test is blocked by the host
# rather than by the code under test.
POSIX_ONLY_SOURCES = ("rt_bench.c",)


def _needs_posix(scenarios, ids):
    """True if any requested scenario builds a POSIX-only source in its host-model/qnx variant."""
    for sid in ids:
        for variant in (scenarios.get(sid) or {}).get("variants", {}).values():
            for st in variant.get("steps", []):
                if st.get("type") == "build":
                    if any(os.path.basename(s) in POSIX_ONLY_SOURCES for s in st.get("sources", [])):
                        return True
    return False

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
CFG = os.path.join(REPO, "config", "pulseguard")

class FakeQnx(Transport):
    domain = "target"
    def __init__(self, tmp, uname="QNX", fail=False):
        self.tmp = tmp; self.uname = uname; self.fail = fail; os.makedirs(tmp, exist_ok=True)
    def _m(self, s): return s.replace("/data/home/root", self.tmp)
    def run(self, cmd, timeout=60, cwd=None):
        if self.fail: return 255, "", "ssh: connect to host: Connection timed out"
        if cmd == "uname -s": return 0, self.uname + "\n", ""
        if cmd == "uname -a": return 0, "%s fake 8.0.0 2026 x86_64\n" % self.uname, ""
        # A real QNX transport runs a POSIX shell over SSH. shell=True here would
        # use cmd.exe on Windows, so `chmod ... && ./binary` failed as "command not
        # found" and read as a production fault. Use the same POSIX shell as the
        # runner's local steps; this is a test double, never QNX evidence.
        from pgrt.runner import _SHELL, _shell, _posix
        shell = _SHELL or _shell()
        p = subprocess.run([shell, "-c", _posix(self._m(cmd))], capture_output=True, text=True,
                           cwd=_posix(self._m(cwd or self.tmp)), timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    def put(self, local, remote): shutil.copy2(local, self._m(remote)); return 0
    def get(self, remote, local):
        r = self._m(remote)
        if not os.path.exists(r): return 1
        shutil.copy2(r, local); return 0

def fake_env(tmp):
    """SDP env stand-in: defines qcc as a wrapper around gcc (drops -V... args). Test double only."""
    p = os.path.join(tmp, "fake-sdp-env.sh")
    write_text(p, 'qcc() { local a=(); for x in "$@"; do case "$x" in -V*) ;; *) a+=("$x");; esac; done; gcc "${a[@]}"; }\n')
    return p

def qnx_target(tmp, auth=True, host="192.168.56.103"):
    # This is a TEST DOUBLE: qcc here is a wrapper around the host gcc, so it needs the
    # host shim for sys/mman.h. A real QNX target config must never set this include.
    return {"kind": "qnx-qemu", "authorized_isolated": auth, "connection": {"host": host, "user": "root"},
            "build": {"mode": "cross", "qnx_sdp_env": fake_env(tmp), "cc": "qcc", "cc_args": ["-Vgcc_ntox86_64"],
                      "cflags": ["-O1"], "include": ["tool/host_shim"]},
            "deploy": {"dir": "/data/home/root", "hash_command": "sha256sum {path}"}}

class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="pgrt_test_")
        self.scen = load_scenarios(os.path.join(CFG, "scenarios"))
        self.host_t = load_targets(os.path.join(CFG, "targets.json"))
    def tearDown(self): shutil.rmtree(self.tmp, ignore_errors=True)
    def run_profile(self, tname, targets, scen_ids, transport=None, iterations=200):
        # Runs that build C code need a compiler: host-model uses gcc, the fake-QNX double wraps gcc.
        # Without one the run is BLOCKED by design, so the test is reported as SKIPPED (never PASS, never FAIL).
        # The check is per-REQUEST, not blanket: a scenario that only builds plain C is not blocked by a host that
        # merely lacks the POSIX symbols rt_bench needs.  Skipping it anyway hid 38 tests that this host can run.
        builds_c = tname == "host-model" or isinstance(transport, FakeQnx)
        if builds_c and not HAVE_GCC:
            self.skipTest("BLOCKED: no usable host C compiler - %s; this test builds and runs C code" % CC_WHY)
        if builds_c and not HAVE_POSIX_CC and _needs_posix(self.scen, scen_ids):
            self.skipTest("BLOCKED: %s; the requested scenario builds rt_bench" % CC_WHY)
        pr = {"target": tname, "scenarios": scen_ids, "seed": 7, "iterations": iterations}
        return Runner(REPO, targets, self.scen, tname, pr, os.path.join(self.tmp, "out"), transport=transport).run()

class TestConfig(Base):
    def test_shipped_config_valid(self):
        self.assertEqual(len(self.scen), 5)
        for p in os.listdir(os.path.join(CFG, "profiles")): load_run_profile(os.path.join(CFG, "profiles", p))
    def test_qnx_target_requires_explicit_authorization_flag(self):
        with self.assertRaises(ConfigError): validate_target("x", {"kind": "qnx-guest", "connection": {"host": "10.0.0.2", "user": "r"}})
    def test_public_address_rejected_for_authorized_target(self):
        with self.assertRaises(ConfigError): validate_target("x", {"kind": "qnx-guest", "authorized_isolated": True, "connection": {"host": "8.8.8.8", "user": "r"}})
        self.assertTrue(is_isolated_address("192.168.56.103")); self.assertFalse(is_isolated_address("example.com"))
    def test_numbers_cannot_be_typed_into_a_measure_step(self):
        s = copy.deepcopy(self.scen["rt_wakeup_latency"]); s["variants"]["qnx"]["steps"][1]["parse"] = {"format": "exit_code"}
        with self.assertRaises(ConfigError): validate_scenario(s)
    def test_unknown_event_type_in_expectation_rejected(self):
        s = copy.deepcopy(self.scen["safe_stop_resume"]); s["variants"]["host-model"]["expect"][0]["sequence"] = ["NOT_A_TYPE"]
        with self.assertRaises(ConfigError): validate_scenario(s)

class TestEvents(Base):
    def test_schema_and_clock_domain_guard(self):
        log = EventLog(os.path.join(self.tmp, "e.jsonl"), "r1", "HOST_MODEL")
        a = log.emit("RUN_START"); b = log.emit("NOTE", domain="target")
        self.assertEqual(validate_event(a), [])
        with self.assertRaises(ValueError): latency_ns(a, b)       # host vs target clock: refused
        c = log.emit("NOTE"); self.assertGreaterEqual(latency_ns(a, c), 0)
        log.close()
    def test_unknown_event_type_rejected(self):
        log = EventLog(os.path.join(self.tmp, "e.jsonl"), "r1", "HOST_MODEL")
        with self.assertRaises(ValueError): log.emit("MADE_UP")
        log.close()

class TestProbe(Base):
    def test_unauthorized_qnx_is_blocked_without_connecting(self):
        t = qnx_target(self.tmp, auth=False); r = probe("q", t, FakeQnx(self.tmp, fail=True)); self.assertEqual(r["tier"], "BLOCKED"); self.assertIn("authorized_isolated", r["reason"])
    def test_unreachable_target_blocked(self):
        r = probe("q", qnx_target(self.tmp), FakeQnx(self.tmp, fail=True)); self.assertEqual(r["tier"], "BLOCKED"); self.assertFalse(r["reachable"])
    def test_linux_guest_is_never_labelled_qnx(self):
        r = probe("q", qnx_target(self.tmp), FakeQnx(self.tmp, uname="Linux")); self.assertEqual(r["tier"], "BLOCKED"); self.assertIn("not QNX", r["reason"])
    def test_verified_qnx_tier(self):
        r = probe("q", qnx_target(self.tmp), FakeQnx(self.tmp)); self.assertEqual(r["tier"], "QNX_TARGET"); self.assertIn("QNX", r["uname"])

class TestHostRun(Base):
    def test_host_run_passes_is_labelled_host_and_verifies(self):
        rd, s = self.run_profile("host-model", self.host_t, ["safe_stop_resume", "four_zone_sorting", "heartbeat_and_restart", "rt_wakeup_latency"])
        self.assertEqual(s["tier"], "HOST_MODEL"); self.assertIn("NOT QNX", s["source_kind"])
        self.assertEqual(s["totals"]["scenarios"]["FAIL"], 0); self.assertEqual(s["totals"]["scenarios"]["PASS"], 4)
        sr = [x for x in s["scenarios"] if x["id"] == "safe_stop_resume"][0]
        self.assertIn("ack_observed", sr["limits"])                          # ACK not observed on the model: visible limit
        self.assertTrue(s["latency"]["qnx_latency_jitter"].startswith("NOT MEASURED"))
        self.assertTrue(all(m["measured_on"] == "HOST_MODEL" and m["rt_claim"] is False for m in s["measurements"]))
        self.assertEqual(ev.verify_bundle(rd), [])
        for k in ("events", "logs", "raw", "bin", "source", "target"): self.assertTrue(os.path.isdir(os.path.join(rd, k)))
    def test_run_ids_are_unique(self):
        a, _ = self.run_profile("host-model", self.host_t, ["four_zone_sorting"]); b, _ = self.run_profile("host-model", self.host_t, ["four_zone_sorting"])
        self.assertNotEqual(a, b)
    def test_unmet_required_expectation_fails_the_scenario(self):
        self.scen["four_zone_sorting"]["variants"]["host-model"]["expect"].append({"id": "impossible", "kind": "cases_match", "regex": "zzz-nonexistent", "min": 1})
        _, s = self.run_profile("host-model", self.host_t, ["four_zone_sorting"]); self.assertEqual(s["scenarios"][0]["classification"], "FAIL")
    def test_scenario_without_variant_is_not_run_not_pass(self):
        _, s = self.run_profile("host-model", self.host_t, ["ack_semantics"]); self.assertEqual(s["scenarios"][0]["classification"], "NOT RUN")
    def test_failing_build_is_fail(self):
        sc = copy.deepcopy(self.scen["four_zone_sorting"]); sc["variants"]["host-model"]["steps"][0]["sources"] = ["tool/does_not_exist.c"]; self.scen["four_zone_sorting"] = sc
        _, s = self.run_profile("host-model", self.host_t, ["four_zone_sorting"]); self.assertEqual(s["scenarios"][0]["classification"], "FAIL")

class TestBlocked(Base):
    def test_unauthorized_qnx_run_executes_nothing(self):
        t = dict(self.host_t); t["q"] = qnx_target(self.tmp, auth=False)
        rd, s = self.run_profile("q", t, ["safe_stop_resume"], transport=FakeQnx(self.tmp))
        self.assertEqual(s["tier"], "BLOCKED"); self.assertEqual(s["scenarios"][0]["classification"], "BLOCKED"); self.assertEqual(s["tests"], [])
        self.assertEqual(s["measurements"], []); self.assertTrue(s["latency"]["qnx_latency_jitter"].startswith("NOT MEASURED"))
        self.assertEqual(os.listdir(os.path.join(rd, "bin")), []); self.assertEqual(ev.verify_bundle(rd), [])

class TestFakeQnxLogic(Base):
    """Exercises the QNX code path with a test double (NOT QNX evidence)."""
    def test_qnx_tier_run_with_target_clock_domain(self):
        t = dict(self.host_t); t["q"] = qnx_target(self.tmp)
        rd, s = self.run_profile("q", t, ["safe_stop_resume"], transport=FakeQnx(os.path.join(self.tmp, "guest")))
        self.assertEqual(s["tier"], "QNX_TARGET"); self.assertEqual(s["scenarios"][0]["classification"], "PASS")
        self.assertEqual(s["host_guest_hash_match"]["t_evidence_events"], "MATCH")
        obs = [json.loads(l) for l in read_lines(os.path.join(rd, "events", "events.jsonl"))]
        self.assertTrue(any(e["clock"]["domain"] == "target" and e["event_type"] == "STATE_STOPPED" for e in obs))
        self.assertEqual(ev.verify_bundle(rd), [])
    def test_host_built_measurement_cannot_pass_as_qnx_measurement(self):
        t = dict(self.host_t); t["q"] = qnx_target(self.tmp)
        rd, s = self.run_profile("q", t, ["rt_wakeup_latency"], transport=FakeQnx(os.path.join(self.tmp, "guest")))
        r = [x for x in s["tests"] if x["name"].endswith("/measure")][0]
        self.assertEqual(r["classification"], "FAIL"); self.assertIn("platform", r["reason"]); self.assertEqual(s["measurements"], [])
        self.assertEqual(s["scenarios"][0]["classification"], "FAIL")
    def test_hash_mismatch_fails(self):
        class Bad(FakeQnx):
            def run(self, cmd, timeout=60, cwd=None):
                if cmd.startswith("sha256sum"): return 0, "0" * 64 + "  x\n", ""
                return super().run(cmd, timeout, cwd)
        t = dict(self.host_t); t["q"] = qnx_target(self.tmp)
        _, s = self.run_profile("q", t, ["safe_stop_resume"], transport=Bad(os.path.join(self.tmp, "guest")))
        self.assertEqual(s["scenarios"][0]["classification"], "FAIL"); self.assertEqual(s["host_guest_hash_match"]["t_evidence_events"], "MISMATCH")

class TestVerifierCatchesForgery(Base):
    def _bundle(self):
        rd, s = self.run_profile("host-model", self.host_t, ["four_zone_sorting", "safe_stop_resume"]); return rd
    def test_modified_file_detected(self):
        rd = self._bundle(); p = os.path.join(rd, "logs", "four_zone_sorting.run_sorting.out.txt")
        with open(p, "a") as f: f.write("tampered\n")
        self.assertTrue(any("hash mismatch" in x for x in ev.verify_bundle(rd)))
    def test_forged_observation_from_runner_detected(self):
        rd = self._bundle(); p = os.path.join(rd, "events", "events.jsonl"); lines = [json.loads(l) for l in read_lines(p)]
        lines[-2]["event_type"] = "ACK_RECEIVED"; lines[-2]["source"]["component"] = "runner"
        write_text(p, "\n".join(json.dumps(l) for l in lines) + "\n"); ev.write_manifest(rd, lines[0]["run_id"], "HOST_MODEL")
        self.assertTrue(any("non-observer source" in x for x in ev.verify_bundle(rd)))
    def test_qnx_claim_without_probe_detected(self):
        rd = self._bundle(); sp = os.path.join(rd, "summary.json"); s = read_json(sp); s["tier"] = "QNX_TARGET"; write_json(sp, s)
        ev.write_manifest(rd, s["run_id"], "QNX_TARGET"); self.assertTrue(any("QNX_TARGET claimed without a probe" in x for x in ev.verify_bundle(rd)))
    def test_injected_measurement_without_raw_file_detected(self):
        rd = self._bundle(); sp = os.path.join(rd, "summary.json"); s = read_json(sp)
        s["measurements"] = [{"name": "qnx_latency_p99", "raw_file": "raw/none.json", "raw_sha256": "0", "measured_on": "HOST_MODEL", "rt_claim": False}]
        write_json(sp, s); ev.write_manifest(rd, s["run_id"], "HOST_MODEL")
        self.assertTrue(any("raw measurement file missing" in x for x in ev.verify_bundle(rd)))
    def test_event_gap_detected(self):
        rd = self._bundle(); p = os.path.join(rd, "events", "events.jsonl"); L = read_lines(p); del L[3]
        write_text(p, "\n".join(L) + "\n"); ev.write_manifest(rd, json.loads(L[0])["run_id"], "HOST_MODEL")
        self.assertTrue(any("contiguous" in x for x in ev.verify_bundle(rd)))

class TestReplay(Base):
    def test_replay_executes_nothing_and_is_labelled(self):
        rd0, _ = self.run_profile("host-model", self.host_t, ["safe_stop_resume"])
        t = dict(self.host_t); t["r"] = {"kind": "replay", "source_bundle": rd0}
        rd, s = self.run_profile("r", t, ["safe_stop_resume"])
        self.assertEqual(s["tier"], "REPLAY"); self.assertIn("nothing was executed", s["source_kind"]); self.assertEqual(s["tests"], [])
        self.assertEqual(s["scenarios"][0]["classification"], "NOT RUN"); self.assertEqual(ev.verify_bundle(rd), [])

class TestVerifyStatuses(Base):
    """Distinct verify outcomes + path safety. Bundles built here are SYNTHETIC test data in temp dirs; nothing is QNX evidence."""
    def _fresh(self):
        rd, s = self.run_profile("host-model", self.host_t, ["four_zone_sorting"])
        return rd, os.path.dirname(rd), s["run_id"]
    def _rewrite(self, rd, rid, tier="HOST_MODEL"): ev.write_manifest(rd, rid, tier)
    def test_verified(self):
        rd, root, _ = self._fresh(); r = ev.verify_report(rd, root)
        self.assertEqual(r["status"], "VERIFIED"); self.assertGreater(r["files_checked"], 5); self.assertEqual(r["problems"], [])
    def test_no_manifest_is_not_verified(self):
        rd, root, _ = self._fresh(); os.remove(os.path.join(rd, "manifest.json")); r = ev.verify_report(rd, root)
        self.assertEqual(r["status"], "NO_MANIFEST"); self.assertFalse(r["manifest_present"])
    def test_hash_mismatch(self):
        rd, root, _ = self._fresh()
        with open(os.path.join(rd, "logs", "four_zone_sorting.run_sorting.out.txt"), "a") as f: f.write("x")
        self.assertEqual(ev.verify_report(rd, root)["status"], "HASH_MISMATCH")
    def test_missing_file_is_hash_mismatch(self):
        rd, root, _ = self._fresh(); os.remove(os.path.join(rd, "logs", "four_zone_sorting.run_sorting.out.txt"))
        self.assertEqual(ev.verify_report(rd, root)["status"], "HASH_MISMATCH")
    def test_partial_when_events_missing(self):
        rd, root, rid = self._fresh(); os.remove(os.path.join(rd, "events", "events.jsonl")); self._rewrite(rd, rid)
        r = ev.verify_report(rd, root); self.assertEqual(r["status"], "PARTIAL"); self.assertTrue(any("events" in x for x in r["problems"]))
    def test_partial_when_legacy_v1_events(self):
        rd, root, rid = self._fresh()
        write_text(os.path.join(rd, "events", "events.jsonl"), json.dumps({"run_id": rid, "seq": 1, "source": "runner", "kind": "RUN_START", "t_mono_ns": 1}) + "\n"); self._rewrite(rd, rid)
        self.assertEqual(ev.verify_report(rd, root)["status"], "PARTIAL")
    def test_corrupted_events_do_not_crash(self):
        rd, root, rid = self._fresh()
        write_text(os.path.join(rd, "events", "events.jsonl"), 'not json\n[1,2]\n{"schema_version":2}\n{"schema_version":2,"seq":"x","event_type":5,"source":3,"clock":null,"t_mono_ns":"a","scenario":1,"payload":2,"run_id":"r"}\n\xff\n'); self._rewrite(rd, rid)
        r = ev.verify_report(rd, root); self.assertEqual(r["status"], "INVALID"); self.assertTrue(any("not JSON" in x for x in r["problems"]))
    def test_manifest_path_traversal_is_invalid_and_never_read(self):
        rd, root, rid = self._fresh(); m = read_json(os.path.join(rd, "manifest.json")); m["files"]["../../etc/passwd"] = "0" * 64; m["files"]["/etc/hostname"] = "0" * 64
        write_json(os.path.join(rd, "manifest.json"), m); r = ev.verify_report(rd, root)
        self.assertEqual(r["status"], "INVALID"); self.assertTrue(any("unsafe path" in x for x in r["problems"]))
    @unittest.skipUnless(hasattr(os, "symlink"), "no symlink support")
    def test_symlink_inside_bundle_is_invalid(self):
        rd, root, rid = self._fresh(); os.symlink("/etc/hostname", os.path.join(rd, "logs", "evil.txt"))
        self.assertEqual(ev.verify_report(rd, root)["status"], "INVALID")
    def test_run_dir_must_be_inside_root(self):
        rd, root, _ = self._fresh()
        for bad in (root + "/../" + os.path.basename(root), os.path.join(root, "..", "x"), "/tmp", self.tmp, root):
            r = ev.verify_report(bad, root); self.assertEqual(r["status"], "NOT_AVAILABLE", bad)
        self.assertEqual(ev.verify_report(os.path.join(root, "run_nonexistent"), root)["status"], "NOT_AVAILABLE")
    @unittest.skipUnless(hasattr(os, "symlink"), "no symlink support")
    def test_symlinked_run_dir_or_root_rejected(self):
        rd, root, _ = self._fresh(); link = os.path.join(root, "run_link"); os.symlink(rd, link)
        self.assertEqual(ev.verify_report(link, root)["status"], "NOT_AVAILABLE")
        rootlink = os.path.join(self.tmp, "rootlink"); os.symlink(root, rootlink)
        self.assertEqual(ev.verify_report(os.path.join(rootlink, os.path.basename(rd)), rootlink)["status"], "NOT_AVAILABLE")
    def test_synthetic_flag_changes_grade_not_hash_status(self):
        rd, root, rid = self._fresh(); sp = os.path.join(rd, "summary.json"); s = read_json(sp); s["synthetic"] = True; write_json(sp, s); self._rewrite(rd, rid)
        r = ev.verify_report(rd, root); self.assertEqual(r["status"], "VERIFIED"); self.assertEqual(r["grade"], "SYNTHETIC_TEST_DATA")
    def test_cli_json_and_exit_codes(self):
        import io, contextlib, pulseguard
        rd, root, _ = self._fresh()
        def run(args):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf): code = pulseguard.main(args)
            return code, buf.getvalue()
        code, out = run(["verify", rd, "--evidence-root", root, "--json"]); self.assertEqual(code, 0); self.assertEqual(json.loads(out)["status"], "VERIFIED")
        code, out = run(["verify", "/tmp", "--evidence-root", root, "--json"]); self.assertEqual(code, 3); self.assertEqual(json.loads(out)["status"], "NOT_AVAILABLE")
        os.remove(os.path.join(rd, "manifest.json")); code, out = run(["verify", rd, "--evidence-root", root, "--json"]); self.assertEqual(code, 4)

class FourArmContractTests(unittest.TestCase):
    """d13-four-arm/2: same-snapshot legacy scalar, revision-based consistency, replay frame ids/anchors, schema-1 rejection.
    Pure functions over dicts (no QNX, no bundle)."""
    def _zones(self, steps=("IDLE", "ROBOT_GRIP", "IDLE", "IDLE")):
        zs = []
        for i, nm in enumerate(("RED", "BLUE", "GREEN", "YELLOW")):
            zs.append({"zone": nm, "arm": i, "validity": "OBSERVED", "step": steps[i], "hand_package_id": None, "amr_state": "DOCKED", "amr_cargo": 0,
                       "lane_len": 0, "delivered": 0, "amr_total_loaded": 0, "amr_docks": 0, "step_ms": 0, "amr_ms": 0,
                       "lane_ids": [], "cargo_ids": []})
        return zs
    def _payload(self, legacy_step="ROBOT_GRIP", rev=5, steps=("IDLE", "ROBOT_GRIP", "IDLE", "IDLE")):
        from pgrt import four_arm as FA
        return {"schema": FA.SCHEMA, "layer": "plc_adapter_cell", "status": "OBSERVED", "simulated": True, "physical": False, "provenance": "SIMULATED",
                "implies_safety_state": False, "cell_session": "fa-9", "snapshot_rev": rev, "complete": True, "plant_stopped": False, "dws_step": "IDLE",
                "zones": self._zones(steps),
                "legacy_scalar": {"binding": "SAME_SNAPSHOT", "cell_session": "fa-9", "snapshot_rev": rev, "plc_state": 2, "completed_cycles": 0, "plc_fault_mask": 0,
                                  "legacy_step": legacy_step, "package_id": None, "cnt_zone": [0, 0, 0, 0], "cnt_manual": 0, "cnt_reject": 0}}
    def test_schema_is_version_2(self):
        from pgrt import four_arm as FA
        self.assertEqual(FA.SCHEMA, "d13-four-arm/2")
    def test_coherent_snapshot_validates_and_is_consistent(self):
        from pgrt import four_arm as FA
        p = self._payload(); self.assertEqual(FA.validate_payload(p), [])
        self.assertEqual(FA.legacy_consistency(p)["status"], "CONSISTENT")
    def test_contradiction_only_inside_one_snapshot(self):
        from pgrt import four_arm as FA
        p = self._payload(legacy_step="IDLE")          # scalar says IDLE but BLUE is in ROBOT_GRIP, same revision
        self.assertEqual(FA.legacy_consistency(p)["status"], "CONTRADICTION")
    def test_different_revision_is_not_established_never_a_contradiction(self):
        from pgrt import four_arm as FA
        p = self._payload(legacy_step="IDLE"); p["legacy_scalar"]["snapshot_rev"] = 4      # scalar view of ANOTHER revision
        self.assertEqual(FA.legacy_consistency(p)["status"], "NOT_ESTABLISHED")
        self.assertTrue(FA.validate_payload(p))                                               # and it fails validation (not the same snapshot)
    def test_missing_scalar_view_is_unavailable(self):
        from pgrt import four_arm as FA
        p = self._payload(); p["legacy_scalar"] = {"binding": "NOT_RECORDED"}
        self.assertEqual(FA.validate_payload(p), []); self.assertEqual(FA.legacy_consistency(p)["status"], "UNAVAILABLE")
        p["legacy_scalar"] = None; self.assertTrue(FA.validate_payload(p))
    def test_counters_must_match_zones_of_the_same_snapshot(self):
        from pgrt import four_arm as FA
        p = self._payload(); p["legacy_scalar"]["cnt_zone"] = [1, 0, 0, 0]
        self.assertTrue(any("cnt_zone" in x for x in FA.validate_payload(p)))
    def test_lane_cargo_ids_validated_against_counts(self):
        from pgrt import four_arm as FA
        p = self._payload()
        z = p["zones"][0]; z["lane_len"] = 2; z["lane_ids"] = [101, 102]; z["amr_cargo"] = 1; z["cargo_ids"] = [201]
        self.assertEqual(FA.validate_payload(p), [])                      # ids within counts pass
        q = copy.deepcopy(p); q["zones"][0]["lane_ids"] = [101]
        self.assertTrue(any("lane_ids" in x for x in FA.validate_payload(q)))   # length must equal lane_len
        r = copy.deepcopy(p); r["zones"][0]["cargo_ids"] = [-1]
        self.assertTrue(any("cargo_ids" in x for x in FA.validate_payload(r)))   # negative id rejected
    def test_schema_1_bridge_block_is_invalid_with_no_values(self):
        from pgrt import four_arm as FA
        pl, problems = FA.from_bridge_block({"schema": "d13-four-arm/1", "status": "OBSERVED", "zones": self._zones()})
        self.assertEqual(pl["status"], "INVALID"); self.assertIsNone(pl["zones"]); self.assertTrue(problems)
    def test_replay_frames_have_ids_segments_anchors_and_no_asserted_arm(self):
        from pgrt import incident as inc
        def ev(seq, et, payload, dom="target"):
            return {"seq": seq, "run_id": "r", "event_type": et, "t_mono_ns": seq * 1000, "clock": {"source": "CLOCK_MONOTONIC", "domain": dom, "vm_id": "vm"}, "payload": payload}
        p1, p2 = self._payload(rev=1), self._payload(rev=2)
        evs = [ev(1, "FOUR_ARM_SNAPSHOT", p1), ev(2, "MANAGER_PROTECTION_EVENT", {"what": "protect_accepted_safe_state_active", "manager_session": "m1"}), ev(3, "FOUR_ARM_SNAPSHOT", p2)]
        rp = inc.build_replay(evs, [])
        ids = [f.get("frame_id") for f in rp["frames"]]
        self.assertEqual(ids, list(range(len(rp["frames"]))))
        self.assertTrue(rp["incident_anchors"])
        for a in rp["incident_anchors"]:
            self.assertEqual(a["affected_arm"], "NOT_ASSERTED")
        self.assertEqual(rp["four_arm_frame_ids"], [i for i, f in enumerate(rp["frames"]) if f.get("four_arm")])
        for f in rp["frames"]:
            if f.get("four_arm"):
                self.assertEqual(f["four_arm"]["legacy_consistency"]["status"], "CONSISTENT")


class TestRtAcceptanceAndHypervisorModel(unittest.TestCase):
    """Component 4 evaluator and component 14 static model (pure data; no QNX, no hardware)."""
    BENCH = ("=== rt_bench: 100 Hz x 10 s, 0 busy thread(s), SCHED_FIFO=%s ===\n"
             "wake-up latency (us): min 15.9  mean 4847.3  p50 %s  p99 %s  p99.9 %s  MAX %s\n"
             "samples %s | > 500 us: 985 | > 100 us: 990\n")
    def _rta(self):
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
        import rt_acceptance; return rt_acceptance
    def _crit(self, approved=None):
        return {"approved": approved, "proposed": {"require_sched_fifo": True, "min_samples": 1000, "p99_us_max": 20000, "max_us_max": 40000}}
    def test_no_approved_criterion_never_passes(self):
        r = self._rta(); m = r.parse_rt_bench(self.BENCH % ("yes", "100.0", "200.0", "300.0", "400.0", "1000"))
        self.assertEqual(r.evaluate(m, self._crit())["verdict"], "ACCEPTANCE_CRITERION_MISSING")   # fast numbers still do not pass
    def test_sched_failure_is_fail_under_an_approved_criterion(self):
        r = self._rta(); m = r.parse_rt_bench(self.BENCH % ("no", "100.0", "200.0", "300.0", "400.0", "1000"))
        v = r.evaluate(m, self._crit({"approved_by": "owner", "require_sched_fifo": True, "p99_us_max": 20000}))
        self.assertEqual(v["verdict"], "FAIL"); self.assertTrue(any("SCHED_FIFO" in x for x in v["violations"]))
    def test_approved_criterion_pass_and_limit_fail(self):
        r = self._rta(); good = r.parse_rt_bench(self.BENCH % ("yes", "100.0", "200.0", "300.0", "400.0", "1000"))
        bad = r.parse_rt_bench(self.BENCH % ("yes", "100.0", "90000.0", "91000.0", "92000.0", "1000"))
        c = self._crit({"approved_by": "owner", "require_sched_fifo": True, "p99_us_max": 20000, "min_samples": 1000})
        self.assertEqual(r.evaluate(good, c)["verdict"], "PASS"); self.assertEqual(r.evaluate(bad, c)["verdict"], "FAIL")
    def test_corrupt_measurements_are_invalid_not_fast(self):
        r = self._rta()
        self.assertEqual(r.evaluate(r.parse_rt_bench(self.BENCH % ("yes", "500.0", "100.0", "100.0", "100.0", "1000")), self._crit())["verdict"], "INVALID_MEASUREMENT")   # non-monotonic
        self.assertEqual(r.evaluate(r.parse_rt_bench(self.BENCH % ("yes", "1.0", "2.0", "3.0", "4.0", "0")), self._crit())["verdict"], "INVALID_MEASUREMENT")             # n=0
        self.assertEqual(r.evaluate(r.parse_rt_bench("garbage"), self._crit())["verdict"], "INVALID_MEASUREMENT")                                                               # missing fields
        nan = dict(r.parse_rt_bench(self.BENCH % ("yes", "1.0", "2.0", "3.0", "4.0", "1000"))); nan["p99_us"] = float("nan")
        self.assertEqual(r.evaluate(nan, self._crit())["verdict"], "INVALID_MEASUREMENT")
    def _hv(self):
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)))); import hv_static_check; return hv_static_check
    def _model(self):
        import json as _j; h = self._hv(); return h, _j.load(open(h.DEFAULT))
    def test_hypervisor_model_is_consistent_but_blocked(self):
        h, d = self._model(); r = h.check(d)
        self.assertEqual(r["model"], "CONSISTENT"); self.assertTrue(r["prerequisites_missing"]); self.assertIn("BLOCKED", r["hypervisor_runtime"])
    def test_hypervisor_model_rejects_unsafe_architecture(self):
        import copy
        h, d = self._model()
        a = copy.deepcopy(d); a["vms"][0]["depends_on"] = ["vm2_observer"]                       # safety guest depending on the observer
        self.assertEqual(h.check(a)["model"], "INCONSISTENT")
        b = copy.deepcopy(d); b["channels"].append({"id": "x", "from": "vm2_observer", "to": "vm1_safety", "reverse_path": "none", "transport": "t"})   # path INTO safety
        self.assertEqual(h.check(b)["model"], "INCONSISTENT")
        c = copy.deepcopy(d); c["vms"][1]["protective_authority"] = True                          # two authorities
        self.assertEqual(h.check(c)["model"], "INCONSISTENT")
        e = copy.deepcopy(d); e["stage"] = "H1"                                                    # H1 with nothing allocated
        self.assertEqual(h.check(e)["model"], "INCONSISTENT")
        f = copy.deepcopy(d); f["vms"][1]["depends_on"] = ["vm1_safety"]; f["vms"][0]["depends_on"] = ["vm2_observer"]
        self.assertEqual(h.check(f)["model"], "INCONSISTENT")

class TestEvidenceNegativeCases(Base):
    """Component 8: each corruption must fail verification with its own reason; integrity VERIFIED is never granted to a damaged bundle."""
    def _fresh(self):
        rd, s = self.run_profile("host-model", self.host_t, ["four_zone_sorting"])
        return rd, os.path.dirname(rd), s["run_id"]
    def _events(self, rd):
        p = os.path.join(rd, "events", "events.jsonl")
        with open(p, encoding="utf-8") as fh: return p, [json.loads(l) for l in fh if l.strip()]
    def _put(self, rd, rid, p, evs):
        with open(p, "w", encoding="utf-8", newline="\n") as f:
            for e in evs: f.write(json.dumps(e) + "\n")
        ev.write_manifest(rd, rid, "HOST_MODEL")           # keep the manifest honest so only the EVENT defect is under test
    def _problems(self, rd, root):
        r = ev.verify_report(rd, root); return r["status"], " | ".join(r["problems"])
    def test_duplicate_event_id_is_rejected(self):
        rd, root, rid = self._fresh(); p, evs = self._events(rd); evs[2]["seq"] = evs[1]["seq"]; self._put(rd, rid, p, evs)
        st, pr = self._problems(rd, root); self.assertNotEqual(st, "VERIFIED"); self.assertIn("seq not contiguous", pr)
    def test_timestamp_disorder_is_rejected(self):
        rd, root, rid = self._fresh(); p, evs = self._events(rd)
        idx = [i for i, e in enumerate(evs) if isinstance(e.get("t_mono_ns"), int)]
        self.assertGreater(len(idx), 3); evs[idx[-1]]["t_mono_ns"] = 1                      # a later event claims an earlier time on the same clock
        self._put(rd, rid, p, evs); st, pr = self._problems(rd, root)
        self.assertNotEqual(st, "VERIFIED"); self.assertIn("time went backwards", pr)
    def test_wrong_run_identity_is_rejected(self):
        rd, root, rid = self._fresh(); p, evs = self._events(rd); evs[1]["run_id"] = "run_FOREIGN"; self._put(rd, rid, p, evs)
        st, pr = self._problems(rd, root); self.assertNotEqual(st, "VERIFIED"); self.assertIn("run_id mismatch", pr)
    def test_wrong_source_identity_for_observed_event_is_rejected(self):
        rd, root, rid = self._fresh(); p, evs = self._events(rd)
        evs[1]["event_type"] = "SIM_OBSERVATION"; evs[1]["source"]["component"] = "cockpit:forged"     # an OBSERVED type must come from an observer source
        self._put(rd, rid, p, evs); st, pr = self._problems(rd, root)
        self.assertNotEqual(st, "VERIFIED"); self.assertIn("non-observer source", pr)
    def test_truncated_log_is_rejected(self):
        rd, root, rid = self._fresh(); p, _ = self._events(rd)
        raw = open(p, "rb").read(); open(p, "wb").write(raw[: len(raw) - 25]); ev.write_manifest(rd, rid, "HOST_MODEL")    # last line cut mid-JSON
        st, pr = self._problems(rd, root); self.assertNotEqual(st, "VERIFIED"); self.assertIn("not JSON", pr)
    def test_integrity_verified_is_not_authenticity(self):
        rd, root, rid = self._fresh(); r = ev.verify_report(rd, root)
        self.assertEqual(r["status"], "VERIFIED")
        self.assertFalse(r["target_binding"]["authenticated"])                                   # VERIFIED (integrity) != authenticated
    def test_unsigned_qnx_target_is_never_authenticated(self):
        from pgrt import probe_binding as pb
        b = pb.evaluate_binding({"tier": "QNX_TARGET", "uname": "QNX x"}, [], "run_x", key=None, ledger_path=None)
        self.assertFalse(b["authenticated"]); self.assertIn(b["state"], ("UNBOUND", "KEY_UNAVAILABLE", "MISMATCH"))
    def test_signing_workflow_with_a_test_key(self):
        import io, contextlib, tempfile
        from pgrt import probe_binding as pb
        d = tempfile.mkdtemp(); kf = os.path.join(d, "test.key"); led = os.path.join(d, "ledger.jsonl")
        with contextlib.redirect_stdout(io.StringIO()) as o: self.assertEqual(pb.main(["keygen", kf, "TEST"]), 0)
        meta = json.loads(o.getvalue()); self.assertTrue(meta["non_production"]); self.assertEqual(meta["class"], "TEST")
        self.assertEqual(pb.main(["keygen", kf, "TEST"]), 1)                                     # never overwrites an existing key
        self.assertEqual(pb.main(["keygen", kf, "BOGUS"]), 2)
        key = pb.load_key(kf); self.assertEqual(pb.key_id(key), meta["kid"])
        nonce = pb.issue_challenge(led); uname = "QNX noname 8.0.0"
        probe = {"tier": "QNX_TARGET", "uname": uname, "target_name": "qnx-qemu", "binding": pb.sign_probe(key, "sess1", nonce, uname, "qnx-qemu")}
        self.assertTrue(pb.consume_nonce(led, nonce, "run_1")[0])
        good = pb.evaluate_binding(probe, {"sess1"}, "run_1", key=key, ledger_path=led)
        self.assertEqual(good["state"], "VERIFIED"); self.assertTrue(good["authenticated"])
        self.assertFalse(pb.consume_nonce(led, nonce, "run_2")[0])                              # single-use nonce
        self.assertFalse(pb.evaluate_binding(probe, {"sess1"}, "run_2", key=key, ledger_path=led)["authenticated"])    # replay in another run
        self.assertFalse(pb.evaluate_binding(probe, {"sess1"}, "run_1", key=b"x" * 32, ledger_path=led)["authenticated"])  # wrong key
        tampered = json.loads(json.dumps(probe)); tampered["uname"] = "QNX other 8.0.0"
        self.assertEqual(pb.evaluate_binding(tampered, {"sess1"}, "run_1", key=key, ledger_path=led)["state"], "MISMATCH")  # edited after signing
        self.assertFalse(pb.evaluate_binding(probe, {"sessX"}, "run_1", key=key, ledger_path=led)["authenticated"])    # wrong guest session

class TestManagerObservationsComponent5(unittest.TestCase):
    """Component 5 (RESUME-ACK convergence, owner decision A) -> Component 8 (pgrt evidence) integration.

    The manager emits two new observation names.  These tests pin the PROPAGATION contract: the names are accepted by the
    manager importer and are VISIBLE in the evidence views (ledger note, reset decision, reassertion stage) without ever
    upgrading a RECEIPT/REQUEST into a confirmation.  Nothing here is QNX evidence; the manager was never run.
    """
    SESS = "mgr_1721"

    def _ev(self, seq, et, t, **pl):
        return {"schema_version": 2, "seq": seq, "event_type": et, "run_id": "run_c5", "t_mono_ns": t,
                "clock": {"source": "CLOCK_MONOTONIC", "domain": "target"},
                "source": {"component": "target:safe_state_manager", "tier": "QNX_TARGET"},
                "payload": dict(pl, manager_session=self.SESS, implies_safety_state=False)}

    def _stream(self):
        return [self._ev(1, "MANAGER_COMMAND_EVENT", 1000, what="command_sent", command="RESUME", cmd_seq=10),
                self._ev(2, "MANAGER_COMMAND_EVENT", 1200, what="command_timeout_unknown", command="RESUME", cmd_seq=10),
                self._ev(3, "MANAGER_COMMAND_EVENT", 1201, what="command_sent", command="SAFE_STOP", cmd_seq=11),
                self._ev(4, "MANAGER_COMMAND_EVENT", 1201, what="reassert_stop_after_rejected_reset", command="SAFE_STOP", cmd_seq=11, ack_state=1),
                self._ev(5, "MANAGER_COMMAND_EVENT", 1250, what="ack_completed_episode", command="SAFE_STOP", cmd_seq=11, ack_state=2),
                self._ev(6, "MANAGER_PROTECTION_EVENT", 1300, what="reset_rejected_reassert_pending", fault_seq=3, high_water=3, protective_state="SAFE_STATE_ACTIVE")]

    def test_new_names_are_in_the_importer_whitelist(self):
        from pgrt import manager_import as mi
        self.assertIn("reassert_stop_after_rejected_reset", mi.CMD_WHAT)
        self.assertIn("reset_rejected_reassert_pending", mi.PROT_WHAT)

    def test_importer_accepts_the_stream_and_keeps_observer_provenance(self):
        from pgrt import manager_import as mi
        import tempfile, json as _j
        d = tempfile.mkdtemp()
        p = os.path.join(d, "manager.observations.jsonl")
        with open(p, "w", encoding="utf-8") as f:
            for e in self._stream():
                f.write(_j.dumps({"seq": e["seq"], "event_type": e["event_type"],
                                  "observer": "target:safe_state_manager", "manager_session": self.SESS,
                                  "run_ref": "run_c5", "t_mono_ms": e["t_mono_ns"] // 1000000,
                                  "clock": "CLOCK_MONOTONIC", "payload": e["payload"]}) + "\n")
        try:
            log = EventLog(os.path.join(d, "events.jsonl"), "run_c5", "HOST_MODEL")
            try:
                s = mi.import_manager_observations(log, p, "scn_c5", "manager.observations.jsonl", ["run_c5"])
            finally:
                log._f.close()
            self.assertEqual(s["accepted"], 6); self.assertEqual(s["rejected"], [])
            imported = [e for e in log.emitted if e["event_type"] in ("MANAGER_COMMAND_EVENT", "MANAGER_PROTECTION_EVENT")]
            self.assertTrue(all(e["payload"]["implies_safety_state"] is False for e in imported))   # never a safety claim
            self.assertFalse(any(validate_event(e) for e in imported), "imported events must be schema-valid")
        finally:
            shutil.rmtree(d, ignore_errors=True)

    def test_reassertion_is_visible_in_the_ledger_but_confirms_nothing(self):
        from pgrt import incident
        rows = incident.build_ledger(self._stream())["rows"]
        stop = [r for r in rows if r["cmd_seq"] == 11][0]
        self.assertTrue(any("reassertion" in n for n in stop["notes"]),
                        "the reassertion must appear on the SAFE_STOP row it belongs to")
        resume = [r for r in rows if r["cmd_seq"] == 10][0]
        self.assertEqual(resume["level"], "UNKNOWN")     # a failed RESUME stays UNKNOWN; reassertion does not repair it
        # a reassertion with NO matching SAFE_STOPPED must not become a confirmation
        only_req = [e for e in self._stream() if e["seq"] in (3, 4)]
        r2 = [r for r in incident.build_ledger(only_req)["rows"] if r["cmd_seq"] == 11][0]
        self.assertEqual(r2["level"], "REQUESTED")

    def test_reset_refused_by_pending_reassertion_is_a_recorded_decision(self):
        from pgrt import incident
        rows = incident.build_ledger(self._stream())["rows"]
        rec = incident.build_recovery(self._stream(), rows)
        stage = {s["stage"]: s for s in rec["stages"]}
        self.assertEqual(stage["reset_decision"]["status"], "OBSERVED",
                         "a RESET refused by a pending reassertion IS a decision; NOT_RECORDED would hide it")
        self.assertEqual(stage["safe_stop_reasserted"]["status"], "OBSERVED")
        self.assertEqual(stage["safe_stop_reasserted"]["count"], 1)

    def test_every_emitted_manager_what_is_whitelisted(self):
        """Guard against drift: the C observers and the Python whitelist must agree on every name."""
        import glob, re
        from pgrt import manager_import as mi
        wl = set(mi.CMD_WHAT) | set(mi.PROT_WHAT) | set(mi.CTL_WHAT)
        emitted = set()
        for f in glob.glob(os.path.join(REPO, "src", "*.c")):
            with open(f, encoding="utf-8", errors="replace") as fh:
                txt = fh.read()
            for fn in ("mgr_obs", "mgr_obs_prot", "ctl_obs"):
                for m in re.finditer(r"\b" + fn + r"\s*\(", txt):
                    i, depth, j = m.end(), 1, m.end()
                    while j < len(txt) and depth:
                        depth += (txt[j] == "(") - (txt[j] == ")")
                        j += 1
                    q = re.findall(r'"([a-z][a-z0-9_]*)"', txt[i:j])
                    if q:
                        emitted.add(q[0])
        self.assertTrue(emitted, "no observation calls found in src/*.c - the detector itself is broken")
        self.assertEqual(sorted(emitted - wl), [],
                         "these observation names are emitted by C but would be REJECTED by the pgrt importer")

class TestComponent8ImporterIntegrity(unittest.TestCase):
    """Component 8 closure: sequence / clock / identity integrity of the manager + controller observation importers.

    Host-only logic tests.  Nothing here executes the manager or the controller and nothing is QNX evidence."""
    MS, CS = "mgr_A", "ctl_A"

    def _rec(self, seq, what="command_sent", t=1000, sess=None, kind="manager", run_ref="run_c8", observer=None, et=None, **pl):
        if kind == "manager":
            et = et or "MANAGER_COMMAND_EVENT"
            payload = dict({"what": what, "command": "SAFE_STOP", "cmd_seq": seq} if et == "MANAGER_COMMAND_EVENT"
                           else {"what": what, "fault_seq": 1, "high_water": 1, "protective_state": "SAFE_STATE_ACTIVE"}, **pl)
            return {"seq": seq, "event_type": et, "observer": observer or "target:safe_state_manager", "manager_session": sess or self.MS,
                    "run_ref": run_ref, "t_mono_ms": t, "clock": "CLOCK_MONOTONIC", "payload": payload}
        return {"seq": seq, "event_type": "CONTROLLER_EVENT", "observer": observer or "target:rt_controller", "controller_session": sess or self.CS,
                "run_ref": run_ref, "t_mono_ms": t, "clock": "CLOCK_MONOTONIC", "payload": dict({"what": what}, **pl)}

    def _import(self, recs, kind="manager", raw_tail=b"", guest=("run_c8",)):
        from pgrt import manager_import as mi
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        p = os.path.join(d, kind + ".observations.jsonl")
        with open(p, "wb") as f:
            for r in recs: f.write((json.dumps(r) + "\n").encode())
            f.write(raw_tail)
        log = EventLog(os.path.join(d, "events.jsonl"), "run_c8", "HOST_MODEL")
        try:
            fn = mi.import_manager_observations if kind == "manager" else mi.import_controller_observations
            S = fn(log, p, "scn", kind + ".observations.jsonl", list(guest))
        finally:
            log._f.close()
        return S, log.emitted

    def test_clean_stream_is_complete(self):
        S, _ = self._import([self._rec(1), self._rec(2, t=1001), self._rec(3, t=1002)])
        self.assertEqual((S["accepted"], S["rejected"], S["complete"], S["gaps"]), (3, [], True, []))

    def test_duplicate_sequence_is_rejected(self):
        S, _ = self._import([self._rec(1), self._rec(2, t=1001), self._rec(2, t=1002)])
        self.assertEqual(S["accepted"], 2); self.assertEqual(len(S["rejected"]), 1)
        self.assertIn("duplicate or rollback", S["rejected"][0]["reason"]); self.assertFalse(S["complete"])

    def test_missing_sequence_makes_the_collection_incomplete(self):
        S, _ = self._import([self._rec(1), self._rec(2, t=1001), self._rec(5, t=1002)])
        self.assertEqual(S["accepted"], 3); self.assertFalse(S["complete"])
        self.assertTrue(any("seq gap 2 -> 5" in g and "2 record(s) missing" in g for g in S["gaps"]), S["gaps"])

    def test_missing_head_of_segment_is_incomplete(self):
        S, _ = self._import([self._rec(3, t=1002), self._rec(4, t=1003)])
        self.assertFalse(S["complete"]); self.assertTrue(any("first observed seq is 3" in g for g in S["gaps"]))

    def test_time_rollback_is_rejected_not_imported(self):
        S, ev_ = self._import([self._rec(1, t=2000), self._rec(2, t=1500), self._rec(3, t=2100)])
        self.assertEqual(S["accepted"], 2); self.assertIn("went backwards", S["rejected"][0]["reason"]); self.assertFalse(S["complete"])
        self.assertTrue(any("seq gap" in g for g in S["gaps"]))           # the dropped record also shows as a gap: nothing disappears silently

    def test_foreign_run_ref_is_flagged_and_incomplete(self):
        S, ev_ = self._import([self._rec(1, run_ref="run_OTHER")])
        self.assertEqual(S["run_ref_mismatch"], 1); self.assertFalse(S["complete"])
        self.assertTrue([e for e in ev_ if e["event_type"] == "MANAGER_COMMAND_EVENT"][0]["payload"]["run_ref_mismatch"])

    def test_wrong_event_source_is_rejected(self):
        S, _ = self._import([self._rec(1, observer="cockpit:forged")])
        self.assertEqual(S["accepted"], 0); self.assertIn("observer must be", S["rejected"][0]["reason"])
        S, _ = self._import([self._rec(1, kind="controller", observer="target:safe_state_manager")], kind="controller")   # controller stream, manager identity
        self.assertEqual(S["accepted"], 0)

    def test_truncated_log_is_incomplete(self):
        S, _ = self._import([self._rec(1), self._rec(2, t=1001)], raw_tail=b'{"seq":3,"event_type":"MANAGER_COMM')
        self.assertFalse(S["complete"]); self.assertTrue(any("partial line" in r for r in S["reasons"]))
        self.assertEqual(S["accepted"], 2)

    def test_manager_restart_is_a_new_session_not_a_silent_drop(self):
        """The C observers count seq from 1 in EVERY process.  A restart must NOT cause the new session's records to be dropped."""
        recs = [self._rec(1, t=1000), self._rec(2, t=1100), self._rec(1, t=2000, sess="mgr_B"), self._rec(2, t=2100, sess="mgr_B")]
        S, ev_ = self._import(recs)
        self.assertEqual(S["accepted"], 4); self.assertEqual(S["rejected"], [])
        self.assertEqual(S["sessions"], ["mgr_A", "mgr_B"])
        self.assertFalse(S["complete"])                                      # but the restart is NEVER merged silently
        self.assertTrue(any("multiple manager_session" in r for r in S["reasons"]))
        self.assertEqual({e["payload"]["manager_session"] for e in ev_ if e["event_type"] == "MANAGER_COMMAND_EVENT"}, {"mgr_A", "mgr_B"})

    def test_old_session_cannot_reappear_after_a_restart(self):
        recs = [self._rec(1, t=1000), self._rec(1, t=2000, sess="mgr_B"), self._rec(2, t=2100)]       # a record of mgr_A after mgr_B started
        S, _ = self._import(recs)
        self.assertEqual(S["accepted"], 2); self.assertIn("re-appears", S["rejected"][0]["reason"])

    def test_unknown_what_is_rejected_never_translated(self):
        S, _ = self._import([self._rec(1, what="ack_everything_fine")])
        self.assertEqual(S["accepted"], 0); self.assertIn("payload.what invalid", S["rejected"][0]["reason"])

    def test_controller_stream_has_the_same_sequence_rules(self):
        S, _ = self._import([self._rec(1, "controller_started", kind="controller"), self._rec(3, "fault_latched_local", t=1001, kind="controller")], kind="controller")
        self.assertFalse(S["complete"]); self.assertTrue(any("seq gap 1 -> 3" in g for g in S["gaps"]))

    def test_event_whitelist_drift_in_both_directions(self):
        """Every literal `what` the C observers can produce is whitelisted, and every whitelisted name is reachable in C
        (an unreachable name would be a silent dead branch in the evidence model)."""
        import glob, re
        from pgrt import manager_import as mi
        wl = set(mi.CMD_WHAT) | set(mi.PROT_WHAT) | set(mi.CTL_WHAT)
        txt = ""
        for f in glob.glob(os.path.join(REPO, "src", "*.c")):
            with open(f, encoding="utf-8", errors="replace") as fh: txt += fh.read()
        literals = set(re.findall(r'\b(?:mgr_obs|mgr_obs_prot|ctl_obs)\s*\([^;]*?"([a-z][a-z0-9_]*)"', txt, re.S)) | set(re.findall(r'\bwhat\s*=\s*"([a-z][a-z0-9_]*)"', txt))
        self.assertEqual(sorted(literals - wl), [], "emitted by C but rejected by the importer")
        self.assertEqual(sorted(wl - literals), [], "whitelisted but never emitted by any C source (drift)")

    def test_command_timeout_unknown_cannot_disappear_from_the_incident_record(self):
        from pgrt import incident
        evs = [self._ev(1, "command_sent", 1000), self._ev(2, "command_timeout_unknown", 1200), self._ev(3, "ack_completed_episode", 1300)]   # a LATE ack
        rows = incident.build_ledger(evs)["rows"]
        self.assertEqual([r["level"] for r in rows if r["cmd_seq"] == 7], ["UNKNOWN"])
        rec = incident.build_recovery(evs, rows)
        st = {x["stage"]: x for x in rec["stages"]}
        self.assertEqual(st["unknown_state"]["status"], "OBSERVED"); self.assertGreaterEqual(st["unknown_state"]["count"], 1)

    def _ev(self, seq, what, t):
        return {"schema_version": 2, "seq": seq, "event_type": "MANAGER_COMMAND_EVENT", "run_id": "run_c8", "t_mono_ns": t * 1000000,
                "clock": {"source": "CLOCK_MONOTONIC", "domain": "target"}, "source": {"component": "target:safe_state_manager", "tier": "QNX_TARGET"},
                "payload": {"what": what, "command": "SAFE_STOP", "cmd_seq": 7, "manager_session": self.MS, "implies_safety_state": False}}


class TestComponent8KeyClassAndAuthentication(unittest.TestCase):
    """A TEST key can authenticate a probe for exercising the workflow; it can never authenticate production evidence.
    HMAC verification proves possession of a key by the signer, NOT that any physical action happened."""
    def _setup(self, cls):
        import io, contextlib
        from pgrt import probe_binding as pb
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d, ignore_errors=True)
        kf = os.path.join(d, "k.key"); led = os.path.join(d, "ledger.jsonl")
        with contextlib.redirect_stdout(io.StringIO()): self.assertEqual(pb.main(["keygen", kf, cls]), 0)
        key = pb.load_key(kf); nonce = pb.issue_challenge(led); uname = "QNX noname 8.0.0"
        probe = {"tier": "QNX_TARGET", "uname": uname, "target_name": "qnx-vm", "binding": pb.sign_probe(key, "sessK", nonce, uname, "qnx-vm")}
        self.assertTrue(pb.consume_nonce(led, nonce, "run_k")[0])
        return pb, kf, key, led, probe

    def test_test_key_authenticates_but_is_never_production(self):
        pb, kf, key, led, probe = self._setup("TEST")
        self.assertEqual(pb.load_key_class(kf, key), "TEST")
        b = pb.evaluate_binding(probe, {"sessK"}, "run_k", key=key, ledger_path=led, key_class=pb.load_key_class(kf, key))
        self.assertTrue(b["authenticated"]); self.assertFalse(b["production_authenticated"]); self.assertEqual(b["key_class"], "TEST")
        self.assertTrue(any("NOT production" in r for r in b["reasons"]))

    def test_production_class_key_is_reported_as_production_authenticated(self):
        pb, kf, key, led, probe = self._setup("PRODUCTION")
        b = pb.evaluate_binding(probe, {"sessK"}, "run_k", key=key, ledger_path=led, key_class=pb.load_key_class(kf, key))
        self.assertTrue(b["production_authenticated"]); self.assertEqual(b["key_class"], "PRODUCTION")

    def test_unknown_class_never_counts_as_production(self):
        pb, kf, key, led, probe = self._setup("PRODUCTION")
        os.remove(kf + ".meta.json")                                                    # no sidecar -> UNKNOWN
        self.assertEqual(pb.load_key_class(kf, key), "UNKNOWN")
        b = pb.evaluate_binding(probe, {"sessK"}, "run_k", key=key, ledger_path=led, key_class=pb.load_key_class(kf, key))
        self.assertTrue(b["authenticated"]); self.assertFalse(b["production_authenticated"])
        with open(kf + ".meta.json", "w") as f: json.dump({"kid": "deadbeef", "class": "PRODUCTION"}, f)   # sidecar of another key
        self.assertEqual(pb.load_key_class(kf, key), "UNKNOWN")
        with open(kf + ".meta.json", "w") as f: json.dump({"kid": pb.key_id(key), "class": "ROOT"}, f)
        self.assertEqual(pb.load_key_class(kf, key), "UNKNOWN")

    def test_no_key_is_none_and_unsigned_claim_is_unauthenticated(self):
        from pgrt import probe_binding as pb
        b = pb.evaluate_binding({"tier": "QNX_TARGET", "uname": "QNX x", "target_name": "t"}, {"s"}, "r", key=None)
        self.assertFalse(b["authenticated"]); self.assertFalse(b["production_authenticated"]); self.assertEqual(b["key_class"], "NONE")

    def test_wrong_key_wrong_session_and_replay_still_fail_with_class(self):
        pb, kf, key, led, probe = self._setup("PRODUCTION")
        for kw in ({"key": b"x" * 32}, ):
            self.assertFalse(pb.evaluate_binding(probe, {"sessK"}, "run_k", ledger_path=led, key_class="PRODUCTION", **kw)["production_authenticated"])
        self.assertFalse(pb.evaluate_binding(probe, {"other"}, "run_k", key=key, ledger_path=led, key_class="PRODUCTION")["production_authenticated"])
        self.assertFalse(pb.evaluate_binding(probe, {"sessK"}, "run_other", key=key, ledger_path=led, key_class="PRODUCTION")["production_authenticated"])


class TestComponent8VerifierProductionGate(Base):
    """Verifier plumbing for the production gate.  The probe-binding RESULT is injected (clearly a stand-in); the bundle,
    manifest and verifier are real.  The QNX tier here comes from a test double and is NOT QNX evidence."""
    def _qnx_bundle(self):
        t = dict(self.host_t); t["q"] = qnx_target(self.tmp)
        rd, s = self.run_profile("q", t, ["safe_stop_resume"], transport=FakeQnx(os.path.join(self.tmp, "guest")))
        return rd, os.path.dirname(rd)

    def _verify(self, rd, root, binding, **kw):
        from unittest import mock
        from pgrt import probe_binding as pb
        with mock.patch.object(pb, "evaluate_binding", return_value=binding):
            return ev.verify_report(rd, root, probe_key=b"k" * 32, probe_key_class=kw.pop("cls", "TEST"), **kw)

    def test_test_key_authenticated_claim_fails_the_production_requirement(self):
        rd, root = self._qnx_bundle()
        tb = {"state": "VERIFIED", "authenticated": True, "production_authenticated": False, "key_class": "TEST", "reasons": []}
        ok = self._verify(rd, root, tb)
        self.assertEqual(ok["authentication_class"], "NON_PRODUCTION_KEY"); self.assertFalse(ok["production_authenticated"])
        bad = self._verify(rd, root, tb, require_production_key=True)
        self.assertEqual(bad["status"], "INVALID"); self.assertTrue(any("PRODUCTION-class key" in p for p in bad["problems"]))
        self.assertIsNone(bad["verified_tier"])

    def test_production_key_passes_the_gate_but_authenticates_identity_only(self):
        rd, root = self._qnx_bundle()
        pbind = {"state": "VERIFIED", "authenticated": True, "production_authenticated": True, "key_class": "PRODUCTION", "reasons": []}
        r = self._verify(rd, root, pbind, require_production_key=True, cls="PRODUCTION")
        self.assertEqual(r["status"], "VERIFIED"); self.assertEqual(r["authentication_class"], "PRODUCTION_KEY")

    def test_summary_claiming_production_class_needs_a_production_key(self):
        rd, root = self._qnx_bundle(); rid = os.path.basename(rd)
        sp = os.path.join(rd, "summary.json"); sm = read_json(sp); sm["evidence_class"] = "PRODUCTION"; write_json(sp, sm); ev.write_manifest(rd, rid, "QNX_TARGET")
        tb = {"state": "VERIFIED", "authenticated": True, "production_authenticated": False, "key_class": "TEST", "reasons": []}
        self.assertEqual(self._verify(rd, root, tb)["status"], "INVALID")

    def test_unauthenticated_qnx_claim_is_never_verified_tier(self):
        rd, root = self._qnx_bundle()
        r = ev.verify_report(rd, root)                       # no key in this environment
        self.assertFalse(r["target_binding"]["authenticated"]); self.assertIsNone(r["verified_tier"]); self.assertEqual(r["authentication_class"], "NONE")

    def test_summary_without_run_id_or_with_foreign_manifest_run_id_is_invalid(self):
        rd, root = self._qnx_bundle(); rid = os.path.basename(rd)
        sp = os.path.join(rd, "summary.json"); sm = read_json(sp)
        m = ev.write_manifest(rd, "run_SOMEONE_ELSE", "QNX_TARGET")
        r = ev.verify_report(rd, root); self.assertEqual(r["status"], "INVALID"); self.assertTrue(any("manifest run_id" in p for p in r["problems"]))
        ev.write_manifest(rd, rid, "QNX_TARGET")
        del sm["run_id"]; write_json(sp, sm); ev.write_manifest(rd, rid, "QNX_TARGET")
        r = ev.verify_report(rd, root); self.assertEqual(r["status"], "INVALID"); self.assertTrue(any("no run_id" in p for p in r["problems"]))

    def test_clean_removal_of_trailing_events_with_a_refreshed_manifest_is_a_known_limit(self):
        """DOCUMENTED LIMIT (not a pass): removing whole trailing event lines and regenerating the manifest keeps seq 1..N contiguous.
        The verifier cannot detect this without an external anchor; the run's own summary event count is the cross-check."""
        rd, root = self._qnx_bundle(); rid = os.path.basename(rd)
        p = os.path.join(rd, "events", "events.jsonl")
        with open(p, encoding="utf-8") as f: lines = f.read().splitlines(True)
        n_before = len(lines)
        with open(p, "w", encoding="utf-8", newline="\n") as f: f.writelines(lines[:-1])
        ev.write_manifest(rd, rid, "QNX_TARGET")
        r = ev.verify_report(rd, root)
        self.assertEqual(r["events_checked"], n_before - 1)
        self.assertFalse(r["target_binding"]["authenticated"])      # whatever the status, no authentication was granted


class TestComponent11FourArmClosure(FourArmContractTests):
    """Component 11 closure (host/source level).  NOT Godot execution, NOT physical HIL.  Inherits the existing four-arm fixtures; the
    inherited tests are re-run here on purpose (nothing is dropped) and only NEW tests are added below."""
    def _v(self, **mut):
        from pgrt import four_arm as FA
        pl = self._payload()
        for k, v in mut.items(): pl[k] = v
        return FA.validate_payload(pl)
    def test_baseline_payload_is_valid(self):
        self.assertEqual(self._v(), [])
    def test_physical_claim_is_rejected_in_every_form(self):
        self.assertTrue(self._v(provenance="PHYSICAL")); self.assertTrue(self._v(physical=True)); self.assertTrue(self._v(simulated=False))
        self.assertTrue(self._v(provenance="PHYSICAL_INDEPENDENT_MEASUREMENT"))
    def test_partial_or_misordered_zones_never_become_arm_state(self):
        from pgrt import four_arm as FA
        z = self._zones()
        for bad in (z[:3], z + [z[0]], [z[1], z[0], z[2], z[3]], [], None, "x"):
            self.assertTrue(self._v(zones=bad), repr(bad)[:40])
    def test_lane_and_cargo_ids_must_match_counts_and_capacity(self):
        z = self._zones(); z[0]["lane_len"] = 9; self.assertTrue(self._v(zones=z))
        z = self._zones(); z[1]["amr_cargo"] = 7; self.assertTrue(self._v(zones=z))
        z = self._zones(); z[2]["lane_len"] = 1; z[2]["lane_ids"] = []; self.assertTrue(self._v(zones=z))
    def test_safety_authority_flag_is_never_true(self):
        self.assertTrue(self._v(implies_safety_state=True))
    def test_value_bearing_record_needs_session_and_revision(self):
        self.assertTrue(self._v(cell_session="")); self.assertTrue(self._v(snapshot_rev=0)); self.assertTrue(self._v(snapshot_rev=True))
    def test_unknown_step_or_amr_name_is_invalid_not_idle(self):
        z = self._zones(); z[0]["step"] = "WHATEVER"; self.assertTrue(self._v(zones=z))
        z = self._zones(); z[0]["amr_state"] = "FLYING"; self.assertTrue(self._v(zones=z))
    def test_non_value_statuses_carry_no_zone_values(self):
        for st in ("INVALID", "QUERY_FAILED", "UNSUPPORTED_LEGACY_CELL", "UNAVAILABLE_SOURCE", "NOT_POLLED", "NOT_RECORDED"):
            self.assertTrue(self._v(status=st), "status %s with zones must be rejected" % st)
    def test_scalar_step_is_never_the_source_of_arm_state(self):
        from pgrt import four_arm as FA
        pl = self._payload(legacy_step="ROBOT_GRIP", steps=("IDLE", "IDLE", "IDLE", "IDLE"))       # scalar says GRIP, no arm is gripping
        self.assertEqual(FA.legacy_consistency(pl)["status"], "CONTRADICTION")                    # reported, and the arm values stay as observed
        self.assertTrue(all(z["step"] == "IDLE" for z in pl["zones"]))
    def test_godot_sources_do_not_derive_arm_state_from_sorting_step(self):
        import glob, re
        hits = []
        for f in glob.glob(os.path.join(REPO, "godot", "**", "*.gd"), recursive=True):
            if os.sep + "tests" + os.sep in f: continue
            for n, ln in enumerate(open(f, encoding="utf-8", errors="replace"), 1):
                if re.search(r"\barm\w*\s*(=|:=).*\b(sorting_step|sort_step)\b", ln): hits.append("%s:%d" % (os.path.relpath(f, REPO), n))
        self.assertEqual(hits, [], "arm state must come from the four_arm block, never from the scalar sort step")
    def test_godot_has_no_protective_command_surface(self):
        import glob, re
        pat = re.compile(r"(send_safe_stop|send_resume|\bMsgSend\s*\(|put_(?:string|data|utf8_string)\s*\(.*(?:SAFE_STOP|RESUME|PROTECT))")   # command-sending constructs only; display labels are not calls
        hits = []
        for f in glob.glob(os.path.join(REPO, "godot", "**", "*.gd"), recursive=True):
            if os.sep + "tests" + os.sep in f: continue
            for n, ln in enumerate(open(f, encoding="utf-8", errors="replace"), 1):
                if ln.lstrip().startswith("#"): continue
                if pat.search(ln): hits.append("%s:%d: %s" % (os.path.relpath(f, REPO), n, ln.strip()[:80]))
        self.assertEqual(hits, [], "visualisation/replay code must not send protective commands")
    def test_godot_headless_runtime_is_blocked_without_godot(self):
        import shutil as _sh
        if _sh.which("godot") or _sh.which("godot4"): self.skipTest("Godot present: run the real headless tests instead (see godot/tests)")
        self.assertIsNone(_sh.which("godot"))          # recorded explicitly: Godot runtime tests are BLOCKED here, never faked
    def test_physical_hil_is_blocked_no_rig_evidence_in_tree(self):
        import glob
        rigs = glob.glob(os.path.join(REPO, "evidence", "**", "hil*zero*motion*.json"), recursive=True)
        self.assertEqual(rigs, [], "a physical HIL measurement file exists: review it with tool/hil_gate.py (this test asserts only that none is silently assumed)")


if __name__ == "__main__": unittest.main(verbosity=2)
