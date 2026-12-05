#!/usr/bin/env python3
"""Focused tests for tool/hv_observer_guest_check.py - the tool reports facts and never decides or writes."""
import copy, hashlib, json, os, shutil, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(__file__))
import hv_observer_guest_check as G
def fake_sdp(vdevs=("virtio-blk", "virtio-console", "shmem"), template="load ifs.bin\n", docs=None):
    d = tempfile.mkdtemp(); dll = os.path.join(d, "target", "qnx", "x86_64", "lib", "dll"); os.makedirs(dll)
    for v in vdevs: open(os.path.join(dll, "vdev-%s.so" % v), "w").close()
    inp = os.path.join(d, "host", "common", "mkqnximage", "inputs"); os.makedirs(inp); open(os.path.join(inp, "qvmconf-x86_64"), "w").write(template)
    if docs is not None:
        dd = os.path.join(d, "docs", "hypervisor"); os.makedirs(dd); open(os.path.join(dd, "guests.html"), "w").write(docs)
    return d
class T(unittest.TestCase):
    def st(self, r, i): return next(q["status"] for q in r["requirements"] if q["id"] == i)
    def test_without_sdp_nothing_is_established_and_nothing_is_decided(self):
        r = G.run("X", sdp_arg="/nonexistent/sdp")
        self.assertEqual(r["compatibility"], "NOT_ESTABLISHED"); self.assertEqual(r["guest_os_decision"], "NOT_MADE_BY_THIS_TOOL")
        self.assertTrue(self.st(r, "R1").startswith("NOT_CHECKABLE"))
    def test_tool_never_writes_the_model(self):
        before = G.sha(G.MODEL); G.run("X"); self.assertEqual(G.sha(G.MODEL), before)
    def test_missing_display_vdev_is_reported_missing(self):
        d = fake_sdp(); self.addCleanup(shutil.rmtree, d); self.assertEqual(self.st(G.run("X", d), "R4"), "MISSING")
    def test_display_vdev_present_is_found(self):
        d = fake_sdp(vdevs=("virtio-gpu", "virtio-blk")); self.addCleanup(shutil.rmtree, d); self.assertEqual(self.st(G.run("X", d), "R4"), "FOUND")
    def test_linux_boot_words_in_vendor_template_are_found_but_not_a_decision(self):
        d = fake_sdp(template="load vmlinuz\ninitrd x\n"); self.addCleanup(shutil.rmtree, d); r = G.run("X", d)
        self.assertEqual(self.st(r, "R2"), "FOUND"); self.assertEqual(r["guest_os_decision"], "NOT_MADE_BY_THIS_TOOL")
    def test_docs_text_is_flagged_for_human_reading_never_as_supported(self):
        d = fake_sdp(docs="<p>Linux guest notes</p>"); self.addCleanup(shutil.rmtree, d); r = G.run("X", d)
        self.assertEqual(self.st(r, "R1"), "FOUND_TEXT_NEEDS_HUMAN_READING"); self.assertNotIn("SUPPORTED", r["compatibility"].replace("EVIDENCE_COMPLETE_PENDING_OWNER_DECISION", ""))
    def test_current_observer_has_no_block_device_and_a_qnx_ifs_loader(self):
        r = G.run("X", "/nonexistent"); self.assertEqual(self.st(r, "R3"), "NOT_GRANTED"); self.assertEqual(self.st(r, "R7"), "MISMATCH")
    def test_transport_is_undecided(self): self.assertEqual(self.st(G.run("X", "/nonexistent"), "R6"), "UNDECIDED")
    def test_observer_is_non_authoritative_in_the_shipped_model(self): self.assertEqual(self.st(G.run("X", "/nonexistent"), "R5"), "OK")
    def test_authority_violation_is_detected(self):
        m = json.load(open(G.MODEL)); m = copy.deepcopy(m)
        for v in m["vms"]:
            if v["id"] == "vm2_observer": v["protective_authority"] = True
        t = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False); json.dump(m, t); t.close(); self.addCleanup(os.unlink, t.name)
        self.assertEqual(self.st(G.run("X", "/nonexistent", t.name), "R5"), "VIOLATION_OR_UNVERIFIED")
    def test_reverse_path_or_net_vdev_is_a_violation(self):
        m = json.load(open(G.MODEL))
        for c in m["channels"]: c["reverse_path"] = "control"
        t = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False); json.dump(m, t); t.close(); self.addCleanup(os.unlink, t.name)
        self.assertEqual(self.st(G.run("X", "/nonexistent", t.name), "R5"), "VIOLATION_OR_UNVERIFIED")
    def test_vdev_inventory_is_filtered_by_target_arch_not_unioned(self):
        """A vdev that only exists for aarch64le must not count as installed for an x86_64 VM.
        (Regression: the first version unioned every architecture, so pl011/wdt-sp805 appeared on x86_64.)"""
        d = tempfile.mkdtemp(); self.addCleanup(shutil.rmtree, d)
        for arch, names in (("x86_64", ("virtio-console", "8259")), ("aarch64le", ("pl011", "wdt-sp805"))):
            dll = os.path.join(d, "target", "qnx", arch, "lib", "dll"); os.makedirs(dll)
            for n in names: open(os.path.join(dll, "vdev-%s.so" % n), "w").close()
        sf = G.sdp_facts(d, "x86_64")
        self.assertEqual(sf["vdev_kinds"], ["8259", "virtio-console"]); self.assertEqual(sf["vdev_arch"], "x86_64")
        self.assertNotIn("pl011", sf["vdev_kinds"])
        self.assertIn("pl011", G.sdp_facts(d, None)["vdev_kinds"])   # unfiltered still unions, but says so
    def test_explicit_sdp_path_is_authoritative_and_never_falls_back(self):
        """--sdp /nonexistent must mean 'no SDP', not 'quietly use ~/qnx800'.
        (Regression: the fallback made this suite pass only on hosts that had no SDP.)"""
        self.assertIsNone(G.find_sdp("/nonexistent/sdp"))
if __name__ == "__main__": unittest.main()
