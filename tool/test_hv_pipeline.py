#!/usr/bin/env python3
"""Regression tests for component 14 software (tool/hv_static_check.py extensions, tool/hv_pipeline.py, tool/pgrt/hv_envelope.py).
HOST ONLY.  The 'fake qvm' used below is a TEST DOUBLE written into a temp dir by the tests; it is never shipped, never used by the
orchestrator, and nothing here is QNX Hypervisor evidence.  Run: python3 tool/test_hv_pipeline.py"""
import copy, json, os, shutil, stat, subprocess, sys, tempfile, textwrap, time, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, ".."))
import hv_static_check as sc          # noqa: E402
import hv_pipeline as hp              # noqa: E402
from pgrt import hv_envelope as env   # noqa: E402

BASE = json.load(open(sc.DEFAULT, encoding="utf-8"))
POSIX = os.name != "nt"


def model():
    return copy.deepcopy(BASE)


# The shipped model is a DELIVERABLE whose state legitimately changes: once the owner approves an allocation it carries those
# values.  Tests that need "an unallocated model" therefore must not deep-copy the repository's current state - doing so made
# them pass or fail depending on whether an allocation had been approved.  This builds the unallocated baseline explicitly.
_UNALLOC = ("vcpus", "vcpu_affinity", "memory", "devices", "qvm_config_ref", "qvm_config_sha256",
            "guest_image_ref", "guest_image_sha256", "launch", "readiness")


def bare_model():
    """An explicitly UNALLOCATED model: allocation fields cleared, owner decisions dropped, stage back at H0."""
    m = copy.deepcopy(BASE)
    for v in m["vms"]:
        for k in _UNALLOC:
            v[k] = None
        v.pop("guest_image_build", None)
        if v.get("role") == "observer_hmi_guest":
            v["guest_os"] = None
    p = m["platform"]
    for k in ("host_cpus", "host_memory_mib", "host_reserved_memory_mib", "hardware", "bsp", "licence"):
        p[k] = None
    p.pop("owner_decisions", None)
    m["stage"], m["stage_evidence"] = "H0", None
    m["authorized_isolated"] = False
    for c in m.get("channels") or []:
        c["transport"] = None
        c.pop("message", None)
        c.pop("envelope", None)
        c.pop("transport_evidence_ref", None)
    return m


def alloc(m, vm, **kw):
    for v in m["vms"]:
        if v["id"] == vm: v.update(kw)
    return m


class StaticRegression(unittest.TestCase):
    """Existing behaviour must be preserved."""
    def test_shipped_model_consistent_and_still_blocked(self):
        r = sc.check(model())
        self.assertEqual(r["model"], "CONSISTENT"); self.assertTrue(r["prerequisites_missing"]); self.assertIn("BLOCKED", r["hypervisor_runtime"])
        self.assertEqual(len(r["model_sha256"]), 64)
    def test_two_protective_authorities_rejected(self):
        m = model(); m["vms"][1]["protective_authority"] = True
        self.assertTrue(any("exactly one" in e for e in sc.check(m)["errors"]))
    def test_authority_must_be_safety_guest(self):
        m = model(); m["vms"][0]["protective_authority"] = False; m["vms"][1]["protective_authority"] = True
        self.assertEqual(sc.check(m)["model"], "INCONSISTENT")
    def test_safety_guest_dependency_on_observer_rejected(self):
        m = model(); m["vms"][0]["depends_on"] = ["vm2_observer"]
        self.assertTrue(any("must not depend" in e for e in sc.check(m)["errors"]))
    def test_dependency_cycle_rejected(self):
        m = model(); m["vms"][1]["depends_on"] = ["vm3_dev_sim"]; m["vms"][2]["depends_on"] = ["vm2_observer"]
        self.assertTrue(any("cycle" in e for e in sc.check(m)["errors"]))
    def test_channel_into_safety_guest_and_reverse_path_rejected(self):
        m = model(); m["channels"][0]["to"] = "vm1_safety"; m["channels"][0]["from"] = "vm2_observer"
        self.assertTrue(any("INTO the safety guest" in e for e in sc.check(m)["errors"]))
        m = model(); m["channels"][0]["reverse_path"] = "control"
        self.assertTrue(any("reverse_path" in e for e in sc.check(m)["errors"]))
    def test_h0_must_not_carry_evidence_or_authorization(self):
        m = model(); m["stage_evidence"] = ["run_x"]
        self.assertTrue(any("stage_evidence" in e for e in sc.check(m)["errors"]))
        m = model(); m["authorized_isolated"] = True
        self.assertTrue(any("authorized_isolated" in e for e in sc.check(m)["errors"]))
    def test_duplicate_vm_ids_rejected(self):
        m = model(); m["vms"][2]["id"] = "vm2_observer"
        self.assertTrue(any("duplicate" in e for e in sc.check(m)["errors"]))
    def test_stage_above_h0_requires_allocations(self):
        m = bare_model(); m["stage"] = "H1"; m["stage_evidence"] = ["r"]
        self.assertTrue(any("requires vm1_safety to define" in e for e in sc.check(m)["errors"]))


class StaticNewRules(unittest.TestCase):
    def good(self):
        m = bare_model()
        m["platform"].update(host_cpus=4, host_memory_mib=4096, host_reserved_memory_mib=512)
        alloc(m, "vm1_safety", vcpus=2, vcpu_affinity=[0, 1], memory={"size_mib": 1024, "base": 0x80000000}, devices=[{"id": "uartA", "kind": "serial"}])
        alloc(m, "vm2_observer", vcpus=1, vcpu_affinity=[2], memory={"size_mib": 1024, "base": 0xC0000000}, devices=[{"id": "uartB", "kind": "serial"}])
        return m
    def test_valid_allocation_has_no_errors(self):
        self.assertEqual(sc.check(self.good())["errors"], [])
    def test_cpu_shared_between_safety_and_observer(self):
        m = self.good(); alloc(m, "vm2_observer", vcpu_affinity=[1])
        self.assertTrue(any("host cpu 1" in e for e in sc.check(m)["errors"]))
    def test_affinity_length_duplicates_and_range(self):
        m = self.good(); alloc(m, "vm1_safety", vcpu_affinity=[0])
        self.assertTrue(any("length" in e for e in sc.check(m)["errors"]))
        m = self.good(); alloc(m, "vm1_safety", vcpu_affinity=[0, 0])
        self.assertTrue(any("duplicate" in e for e in sc.check(m)["errors"]))
        m = self.good(); alloc(m, "vm1_safety", vcpu_affinity=[0, 9])
        self.assertTrue(any("outside platform.host_cpus" in e for e in sc.check(m)["errors"]))
    def test_memory_overlap_and_overcommit(self):
        m = self.good(); alloc(m, "vm2_observer", memory={"size_mib": 1024, "base": 0x80000000 + 1048576})
        self.assertTrue(any("overlaps" in e for e in sc.check(m)["errors"]))
        m = self.good(); alloc(m, "vm2_observer", memory={"size_mib": 4000, "base": None})
        self.assertTrue(any("exceeds platform.host_memory_mib" in e for e in sc.check(m)["errors"]))
    def test_device_assigned_to_two_guests(self):
        m = self.good(); alloc(m, "vm2_observer", devices=[{"id": "uartA", "kind": "serial"}])
        self.assertTrue(any("device uartA" in e for e in sc.check(m)["errors"]))
    def test_enabled_vm_depending_on_disabled_vm(self):
        m = self.good(); alloc(m, "vm2_observer", depends_on=["vm3_dev_sim"])
        self.assertTrue(any("depends on disabled" in e for e in sc.check(m)["errors"]))
    def test_bad_field_types(self):
        m = self.good(); alloc(m, "vm1_safety", vcpus=0)
        self.assertTrue(any("vcpus" in e for e in sc.check(m)["errors"]))
        m = self.good(); alloc(m, "vm1_safety", memory={"size_mib": "big"})
        self.assertTrue(any("memory must be" in e for e in sc.check(m)["errors"]))
    def test_artifact_hash_binding_stale_missing_unbound(self):
        with tempfile.TemporaryDirectory() as t:
            fp = os.path.join(t, "a.img"); open(fp, "wb").write(b"image-v1")
            m = self.good(); alloc(m, "vm1_safety", guest_image_ref="a.img", guest_image_sha256=sc._sha256_file(fp))
            self.assertEqual(sc.check(m, t)["errors"], [])
            open(fp, "wb").write(b"image-v2")                                                    # artifact changed after the hash was recorded
            self.assertTrue(any("STALE" in e for e in sc.check(m, t)["errors"]))
            os.remove(fp)
            self.assertTrue(any("missing" in e for e in sc.check(m, t)["errors"]))
            alloc(m, "vm1_safety", guest_image_sha256=None)
            self.assertTrue(any("set together" in e for e in sc.check(m, t)["errors"]))
    def test_channel_transport_needs_message_spec_and_evidence_ref(self):
        m = self.good(); m["channels"][0]["transport"] = "documented_mechanism"
        e = sc.check(m)["errors"]
        self.assertTrue(any("message" in x for x in e) and any("transport_evidence_ref" in x for x in e))
        m["channels"][0].update(message={"version": 1, "max_len": 256}, transport_evidence_ref="installed-docs:section-x")
        self.assertEqual(sc.check(m)["errors"], [])
    def test_readiness_and_build_recipe_shape(self):
        m = self.good(); alloc(m, "vm1_safety", readiness={"boot_marker": "", "service_marker": "x", "timeout_s": 5})
        self.assertTrue(any("readiness" in e for e in sc.check(m)["errors"]))
        m = self.good(); alloc(m, "vm1_safety", guest_image_build={"command": [], "output": "x"})
        self.assertTrue(any("guest_image_build" in e for e in sc.check(m)["errors"]))


class Envelope(unittest.TestCase):
    def rx(self): return env.EnvelopeReceiver("safety_evidence_to_observer", 1, 64, {1, 2}, stale_after_ms=1000)
    def msg(self, seq, **kw):
        a = dict(channel_id="safety_evidence_to_observer", version=1, seq=seq, clock_id=3, mtype=1, payload=b"abc"); a.update(kw)
        return env.encode(**a)
    def test_sequence_ok_duplicate_gap_stale(self):
        r = self.rx()
        self.assertEqual(r.feed(self.msg(10), 0)["status"], "OK")
        self.assertEqual(r.feed(self.msg(10), 1)["status"], "DUPLICATE")
        x = r.feed(self.msg(13), 2); self.assertEqual((x["status"], x["missing"]), ("GAP_ACCEPTED", 2))
        self.assertEqual(r.feed(self.msg(11), 3)["status"], "STALE_SEQ")
        self.assertEqual(r.gaps, 2)
    def test_sequence_wraparound(self):
        r = self.rx(); r.feed(self.msg(0xFFFFFFFF), 0)
        self.assertEqual(r.feed(self.msg(0), 1)["status"], "OK")
    def test_identity_version_length_type_crc(self):
        r = self.rx()
        self.assertEqual(r.feed(self.msg(1, channel_id="other"), 0)["status"], "BAD_CHANNEL")
        self.assertEqual(r.feed(self.msg(1, version=2), 0)["status"], "BAD_VERSION")
        self.assertEqual(r.feed(self.msg(1, payload=b"x" * 65), 0)["status"], "OVERLONG")
        self.assertEqual(r.feed(self.msg(1, mtype=9), 0)["status"], "BAD_TYPE")
        bad = bytearray(self.msg(1)); bad[-1] ^= 0xFF
        self.assertEqual(r.feed(bytes(bad), 0)["status"], "BAD_CRC")
        self.assertEqual(r.feed(self.msg(1)[:-3], 0)["status"], "BAD_LENGTH")
        self.assertEqual(r.feed(b"\x00" * 5, 0)["status"], "TRUNCATED")
        self.assertEqual(r.feed(b"XXXX" + self.msg(1)[4:], 0)["status"], "BAD_MAGIC")
        self.assertIsNone(r.last_seq)                                  # nothing invalid was accepted
    def test_staleness_uses_receiver_clock_only_and_unknown_is_not_fresh(self):
        r = self.rx()
        self.assertIsNone(r.silent(5000))                              # never received: unknown, not fresh
        r.feed(self.msg(1), 100)
        self.assertFalse(r.silent(1099)); self.assertTrue(r.silent(1100))
    def test_no_reply_api(self):
        self.assertFalse(any(n in dir(env.EnvelopeReceiver) for n in ("send", "reply", "write", "command")))


class Templates(unittest.TestCase):
    def test_render_strict(self):
        vm = {"id": "v", "vcpus": 2, "vcpu_affinity": [0, 1], "memory": {"size_mib": 64, "base": None}, "devices": [{"id": "d1"}, {"id": "d2"}]}
        self.assertEqual(hp.render_qvm_config(vm, "N={{vm.id}} C={{vm.vcpus}} A={{vm.vcpu_affinity}} D={{vm.devices.ids}}"), "N=v C=2 A=0,1 D=d1,d2")
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config(vm, "{{vm.memory.base}}")        # unset is never defaulted
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config(vm, "{{vm.nope}}")
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config(vm, "{{host.x}}")

    def test_repeat_block_follows_allocation(self):
        # The shipped template used to hardcode two 'cpu' stanzas while its own comment said vCPU count was the owner's
        # decision: a 4-vCPU allocation would have produced a 2-vCPU guest.  The count must come from vm.vcpus.
        tpl = "{{#vm.vcpus}}cpu\n{{/vm.vcpus}}"
        for n in (1, 3, 4, 16):
            vm = {"id": "v", "vcpus": n, "vcpu_affinity": list(range(n)), "memory": {"size_mib": 64}}
            self.assertEqual(sum(1 for l in hp.render_qvm_config(vm, tpl).splitlines() if l == "cpu"), n)
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config({"id": "v", "vcpus": None}, tpl)
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config({"id": "v", "vcpus": 0}, tpl)
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config({"id": "v", "vcpus": 2}, "{{#vm.memory}}x{{/vm.memory}}")
        with self.assertRaises(hp.TemplateError): hp.render_qvm_config({"id": "v", "vcpus": 2}, "{{#vm.vcpus}}x")   # unbalanced

    def test_shipped_template_matches_any_allocation(self):
        """The template actually shipped in config/pulseguard/hv_templates must render a consistent config for every
        plausible allocation, so that the owner filling in vcpus/memory cannot silently get a mismatched guest."""
        tpl = open(os.path.join(HERE, "..", "config", "pulseguard", "hv_templates", "pulseguard_guest.qvmconf.tmpl"), encoding="utf-8").read()
        self.assertTrue(hp.is_qvm_config_text(tpl), "the shipped template must look like a qvm guest config")
        for n, mib in ((1, 256), (2, 512), (4, 2048), (8, 8192)):
            vm = {"id": "vm1_safety", "vcpus": n, "vcpu_affinity": list(range(n)), "memory": {"size_mib": mib, "base": None},
                  "devices": [], "protective_authority": True}
            data = hp.render_qvm_config(vm, tpl)
            self.assertEqual(hp.audit_rendered_config(vm, data), [], (n, mib))
            # the stanza count must equal vcpus exactly, not merely "look plausible"
            self.assertEqual(sum(1 for l in data.splitlines() if l.strip() == "cpu"), n)

    def test_conditional_stanza_follows_the_allocation(self):
        """A device stanza must exist only if the model granted that device.

        Rendering used to emit `vdev virtio-blk` unconditionally, so the observer guest - allocated console only - was handed a
        block device the model never granted.  qvm would have been told to attach it.  Now the stanza is conditional on the
        model's own device list, because a config that quietly grants more than the checker validated is worse than no config.
        """
        tpl = ("hypervisor/guest/g.conf = {\nsystem g\nram 256M\ncpu\nload /data/hypervisor/guest/vm1_safety/ifs.bin\n"
               "{{?vm.has_block_device}}vdev virtio-blk\n        hostdev /dev/qvmdisk0\n        name virtio-blk_qvmdisk0\n"
               "{{/vm.has_block_device}}vdev hpet\n}\n")
        with_blk = {"id": "vm1_safety", "vcpus": 1, "vcpu_affinity": [0], "memory": {"size_mib": 256},
                    "devices": [{"id": "d0", "kind": "virtio-blk"}]}
        without = {"id": "vm1_safety", "vcpus": 1, "vcpu_affinity": [0], "memory": {"size_mib": 256},
                   "devices": [{"id": "c0", "kind": "virtio-console"}]}
        self.assertIn("vdev virtio-blk", hp.render_qvm_config(with_blk, tpl))
        out = hp.render_qvm_config(without, tpl)
        self.assertNotIn("vdev virtio-blk", out, "the stanza survived without an allocated device")
        self.assertIn("vdev hpet", out, "unrelated stanzas must not be dropped")
        # and the audit must catch it if a template ever hardcodes the stanza again
        hard = tpl.replace("{{?vm.has_block_device}}", "").replace("{{/vm.has_block_device}}", "")
        probs = hp.audit_rendered_config(without, hp.render_qvm_config(without, hard))
        self.assertTrue(any("virtio-blk" in p and "grants no matching device" in p for p in probs), probs)

    def test_unknown_predicate_is_refused_not_silently_false(self):
        """A typo'd predicate name must not quietly delete a device; it must refuse to render."""
        vm = {"id": "vm1_safety", "vcpus": 1, "vcpu_affinity": [0], "memory": {"size_mib": 256}, "devices": []}
        tpl = "x = {\n{{?vm.has_block_devcie}}vdev virtio-blk\n{{/vm.has_block_devcie}}}\n"
        with self.assertRaises(hp.TemplateError):
            hp.render_qvm_config(vm, tpl)

    def test_owner_decision_comment_does_not_contain_placeholders(self):
        """A {{ }} inside a comment is substituted too, which printed the allocation INTO the sentence and turned the note into
        nonsense ("2 0,1 1024 - sizing needs...").  The shipped template must not contain that trap."""
        tpl = open(os.path.join(HERE, "..", "config", "pulseguard", "hv_templates", "pulseguard_guest.qvmconf.tmpl"),
                   encoding="utf-8").read()
        for line in tpl.splitlines():
            if line.lstrip().startswith("#"):
                self.assertNotIn("{{ vm.", line,
                                 "a placeholder in a comment gets substituted: %s" % line.strip()[:70])

    def test_audit_catches_silent_disagreement(self):
        """Rendering is textual substitution: the audit is what stops a template from describing a different guest than the
        one the static checker validated."""
        vm = {"id": "vm1_safety", "vcpus": 2, "vcpu_affinity": [0, 1], "memory": {"size_mib": 256}, "devices": [],
              "protective_authority": True}
        good = "hypervisor/guest/g.conf = {\nsystem g\nram 256M\ncpu\ncpu\nload /data/hypervisor/guest/vm1_safety/ifs.bin\nvdev hpet\n}\n"
        self.assertTrue(hp.is_qvm_config_text(good))
        self.assertEqual(hp.audit_rendered_config(vm, good), [])
        for label, bad in (("cpu count", good.replace("cpu\ncpu\n", "cpu\n")),
                           ("memory", good.replace("ram 256M", "ram 512M")),
                           ("load target", good.replace("vm1_safety", "vm2_observer")),
                           ("inbound net", good.replace("vdev hpet", "vdev virtio-net\n        peer /dev/vdevpeers/vp0"))):
            self.assertTrue(hp.audit_rendered_config(vm, bad), "audit missed a %s mismatch" % label)
        # and the pipeline must turn that into a generation FAIL rather than passing the file on
        t = tempfile.mkdtemp(prefix="hvbad_"); self.addCleanup(shutil.rmtree, t, True)
        tpl = os.path.join(t, "t.tpl"); open(tpl, "w").write(good.replace("cpu\ncpu\n", "cpu\n"))
        m = bare_model()                  # bare: no pinned qvm_config_sha256 yet, or the stale-hash branch would fire before the contradiction branch
        # stays at H0: generation is gated only on the template, so no H1 artifacts are needed
        m["platform"].update(hardware="T", bsp="T", licence="T", host_cpus=4, host_memory_mib=4096,
                             qvm_template_ref=tpl, qvm_template_sha256=sc._sha256_file(tpl), qvm_launch_args=["@{config}"])
        for vid, cpus in (("vm1_safety", [0, 1]), ("vm2_observer", [2])):
            alloc(m, vid, vcpus=len(cpus), vcpu_affinity=cpus, memory={"size_mib": 256, "base": None}, devices=[])
        self.assertEqual(sc.check(m)["model"], "CONSISTENT", sc.check(m)["errors"])
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="", qvm="", mkifs="", run_runtime=False)
        self.assertEqual(R["QVMCONF_GENERATED"]["status"], "FAIL", R["QVMCONF_GENERATED"])
        self.assertIn("contradicts the model", R["QVMCONF_GENERATED"]["detail"]["error"])

    def test_provenance_audit_accepts_the_shipped_template_against_the_vendor_file(self):
        """The template's provenance used to be a comment claiming "every keyword appears in the vendor qvmconf".  Once the
        Hypervisor Core package is installed the vendor file really exists, so that claim becomes checkable; against a
        faithful copy of the vendor file the shipped template must produce no findings."""
        tpl = open(os.path.join(HERE, "..", "config", "pulseguard", "hv_templates", "pulseguard_guest.qvmconf.tmpl"), encoding="utf-8").read()
        vendor = ("system x\nram 0xa0000\nrom 0xc0000,0x40000\nram 512M\ncpu\ncpu\nload /data/hypervisor/guest/ifs.bin\n"
                  "vdev ioapic\n        intr apic\n        name myioapic\nvdev ser8250\n        hostdev >-\n"
                  "        intr myioapic:4\n        name ser8250_0\nvdev virtio-console\nvdev timer8254\n"
                  "        intr myioapic:0\n        name timer8254_0\nvdev mc146818\n        name mc146818_0\n"
                  "vdev shmem\n        name shmem_0\nvdev pckeyboard\n        name pckeyboard_0\n"
                  "vdev virtio-blk\n        hostdev /dev/qvmdisk0\n        name virtio-blk_qvmdisk0\n"
                  "vdev 8259\n        loc 0x20\nvdev hpet\n        intr myioapic:2\n        name hpet_0\n")
        self.assertEqual(hp.audit_template_provenance(tpl, vendor), [])

    def test_provenance_audit_rejects_an_invented_keyword(self):
        """A keyword the product's own template never shows is an invention, and must be reported rather than shipped."""
        tpl = "hypervisor/guest/g.conf = {\nsystem g\nram 256M\ncpu\nload /x/ifs.bin\nvdev hpet\nvdev consult_the_aether\n}\n"
        vendor = "system x\nram 512M\ncpu\nload /y\nvdev hpet\n"
        probs = hp.audit_template_provenance(tpl, vendor)
        self.assertTrue(any("consult_the_aether" in p for p in probs), probs)

    def test_provenance_audit_rejects_networking_in_a_safety_guest(self):
        tpl = "hypervisor/guest/g.conf = {\nsystem g\nram 256M\ncpu\nload /x\nvdev virtio-net\n        peer /dev/vdevpeers/vp0\n}\n"
        probs = hp.audit_template_provenance(tpl, "system x\nram 512M\ncpu\nvdev hpet\n")
        self.assertTrue(any("must not appear in a safety guest" in p for p in probs), probs)

    def test_vendor_template_path_only_returns_a_real_file(self):
        self.assertIsNone(hp.vendor_template_path(None))
        self.assertIsNone(hp.vendor_template_path("/nonexistent-sdp"))
        with tempfile.TemporaryDirectory() as td:
            self.assertIsNone(hp.vendor_template_path(td), "a missing vendor file must not be reported as present")
            d = os.path.join(td, "host", "common", "mkqnximage", "inputs")
            os.makedirs(d)
            p = os.path.join(d, "qvmconf-x86_64")
            open(p, "w").write("system x\n")
            self.assertEqual(hp.vendor_template_path(td, "x86_64"), p)
            self.assertIsNone(hp.vendor_template_path(td, "aarch64le"))


class Pipeline(unittest.TestCase):
    def tmp(self):
        d = tempfile.mkdtemp(prefix="hvt_"); self.addCleanup(shutil.rmtree, d, True); return d

    def test_shipped_model_nothing_beyond_static_passes(self):
        # Empty-string SDP (NOT None): None means "detect for real" in detect_prereqs/run_pipeline, so passing None made this test
        # dependent on the machine - it only passed on hosts with no QNX SDP installed and failed wherever one exists.
        t = self.tmp(); R = hp.run_pipeline(bare_model(), t, sdp="", qvm="", mkifs="")
        ev = hp.evidence(bare_model(), R)
        self.assertEqual(R["CONFIG_VALID"]["status"], "PASS")
        for s in ("QVMCONF_GENERATED",): self.assertEqual(R[s]["status"], "BLOCKED")
        for s in ("BUILD", "ARTIFACTS", "GUEST_BOOTED", "GUEST_SERVICE_READY", "SCENARIO"): self.assertNotIn(R[s]["status"], ("PASS", "FAIL"))
        self.assertFalse(any(ev["claims"][k] for k in ev["claims"] if k != "static_model_consistent"))
        self.assertTrue(ev["claims"]["static_model_consistent"]); self.assertFalse(ev["claims"]["physical_isolation_proven"])

    def test_missing_tooling_is_blocked_not_pass(self):
        # Empty-string SDP/QVM/MKIFS = "no tooling" (see note above); None would run real detection against this host.
        items = hp.detect_prereqs(model(), sdp="", qvm="", mkifs="")
        ids = {i["id"]: i for i in items}
        self.assertFalse(ids["qvm_binary"]["ok"]); self.assertFalse(ids["mkifs"]["ok"]); self.assertFalse(ids["qnx_sdp"]["ok"])
        self.assertIn("not installed", ids["qvm_binary"]["detail"])
        ok, miss = hp.stage_ready(items, "launch"); self.assertFalse(ok); self.assertTrue(miss)

    def full_model(self, t, build_cmd=None, content="image"):
        """A fully specified model for the PIPELINE LOGIC tests (values are test data, not a platform claim).  Golden config and image
        hashes are recorded in the model exactly as an owner would after a first generation/build."""
        tpl = os.path.join(t, "t.tpl"); open(tpl, "w").write("vm {{vm.id}} cpus {{vm.vcpus}} dev {{vm.devices}}\n".replace("{{vm.devices}}", "{{vm.devices.ids}}"))
        m = model()
        m["stage"] = "H1"; m["stage_evidence"] = ["testrun"]; m["authorized_isolated"] = True
        m["platform"].update(hardware="TEST", bsp="TEST", licence="TEST-ATTESTATION", host_cpus=4, host_memory_mib=4096,
                             qvm_template_ref=tpl, qvm_template_sha256=sc._sha256_file(tpl), qvm_launch_args=["@{config}"])
        for vid, cpus, base in (("vm1_safety", [0, 1], 0x80000000), ("vm2_observer", [2], 0xC0000000)):
            img = os.path.join(t, vid + ".img"); open(img, "w").write(content + vid)
            alloc(m, vid, vcpus=len(cpus), vcpu_affinity=cpus, memory={"size_mib": 256, "base": base}, devices=[{"id": "dev_" + vid, "kind": "x"}],
                  guest_os="TEST", readiness={"boot_marker": "BOOTED", "service_marker": "SERVICE_READY", "timeout_s": 3},
                  guest_image_ref=img, guest_image_sha256=sc._sha256_file(img),
                  guest_image_build={"command": build_cmd or [sys.executable, "-c", "import sys,time;time.sleep(0.02);open(sys.argv[1],'w').write(sys.argv[2])", img, content + vid], "output": img})
        gold = hp.generate_qvm_configs(m, os.path.join(t, "golden"))
        for f in gold["files"]:
            alloc(m, f["vm"], qvm_config_ref=f["path"], qvm_config_sha256=f["sha256"])
        return m

    def test_generation_and_build_and_artifact_identity(self):
        t = self.tmp(); m = self.full_model(t)
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm="/bin/false", mkifs="/x/mkifs", run_runtime=False)
        for s in ("CONFIG_VALID", "QVMCONF_GENERATED", "BUILD", "ARTIFACTS"): self.assertEqual(R[s]["status"], "PASS", (s, R[s]))
        self.assertEqual(R["GUEST_BOOTED"]["status"], "BLOCKED")          # runtime not requested: never promoted
        ev = hp.evidence(m, R)
        self.assertTrue(ev["claims"]["hypervisor_build_succeeded"]); self.assertFalse(ev["claims"]["guest_booted"])
        d = R["ARTIFACTS"]["detail"]["dir"]; ident = R["ARTIFACTS"]["detail"]["identity"]
        self.assertEqual(hp.verify_artifacts(d, ident), (True, []))
        # tamper -> detected; wrong identity -> STALE
        victim = os.path.join(d, "vm1_safety.img"); open(victim, "ab").write(b"x")
        ok, prob = hp.verify_artifacts(d, ident); self.assertFalse(ok); self.assertTrue(any("changed after collection" in x for x in prob))
        ok, prob = hp.verify_artifacts(d, "0" * 64); self.assertTrue(any("STALE" in x for x in prob))

    def test_changed_inputs_produce_new_identity_and_old_dir_is_reported_stale(self):
        t = self.tmp(); m = self.full_model(t)
        R1 = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm="/q", mkifs="/m", run_runtime=False)
        m2 = self.full_model(t, content="image-v2")                                                           # different image bytes (new recorded hashes)
        R2 = hp.run_pipeline(m2, os.path.join(t, "w"), sdp="/x", qvm="/q", mkifs="/m", run_runtime=False)
        i1, i2 = R1["ARTIFACTS"]["detail"]["identity"], R2["ARTIFACTS"]["detail"]["identity"]
        self.assertNotEqual(i1, i2)
        self.assertTrue(any(i1[:16] in s for s in R2["ARTIFACTS"]["detail"]["stale_dirs"]))
        removed = hp.cleanup_artifacts(os.path.join(t, "w", "artifacts"), keep_identity=i2)
        self.assertEqual(len(removed), 1); self.assertTrue(os.path.isdir(R2["ARTIFACTS"]["detail"]["dir"]))

    def test_cleanup_never_touches_foreign_directories(self):
        t = self.tmp(); foreign = os.path.join(t, "art", "keepme"); os.makedirs(foreign); open(os.path.join(foreign, "user.txt"), "w").write("x")
        self.assertEqual(hp.cleanup_artifacts(os.path.join(t, "art")), []); self.assertTrue(os.path.exists(os.path.join(foreign, "user.txt")))

    def test_build_failure_propagates_and_blocks_downstream(self):
        t = self.tmp(); m = self.full_model(t, build_cmd=[sys.executable, "-c", "import sys;sys.exit(3)"])
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm="/q", mkifs="/m", run_runtime=True)
        self.assertEqual(R["BUILD"]["status"], "FAIL"); self.assertIn("exit 3", R["BUILD"]["detail"]["vms"][0]["reason"])
        self.assertNotEqual(R["ARTIFACTS"]["status"], "PASS")
        for s in ("GUEST_BOOTED", "GUEST_SERVICE_READY", "SCENARIO"): self.assertNotEqual(R[s]["status"], "PASS")

    def test_build_exit_zero_without_output_is_fail(self):
        t = self.tmp(); m = self.full_model(t, build_cmd=[sys.executable, "-c", "pass"])
        for v in m["vms"]:
            if v.get("enabled"): os.remove(v["guest_image_build"]["output"])                                  # recipe must really produce it
        # the static rule rightly rejects a recorded image reference that does not exist, so call the build step directly
        res = hp.run_build_recipes(m)
        self.assertEqual(res[0]["status"], "FAIL"); self.assertIn("no output", res[0]["reason"])

    def test_build_hash_mismatch_with_recorded_image_is_fail(self):
        t = self.tmp(); m = self.full_model(t)
        alloc(m, "vm1_safety", guest_image_sha256="0" * 64)               # recorded hash differs from the image on disk
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm="/q", mkifs="/m", run_runtime=False)
        self.assertEqual(R["CONFIG_VALID"]["status"], "FAIL")             # the static checker rejects the stale/modified artifact first
        self.assertNotEqual(R["BUILD"]["status"], "PASS")

    def test_template_with_unset_field_fails_generation(self):
        t = self.tmp(); m = self.full_model(t)
        open(m["platform"]["qvm_template_ref"], "w").write("x {{vm.memory.base}} {{vm.nothing_here}}\n")
        m["platform"]["qvm_template_sha256"] = sc._sha256_file(m["platform"]["qvm_template_ref"])
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm="/q", mkifs="/m", run_runtime=False)
        self.assertEqual(R["QVMCONF_GENERATED"]["status"], "FAIL"); self.assertIn("unknown placeholder", R["QVMCONF_GENERATED"]["detail"]["error"])

    def test_changed_template_that_still_renders_differs_from_recorded_golden_config(self):
        t = self.tmp(); m = self.full_model(t)
        open(m["platform"]["qvm_template_ref"], "w").write("CHANGED {{vm.id}} {{vm.vcpus}}\n")
        m["platform"]["qvm_template_sha256"] = sc._sha256_file(m["platform"]["qvm_template_ref"])
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm="/q", mkifs="/m", run_runtime=False)
        self.assertEqual(R["QVMCONF_GENERATED"]["status"], "FAIL"); self.assertIn("STALE", R["QVMCONF_GENERATED"]["detail"]["error"])
        self.assertNotEqual(R["BUILD"]["status"], "PASS")

    def test_modified_template_is_blocked_as_stale(self):
        t = self.tmp(); m = self.full_model(t); open(m["platform"]["qvm_template_ref"], "a").write("# edit\n")
        ids = {i["id"]: i for i in hp.detect_prereqs(m, sdp="/x", qvm="/q", mkifs="/m")}
        self.assertFalse(ids["qvm_template"]["ok"]); self.assertIn("stale", ids["qvm_template"]["detail"])


class Runtime(unittest.TestCase):
    """The launcher/readiness/cleanup logic, exercised with a test double for `qvm`.

    The double used to be a `#!/bin/sh` script behind a class-level skipUnless(POSIX), so on Windows - the platform the chain
    is actually run from - the entire launch path went unexercised (8 of 8 runtime tests).  It is now generated in whichever
    form the host can execute, so those behaviours are covered everywhere.
    """
    def setUp(self):
        self.t = tempfile.mkdtemp(prefix="hvr_"); self.addCleanup(shutil.rmtree, self.t, True)

    def fake(self, body):
        return self.emit(body)

    def emit(self, body, name="fakeqvm"):
        """Write an executable test double for `qvm`.

        POSIX: the caller's shell body verbatim behind a `#!/bin/sh` shebang.
        Windows: a small Python program that reproduces the SAME observable behaviour (echo to stdout, sleep, exit N).
        A `.bat` wrapper was tried first and was wrong twice over: `exit /b N` inside it reports 0 to the caller, and
        `sleep N` degrades to a ~1 s ping.  Generating Python keeps the semantics exact, so these tests assert the
        product's classification logic instead of the double's quirks.
        """
        if POSIX:
            p = os.path.join(self.t, name)
            with open(p, "w") as f:
                f.write("#!/bin/sh\n" + textwrap.dedent(body))
            os.chmod(p, 0o755)
            return p
        acts, rc = [], 0
        # the bodies are POSIX one-liners ("echo BOOTED; sleep 60"), so ';' separates commands just as a newline does
        for ln in textwrap.dedent(body).replace(";", "\n").strip().splitlines():
            s = ln.strip()
            if not s:
                continue
            if s.startswith("echo "):
                txt = s[5:]
                if txt.endswith(">&2"):
                    txt = txt[:-4]
                    acts.append("sys.stderr.write(%r + '\\n')" % txt)
                else:
                    acts.append("sys.stdout.write(%r + '\\n')" % txt)
                acts.append("sys.stdout.flush()")
            elif s.startswith("sleep "):
                acts.append("time.sleep(%s)" % (s.split()[1] or "0"))
            elif s.startswith("exit "):
                rc = int(s.split()[1])
        p = os.path.join(self.t, name + ".py")
        with open(p, "w") as f:
            f.write("import sys, time\n" + "\n".join(acts) + ("\nsys.exit(%d)\n" % rc if rc else "\n"))
        # a .bat shim so the launcher can invoke it as a plain executable on Windows
        shim = os.path.join(self.t, name + ".bat")
        with open(shim, "w") as f:
            f.write('@echo off\r\n"%s" "%s" %%*\r\n' % (sys.executable, p))
        return shim

    def vm(self, timeout=2):
        return {"id": "vmT", "readiness": {"boot_marker": "BOOTED", "service_marker": "SERVICE_READY", "timeout_s": timeout}}

    def alive(self, pidfile_dir):
        return [n for n in os.listdir(pidfile_dir) if n.endswith(".pid")]

    def test_ready_path(self):
        q = self.fake('echo BOOTED; sleep 0.1; echo SERVICE_READY; sleep 30\n')
        r = hp.run_guest_readiness(self.vm(), q, ["@{config}"], "cfg", self.t)
        self.assertEqual((r["classification"], r["booted"], r["service_ready"], r["cleanup_complete"]), ("SERVICE_READY", True, True, True))
        self.assertEqual(self.alive(self.t), [])
    def test_boot_timeout_and_cleanup_kills_process_group(self):
        q = self.fake('sleep 60 &\nsleep 60\n')                              # a child that would outlive a naive kill
        t0 = time.monotonic(); r = hp.run_guest_readiness(self.vm(1), q, ["@{config}"], "cfg", self.t)
        self.assertEqual(r["classification"], "BOOT_TIMEOUT"); self.assertFalse(r["booted"]); self.assertTrue(r["cleanup_complete"]); self.assertLess(time.monotonic() - t0, 10)
        self.assertEqual(self.alive(self.t), [])
    def test_service_timeout_after_boot(self):
        q = self.fake('echo BOOTED; sleep 60\n')
        r = hp.run_guest_readiness(self.vm(1), q, ["@{config}"], "cfg", self.t)
        self.assertEqual((r["booted"], r["service_ready"], r["classification"]), (True, False, "SERVICE_TIMEOUT"))
    def test_qvm_exits_before_boot_is_classified_not_passed(self):
        q = self.fake('echo crashed >&2; exit 7\n')
        r = hp.run_guest_readiness(self.vm(), q, ["@{config}"], "cfg", self.t)
        self.assertEqual(r["classification"], "QVM_EXITED_BEFORE_BOOT"); self.assertFalse(r["booted"]); self.assertIn("EXITED:7", r["detail"])
    def test_markers_in_other_streams_do_not_count_before_they_are_printed(self):
        q = self.fake('sleep 5\n')
        r = hp.run_guest_readiness(self.vm(1), q, ["@{config}"], "cfg", self.t)
        self.assertFalse(r["booted"])
    def test_missing_qvm_binary_is_launch_error_with_cleanup(self):
        r = hp.run_guest_readiness(self.vm(), os.path.join(self.t, "nope"), ["@{config}"], "cfg", self.t)
        self.assertEqual(r["classification"], "LAUNCH_ERROR"); self.assertTrue(r["cleanup_complete"])

    def test_full_pipeline_with_test_double_reaches_service_ready_but_scenario_stays_blocked(self):
        t = self.t
        P = Pipeline("test_generation_and_build_and_artifact_identity"); m = P.full_model(t)
        q = self.fake('echo BOOTED; echo SERVICE_READY; sleep 30\n')
        R = hp.run_pipeline(m, os.path.join(t, "w"), sdp="/x", qvm=q, mkifs="/m", run_runtime=True)
        self.assertEqual(R["GUEST_BOOTED"]["status"], "PASS", R["GUEST_BOOTED"]); self.assertEqual(R["GUEST_SERVICE_READY"]["status"], "PASS")
        self.assertEqual(R["SCENARIO"]["status"], "BLOCKED")                       # no transport adapter exists: never promoted
        ev = hp.evidence(m, R)
        self.assertTrue(ev["claims"]["guest_service_ready"]); self.assertFalse(ev["claims"]["runtime_scenario_passed"]); self.assertFalse(ev["claims"]["physical_isolation_proven"])
    def test_observer_failure_status_is_reported_per_guest(self):
        q = self.fake('exit 1\n'); P = Pipeline("test_generation_and_build_and_artifact_identity"); m = P.full_model(self.t)
        R = hp.run_pipeline(m, os.path.join(self.t, "w"), sdp="/x", qvm=q, mkifs="/m", run_runtime=True)
        self.assertEqual(R["GUEST_BOOTED"]["status"], "FAIL"); self.assertEqual(R["SCENARIO"]["status"], "SKIPPED")


class EvidenceClassification(unittest.TestCase):
    def test_static_pass_never_sets_runtime_claims(self):
        R = {s: hp._blank(s) for s in hp.STAGE_ORDER}; R["CONFIG_VALID"]["status"] = "PASS"; R["PREREQ_DETECT"]["status"] = "PASS"
        c = hp.evidence(model(), R)["claims"]
        self.assertTrue(c["static_model_consistent"]); self.assertEqual([k for k, v in c.items() if v], ["static_model_consistent"])
    def test_registered_transport_registry_is_empty_by_default(self):
        self.assertEqual(hp.TRANSPORTS, {})


class GuestImage(unittest.TestCase):
    """tool/hv_guest_image.py - the guest IFS recipe.  The BUILD itself needs a real SDP; the recipe and the refusal paths are
    testable everywhere, and the real build is exercised only when an SDP is present (never skipped silently)."""
    def setUp(self):
        import hv_guest_image as gi
        self.gi = gi

    def test_build_file_is_a_complete_multiboot_image_recipe(self):
        t = tempfile.mkdtemp(prefix="gi_"); self.addCleanup(shutil.rmtree, t, True)
        bins = {p: os.path.join(t, p) for p in self.gi.PROCS + [self.gi.CLOCK_HELPER]}
        bins["ldqnx-64.so.2"] = os.path.join(t, "ldqnx-64.so.2")
        txt = self.gi.build_file_text(bins)
        self.assertIn("[virtual=x86_64,multiboot] boot = {", txt)
        # -H selects Hypervisor GUEST mode and is the vendor guest BSP's __STARTUP_OPTS__; -zz belongs to the host image
        self.assertIn("startup-x86 -H -D8250..115200", txt)
        self.assertNotIn("-zz", txt, "-zz is a hypervisor HOST image property, not a guest's")
        self.assertIn("LDQNX=/proc/boot/ldqnx-64.so.2 procnto-smp-instr", txt)
        self.assertIn("[image=0x1400000]", txt, "must follow the vendor guest BSP's __BOOT_ADDR__")
        for p in bins:
            self.assertIn("[perms=0755 uid=0 gid=0] %s=" % p, txt)
        # the guest must run exactly the specified process set, no more
        placed = [l.split("] ", 1)[1].split("=")[0] for l in txt.splitlines() if l.startswith("[perms=0755")]
        self.assertEqual(sorted(placed), sorted(list(bins)))

    def test_detect_reports_exact_missing_items_without_a_sdp(self):
        d = self.gi.detect(sdp=os.path.join(tempfile.gettempdir(), "definitely-no-sdp-here"))
        self.assertFalse(d["ok"]); self.assertTrue(d["missing"])

    def test_build_refuses_without_prerequisites_and_creates_no_image(self):
        t = tempfile.mkdtemp(prefix="gi_"); self.addCleanup(shutil.rmtree, t, True)
        old = self.gi.detect
        try:
            self.gi.detect = lambda sdp=None: {"ok": False, "missing": ["Kernel", "startup"], "found": {}}
            r = self.gi.build("vm1_safety", outdir=os.path.join(t, "out"))
        finally:
            self.gi.detect = old
        self.assertEqual(r["status"], "BLOCKED"); self.assertIn("nothing was attempted", r["meaning"])
        self.assertFalse(os.path.exists(os.path.join(t, "out", "ifs.bin")))     # no half-built image is left behind

    def test_build_refuses_when_binaries_are_missing(self):
        t = tempfile.mkdtemp(prefix="gi_"); self.addCleanup(shutil.rmtree, t, True)
        os.makedirs(os.path.join(t, "b"))
        open(os.path.join(t, "b", "sensor_sim"), "w").write("x")               # only one of six binaries
        old = self.gi.detect
        try:
            self.gi.detect = lambda sdp=None: {"ok": True, "missing": [], "found": {
                "sdp": t, "hostbin": t, "mkifs": os.path.join(t, "mkifs"),
                "usr/lib/ldqnx-64.so.2": os.path.join(t, "ld")}}
            r = self.gi.build("vm1_safety", outdir=os.path.join(t, "out"), build_dir=os.path.join(t, "b"))
        finally:
            self.gi.detect = old
        self.assertEqual(r["status"], "BLOCKED"); self.assertIn("incomplete", r["meaning"])

    @unittest.skipUnless(os.path.isdir(os.path.expanduser("~/qnx800")) or os.environ.get("QNX_TARGET"), "no QNX SDP on this host")
    def test_real_sdp_builds_a_verified_image(self):
        """The claim this tool exists for: a real guest IFS is producible from THIS SDP without qvm."""
        t = tempfile.mkdtemp(prefix="gi_"); self.addCleanup(shutil.rmtree, t, True)
        d = self.gi.detect()
        self.assertTrue(d["ok"], d["missing"])
        r = self.gi.build("vm1_safety", outdir=t)
        self.assertEqual(r["status"], "PASS", r)
        self.assertGreater(r["bytes"], 1000000)                                # a real kernel, not a stub
        self.assertEqual(len(r["sha256"]), 64)
        self.assertEqual(r["sha256"], self.gi.sha256_file(r["image"]))          # hash is of the file that exists
        # independent structural verification with the SDP's own tool
        dump = os.path.join(os.path.dirname(d["found"]["mkifs"]), "dumpifs.exe" if os.name == "nt" else "dumpifs")
        if os.path.isfile(dump):
            v = subprocess.run([dump, "-v", r["image"]], capture_output=True, text=True, errors="replace")
            self.assertEqual(v.returncode, 0)
            self.assertIn("procnto-smp-instr", v.stdout)
            for p in self.gi.PROCS:
                self.assertIn(p, v.stdout)

    @unittest.skipUnless(os.path.isdir(os.path.expanduser("~/qnx800")) or os.environ.get("QNX_TARGET"), "no QNX SDP on this host")
    def test_real_build_is_reproducible(self):
        """The image hash is recorded in vm.guest_image_sha256, so two builds of the same inputs MUST be identical.
        Without `mkifs -nn` they are not: inline files carry the generation time, so the bytes change every run and every
        rebuild would look like a stale artifact."""
        t = tempfile.mkdtemp(prefix="gi_"); self.addCleanup(shutil.rmtree, t, True)
        hashes = []
        for name in ("a", "b"):
            r = self.gi.build("vm1_safety", outdir=os.path.join(t, name))
            self.assertEqual(r["status"], "PASS", r)
            hashes.append(r["sha256"])
        self.assertEqual(hashes[0], hashes[1], "the guest image build is not reproducible")


if __name__ == "__main__":
    unittest.main(verbosity=2)
