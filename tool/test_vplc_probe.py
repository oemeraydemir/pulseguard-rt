#!/usr/bin/env python3
"""Tests for the Virtual PLC wire probe, the guest-result classifier and the qcc build script's guard rails.

EVIDENCE CLASS: SIMULATION (host).  The probe must PASS against the real server and FAIL against deliberately broken servers; the classifier must
never turn a host run into QNX evidence.  POSIX sockets are required for the server/probe tests (Linux, macOS, MSYS2, QNX); elsewhere they skip loudly.
"""
import json, os, shutil, signal, subprocess, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import check_vplc_guest_result as cg  # noqa: E402

CC = shutil.which("gcc") or shutil.which("cc")
SRC = os.path.join(HERE, "..", "src")
PROBE = os.path.join(HERE, "t_vplc_wire_probe.c")
FLAGS = ["-std=c99", "-pedantic", "-O1", "-Wall", "-Wextra"]


def build(workdir, mutate=None):
    """Copy src/ into workdir, optionally apply one source mutation, build server + probe.  Returns (server_exe, probe_exe) or raises."""
    s = os.path.join(workdir, "src"); t = os.path.join(workdir, "tool")
    os.makedirs(s); os.makedirs(t)
    for f in ("virtual_plc.c", "vplc_core.h"):
        shutil.copy(os.path.join(SRC, f), s)
    shutil.copy(PROBE, t)
    if mutate:
        for fn, old, new in mutate:
            p = os.path.join(s, fn)
            txt = open(p).read()
            assert old in txt, old
            open(p, "w").write(txt.replace(old, new, 1))
    srv, prb = os.path.join(workdir, "srv"), os.path.join(workdir, "probe")
    for out, src in ((srv, os.path.join(s, "virtual_plc.c")), (prb, os.path.join(t, "t_vplc_wire_probe.c"))):
        r = subprocess.run([CC, *FLAGS, "-w" if mutate else "-Werror", "-o", out, src], capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(r.stderr)
    return srv, prb


def run_probe(srv, prb, jpath=None):
    p = subprocess.Popen([srv, "--port", "0", "--hb-ms", "150"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        port = int(p.stdout.readline().split("127.0.0.1:")[1].split()[0])
        args = [prb, "--port", str(port), "--hb-ms", "150"] + (["--json", jpath] if jpath else [])
        r = subprocess.run(args, capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout
    finally:
        p.send_signal(signal.SIGTERM)
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
        p.stdout.close(); p.stderr.close()


@unittest.skipUnless(CC and os.name == "posix", "needs a C compiler and POSIX sockets")
class ProbeAgainstServers(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, self.d)

    def test_probe_passes_against_the_real_server_and_is_classified_host_only(self):
        srv, prb = build(self.d)
        j = os.path.join(self.d, "res.json")
        rc, out = run_probe(srv, prb, j)
        self.assertEqual(rc, 0, out)
        self.assertIn("PROBE_RESULT PASS checks=12 failed=0", out)
        with open(j) as fh:
            v, why = cg.classify(json.load(fh))
        self.assertEqual(v, "HOST_ONLY", why)                      # a Linux run is never QNX evidence

    def _broken(self, fn, old, new, must_fail):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        srv, prb = build(d, [(fn, old, new)])
        rc, out = run_probe(srv, prb)
        self.assertEqual(rc, 1, "probe did not notice the defect:\n" + out)
        for name in must_fail:
            self.assertIn("FAIL " + name, out)

    def test_probe_detects_a_server_that_never_scans(self):
        self._broken("virtual_plc.c", "vplc_step(&plc, now);", "", ["command accepted, arm 2 BUSY then DONE"])

    def test_probe_detects_a_disabled_heartbeat_watchdog(self):
        self._broken("vplc_core.h", "if (!vplc_hb_fresh(p, now) && vplc_hb_ref(p, &r)) p->faults |= VPLC_F_HB;", "(void)r;",
                     ["heartbeat loss -> FAULT, HB_TIMEOUT latched, motion output 0"])

    def test_probe_detects_motion_output_left_energised(self):
        self._broken("vplc_core.h", "p->inp[VPLC_I_MOTION] = p->state == VPLC_ST_RUN ? 1 : 0;", "p->inp[VPLC_I_MOTION] = 1;",
                     ["heartbeat loss -> FAULT, HB_TIMEOUT latched, motion output 0"])

    def test_probe_detects_a_reset_that_ignores_the_cause(self):
        self._broken("vplc_core.h", "cause_gone = !h[VPLC_H_SAFE] && !(p->faults & VPLC_F_SENSOR) && vplc_hb_fresh(p, now) && vplc_comms_fresh(p, now);",
                     "cause_gone = 1;", ["reset refused while the heartbeat is missing"])

    def test_probe_detects_automatic_recovery(self):
        self._broken("vplc_core.h", "    if (h[VPLC_H_SAFE] && p->state == VPLC_ST_RUN) p->state = VPLC_ST_STOPPED;",
                     "    if (p->state == VPLC_ST_FAULT && vplc_hb_fresh(p, now)) { p->state = VPLC_ST_RUN; p->faults = 0; }\n    if (h[VPLC_H_SAFE] && p->state == VPLC_ST_RUN) p->state = VPLC_ST_STOPPED;",
                     ["heartbeat returning does not restart motion by itself"])

    def test_probe_detects_stale_commands_being_accepted(self):
        self._broken("vplc_core.h", "if (diff == 0 || diff >= 0x8000u) ack = VPLC_ACK_STALE;", "if (0) ack = VPLC_ACK_STALE;", ["older sequence is stale and no arm moves"])

    def test_probe_reports_connection_failure_with_exit_2(self):
        srv, prb = build(self.d)
        r = subprocess.run([prb, "--port", "1", "--hb-ms", "150"], capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 2)


class Classifier(unittest.TestCase):
    def good(self, sysname="QNX"):
        log = [{"pass": True, "text": "c%d" % i} for i in range(12)]
        return {"schema": "pulseguard.vplc_probe/1", "evidence_class": "VIRTUAL_PLC_SYNTHETIC", "result": "PASS", "checks": 12, "failed": 0,
                "uname": {"sysname": sysname, "release": "8.0.0", "machine": "x86_64"}, "log": log}

    def test_only_a_passing_run_on_qnx_counts_as_qnx_evidence(self):
        self.assertEqual(cg.classify(self.good("QNX"))[0], "QNX_GUEST_OBSERVED")
        for other in ("Linux", "Darwin", "", "qnx", "QNX-like"):
            self.assertEqual(cg.classify(self.good(other))[0], "HOST_ONLY", other)

    def test_failures_and_ill_formed_files_never_count(self):
        d = self.good(); d["result"] = "FAIL"; d["failed"] = 1
        self.assertEqual(cg.classify(d)[0], "FAILED")
        d = self.good(); d["log"][3]["pass"] = False
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = self.good(); d["checks"] = 5; d["log"] = d["log"][:5]
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = self.good(); d["evidence_class"] = "PHYSICAL"
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = self.good(); del d["uname"]
        self.assertEqual(cg.classify(d)[0], "INVALID")
        d = self.good(); d["schema"] = "x"
        self.assertEqual(cg.classify(d)[0], "INVALID")
        self.assertEqual(cg.classify([])[0], "INVALID")

    def test_cli_exit_codes(self):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        for name, doc, rc in (("q.json", self.good("QNX"), 0), ("h.json", self.good("Linux"), 1)):
            p = os.path.join(d, name)
            with open(p, "w") as fh:
                json.dump(doc, fh)
            self.assertEqual(subprocess.run([sys.executable, os.path.join(HERE, "check_vplc_guest_result.py"), p], capture_output=True).returncode, rc)
        self.assertEqual(subprocess.run([sys.executable, os.path.join(HERE, "check_vplc_guest_result.py"), os.path.join(d, "none.json")], capture_output=True).returncode, 2)

class Binding(unittest.TestCase):
    H1, H2 = "a" * 64, "b" * 64

    def mk(self, built, guest):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        if built is not None:
            with open(os.path.join(d, "SHA256SUMS.txt"), "w") as fh:
                fh.write(built)
        if guest is not None:
            with open(os.path.join(d, "vplc_guest_hashes.txt"), "w") as fh:
                fh.write(guest)
        return d

    def test_bound_when_the_guest_ran_exactly_what_was_built(self):
        d = self.mk("%s *virtual_plc\n%s *t_vplc_wire_probe\n" % (self.H1, self.H2), "%s  virtual_plc\n%s  t_vplc_wire_probe\n" % (self.H1, self.H2))
        self.assertEqual(cg.binding(d)[0], "BOUND")

    def test_mismatch_when_the_guest_binary_differs(self):
        d = self.mk("%s *virtual_plc\n%s *t_vplc_wire_probe\n" % (self.H1, self.H2), "%s  virtual_plc\n%s  t_vplc_wire_probe\n" % (self.H1, "c" * 64))
        v, why = cg.binding(d)
        self.assertEqual(v, "MISMATCH"); self.assertIn("t_vplc_wire_probe", why)

    def test_unbound_when_hashes_were_not_recorded(self):
        self.assertEqual(cg.binding(self.mk("%s *virtual_plc\n%s *t_vplc_wire_probe\n" % (self.H1, self.H2), None))[0], "UNBOUND")
        self.assertEqual(cg.binding(self.mk(None, "%s  virtual_plc\n" % self.H1))[0], "UNBOUND")
        self.assertEqual(cg.binding(self.mk("%s *virtual_plc\n" % self.H1, "%s  virtual_plc\n" % self.H1))[0], "UNBOUND")   # t_vplc_wire_probe missing

    def test_cli_require_bound(self):
        good = {"schema": "pulseguard.vplc_probe/1", "evidence_class": "VIRTUAL_PLC_SYNTHETIC", "result": "PASS", "checks": 12, "failed": 0,
                "uname": {"sysname": "QNX", "release": "8.0.0", "machine": "x86pc"}, "log": [{"pass": True, "text": "c"}] * 12}
        d = self.mk("%s *virtual_plc\n%s *t_vplc_wire_probe\n" % (self.H1, self.H2), None)
        with open(os.path.join(d, "r.json"), "w") as fh:
            json.dump(good, fh)
        exe = [sys.executable, os.path.join(HERE, "check_vplc_guest_result.py"), os.path.join(d, "r.json")]
        self.assertEqual(subprocess.run(exe, capture_output=True).returncode, 0)                    # classified, but reported UNBOUND
        r = subprocess.run(exe + ["--require-bound"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 3); self.assertIn("binding UNBOUND", r.stdout)

    @unittest.skipUnless(CC and os.name == "posix" and shutil.which("sha256sum"), "needs gcc, POSIX and sha256sum")
    def test_guest_script_records_the_hashes_it_sees(self):
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        srv, prb = build(d)
        run = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, run)
        shutil.copy(srv, os.path.join(run, "virtual_plc")); shutil.copy(prb, os.path.join(run, "t_vplc_wire_probe"))
        env = dict(os.environ, PORT="15077")
        r = subprocess.run(["sh", os.path.join(HERE, "guest_virtual_plc_check.sh"), run], capture_output=True, text=True, env=env, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        sums = subprocess.run(["sha256sum", "virtual_plc", "t_vplc_wire_probe"], capture_output=True, text=True, cwd=run).stdout
        with open(os.path.join(run, "SHA256SUMS.txt"), "w") as fh:
            fh.write(sums)                                    # what the build script would have written
        self.assertEqual(cg.binding(run)[0], "BOUND")
        with open(os.path.join(run, "vplc_guest_check.json")) as fh:
            result = json.load(fh)
        self.assertEqual(cg.classify(result)[0], "HOST_ONLY")


@unittest.skipUnless(os.name == "posix" and shutil.which("bash"), "needs bash")
class BuildScript(unittest.TestCase):
    def test_refuses_to_run_without_an_sdp_and_says_so(self):
        env = {k: v for k, v in os.environ.items() if k not in ("QNX_BASE", "QNX_HOST", "QNX_TARGET")}
        env["HOME"] = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, env["HOME"])
        r = subprocess.run(["bash", os.path.join(HERE, "build_virtual_plc_qnx.sh")], capture_output=True, text=True, env=env, timeout=20)
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not locate the QNX SDP", r.stderr)

    def test_script_does_not_touch_the_five_process_build_set(self):
        txt = open(os.path.join(HERE, "build_qnx_all.sh")).read()
        self.assertNotIn("virtual_plc", txt.replace("virtual_cell", ""))      # S08 build set stays exactly the five protective processes + clock helper


if __name__ == "__main__":
    unittest.main(verbosity=1)
