"""Host tests: target profile, planner, native adapter, profile-bound build identity.  The profile below is a SYNTHETIC TEST FIXTURE,
not a real target; nothing here describes real hardware."""
import copy, hashlib, json, os, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hv_static_check as hs, hv_build as hb, hv_target_profile as tp, hv_native_adapter as na

SHA = lambda b: hashlib.sha256(b).hexdigest()


def model():
    return json.load(open(hs.DEFAULT))


def _w(p, b):
    with open(p, "wb") as f: f.write(b)


def _elf(path, machine=62):
    """Write a minimal but REAL ELF header (e_machine at offset 18).

    `qvm` detection requires a PROVEN ELF identity, so a one-character text file named `qvm` no longer describes an SDP
    that carries the product - it now correctly reads as a corrupt/placeholder binary.
    """
    h = bytearray(b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8))
    h += (2).to_bytes(2, "little")          # e_type = ET_EXEC
    h += machine.to_bytes(2, "little")      # e_machine at offset 18
    h += bytes(20)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    _w(path, bytes(h))
    os.chmod(path, 0o755)


def guest(td, gid, vcpus, mem, devs, aff=None):
    paths = {}
    for k in ("image", "qvm_config"):
        p = os.path.join(td, gid + "." + k); _w(p, (gid + k).encode()); paths[k] = {"path": p, "sha256": hb.sha256_file(p)}
    g = dict(paths); g.update(cpu={"vcpus": vcpus, "affinity": aff}, memory_mib=mem, devices=devs,
                              boot={"argv": [sys.executable, "-u", "-c", "print('B');print('S')"]}, readiness={"boot_marker": "B", "service_marker": "S"})
    return g


def profile(td):
    return {"schema": tp.SCHEMA, "status": "CONFIGURED",
            "target": {"id": "synthetic-test-target", "hardware_model": "SYNTHETIC", "cpu_arch": "x86_64", "physical_cpus": 8, "memory_mib": 8192,
                       "devices": [{"id": "uartA", "passthrough_capable": True}, {"id": "uartB", "passthrough_capable": True}, {"id": "nic0", "passthrough_capable": False}],
                       "inventory_sha256": "a" * 64},
            "toolchain": {"qnx_sdp_version": "TEST", "hypervisor_version": "TESTVER", "bsp_id": "TESTBSP", "bsp_version": "0"},
            "reserved_for_host": {"cpus": [0], "memory_mib": 1024},
            "guests": {"vm1_safety": guest(td, "vm1_safety", 2, 2048, [{"id": "uartA", "mode": "passthrough"}]),
                       "vm2_observer": guest(td, "vm2_observer", 2, 2048, [{"id": "uartB", "mode": "passthrough"}])},
            "channels": {"safety_evidence_to_observer": {"transport": "TESTTRANSPORT", "envelope": {"msg_id": 7, "version": 1, "max_len": 64, "stale_after_ms": 100},
                                                         "message": {"version": 1, "max_len": 64}, "transport_evidence_ref": "TEST_DOC_SECTION"}}}


class T(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory(); self.addCleanup(self.td.cleanup); self.p = profile(self.td.name)

    def rep(self, p=None): return tp.validate_profile(p or self.p, model())

    def test_example_is_unconfigured_never_usable(self):
        r = tp.validate_profile(json.load(open(tp.EXAMPLE_PROFILE)), model())
        self.assertEqual((r["verdict"], r["usable"]), ("UNCONFIGURED", False)); self.assertGreater(len(r["missing"]), 30)
        self.assertEqual(r["errors"], [])
        with self.assertRaises(ValueError): tp.apply_profile(model(), json.load(open(tp.EXAMPLE_PROFILE)))
        self.assertEqual(tp.plan_allocation(json.load(open(tp.EXAMPLE_PROFILE)), model())["status"], "UNRESOLVED")

    def test_example_status_flip_is_still_not_usable(self):
        e = json.load(open(tp.EXAMPLE_PROFILE)); e["status"] = "CONFIGURED"
        r = tp.validate_profile(e, model()); self.assertFalse(r["usable"]); self.assertEqual(r["verdict"], "INCOMPLETE")

    def test_example_only_with_all_fields_still_unusable(self):
        self.p["status"] = "EXAMPLE_ONLY"; r = self.rep(); self.assertFalse(r["usable"]); self.assertEqual(r["verdict"], "EXAMPLE_ONLY")

    def test_valid_profile(self):
        r = self.rep(); self.assertEqual((r["verdict"], r["errors"], r["missing"], r["usable"]), ("VALID", [], [], True))

    def test_missing_fields_listed_exactly(self):
        self.p["target"]["physical_cpus"] = None; self.p["guests"]["vm1_safety"]["image"]["sha256"] = None
        r = self.rep(); self.assertEqual(r["missing"], ["guests.vm1_safety.image.sha256", "target.physical_cpus"]); self.assertEqual(r["verdict"], "INCOMPLETE")

    def test_overcommit_conflicts_rejected(self):
        for mut, frag in ((lambda p: p["guests"]["vm1_safety"].update(memory_mib=7000), "over-allocated"),
                          (lambda p: p["guests"]["vm1_safety"]["cpu"].update(affinity=[1, 2]) or p["guests"]["vm2_observer"]["cpu"].update(affinity=[2, 3]), "cpu 2 assigned"),
                          (lambda p: p["guests"]["vm1_safety"]["cpu"].update(affinity=[0, 1]), "host-reserved"),
                          (lambda p: p["guests"]["vm1_safety"]["cpu"].update(affinity=[1, 99]), "outside physical"),
                          (lambda p: p["guests"]["vm2_observer"].update(devices=[{"id": "uartA", "mode": "passthrough"}]), "assigned to both"),
                          (lambda p: p["guests"]["vm2_observer"].update(devices=[{"id": "nic0", "mode": "passthrough"}]), "not passthrough capable"),
                          (lambda p: p["guests"]["vm2_observer"].update(devices=[{"id": "ghost", "mode": "passthrough"}]), "not on target"),
                          (lambda p: p["target"]["devices"].append({"id": "uartA", "passthrough_capable": True}), "duplicate target device"),
                          (lambda p: p["guests"]["vm1_safety"]["readiness"].update(service_marker="B"), "must differ"),
                          (lambda p: p["guests"].pop("vm2_observer"), "!= enabled model VMs"),
                          (lambda p: p["channels"].pop("safety_evidence_to_observer"), "!= model channels")):
            p = copy.deepcopy(self.p); mut(p)
            self.assertTrue(any(frag in e for e in self.rep(p)["errors"]), frag)

    def test_inventory_import_rules(self):
        inv = {"schema": tp.INV_SCHEMA, "collected_on_target": True, "id": "x", "hardware_model": "m", "cpu_arch": "x86_64", "physical_cpus": 4, "memory_mib": 100, "devices": []}
        f = os.path.join(self.td.name, "inv.json"); json.dump(inv, open(f, "w"))
        t = tp.import_inventory(f); self.assertEqual(t["inventory_sha256"], hb.sha256_file(f))
        for bad in ({"collected_on_target": False}, {"collected_on_target": None}, {"physical_cpus": None}, {"schema": "x"}):
            d = dict(inv); d.update(bad); json.dump(d, open(f, "w"))
            with self.assertRaises(ValueError): tp.import_inventory(f)

    def test_planner_deterministic_and_safety_first(self):
        a, b = tp.plan_allocation(self.p, model()), tp.plan_allocation(copy.deepcopy(self.p), model())
        self.assertEqual(a, b); self.assertEqual(a["status"], "RESOLVED")
        self.assertEqual(a["allocations"]["vm1_safety"]["vcpu_affinity"], [1, 2]); self.assertEqual(a["allocations"]["vm2_observer"]["vcpu_affinity"], [3, 4])
        self.p["guests"]["vm1_safety"]["memory_mib"] = 2049
        self.assertNotEqual(tp.plan_allocation(self.p, model())["allocation_sha256"], a["allocation_sha256"])

    def test_planner_unresolved_not_guessing(self):
        self.p["target"]["physical_cpus"] = 3
        r = tp.plan_allocation(self.p, model()); self.assertEqual(r["status"], "UNRESOLVED")
        p = copy.deepcopy(self.p); p["target"]["physical_cpus"] = 8; p["guests"]["vm2_observer"]["cpu"]["vcpus"] = 7
        self.assertEqual(tp.plan_allocation(p, model())["status"], "UNRESOLVED")

    def test_apply_profile_passes_existing_static_checker(self):
        m, plan, rep = tp.apply_profile(model(), self.p)
        self.p["status"] = "CONFIGURED"
        self.assertEqual(hs.check(m)["errors"], []); self.assertEqual(m["vms"][0]["vcpu_affinity"], [1, 2])
        self.assertEqual(m["channels"][0]["status"], "DEFINED_UNVALIDATED"); self.assertFalse(m.get("authorized_isolated"))

    def test_safety_process_in_observer_still_rejected_after_merge(self):
        m, _, _ = tp.apply_profile(model(), self.p); m["vms"][1]["contains_components"].append("rt_controller")
        self.assertTrue(any("protective process" in e for e in hs.check(m)["errors"]))


class Build(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory(); self.addCleanup(self.td.cleanup)
        self.sdp = os.path.join(self.td.name, "sdp"); os.makedirs(os.path.join(self.sdp, "target/qnx/x86_64/usr/sbin")); _elf(os.path.join(self.sdp, "target/qnx/x86_64/usr/sbin/qvm"))
        self.p = profile(self.td.name); self.m, self.plan, _ = tp.apply_profile(model(), self.p); self.m["authorized_isolated"] = True
        self.m["platform"]["licence"] = "TESTLIC"; self.m["stage"], self.m["stage_evidence"] = "H1", ["fixture"]
        self.out = os.path.join(self.td.name, "o")

    def test_identity_includes_profile_and_allocation_and_goes_stale(self):
        _, man = hb.collect(self.m, self.out, self.sdp, profile=self.p)
        self.assertEqual(man["profile"]["profile_sha256"], tp.canon_sha256(self.p)); self.assertIn("vm1_safety", man["profile"]["allocation"])
        self.assertEqual(hb.verify(man, self.m, self.sdp, profile=self.p), [])
        p2 = copy.deepcopy(self.p); p2["reserved_for_host"]["memory_mib"] = 1025
        self.assertIn("target profile changed since collection", hb.verify(man, self.m, self.sdp, profile=p2))
        self.assertTrue(any("none was supplied" in s for s in hb.verify(man, self.m, self.sdp)))

    def test_identity_differs_between_profiles(self):
        _, a = hb.collect(self.m, self.out, self.sdp, profile=self.p); hb.clean(self.out)
        p2 = copy.deepcopy(self.p); p2["toolchain"]["bsp_version"] = "1"
        _, b = hb.collect(self.m, self.out, self.sdp, profile=p2)
        self.assertNotEqual(a["manifest_identity_sha256"], b["manifest_identity_sha256"])

    def test_unusable_profile_blocks_collect(self):
        p = copy.deepcopy(self.p); p["status"] = "EXAMPLE_ONLY"
        with self.assertRaises(hb.HvBlocked): hb.collect(self.m, self.out, self.sdp, profile=p)

    def test_manifest_without_profile_stale_when_profile_supplied(self):
        _, man = hb.collect(self.m, self.out, self.sdp)
        self.assertTrue(any("without a target profile" in s for s in hb.verify(man, self.m, self.sdp, profile=self.p)))


class Adapter(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory(); self.addCleanup(self.td.cleanup); self.p = profile(self.td.name)
        self.sdp = os.path.join(self.td.name, "sdp"); os.makedirs(os.path.join(self.sdp, "target/qnx/x86_64/usr/sbin")); _elf(os.path.join(self.sdp, "target/qnx/x86_64/usr/sbin/qvm"))
        self.addCleanup(na.unregister_renderer, "TESTVER")

    def test_registry_empty_so_every_version_is_refused(self):
        self.assertEqual(na.supported_versions(), [])
        with self.assertRaises(na.AdapterBlocked) as c: na.generate(self.p, model(), "vm1_safety", self.sdp)
        self.assertIn("unsupported QNX Hypervisor version", str(c.exception))

    def test_renderer_requires_documentation_source(self):
        with self.assertRaises(ValueError): na.register_renderer("V", lambda *a: "x", "")

    def test_gates_in_order(self):
        na.register_renderer("TESTVER", lambda p, a, v: "TEST-ONLY-CONFIG %s" % v, "unit-test stub (not QNX documentation)")
        r = na.generate(self.p, model(), "vm1_safety", self.sdp)
        self.assertEqual(r["profile_sha256"], tp.canon_sha256(self.p)); self.assertEqual(len(r["allocation_sha256"]), 64)
        with self.assertRaises(na.AdapterBlocked): na.generate(self.p, model(), "vm1_safety", None)             # no qvm
        e = json.load(open(tp.EXAMPLE_PROFILE))
        with self.assertRaises(na.AdapterBlocked): na.generate(e, model(), "vm1_safety", self.sdp)              # example profile
        with self.assertRaises(na.AdapterBlocked): na.generate(self.p, model(), "nope", self.sdp)               # unknown guest
        na.register_renderer("TESTVER", lambda p, a, v: "  ", "stub")
        with self.assertRaises(na.AdapterBlocked): na.generate(self.p, model(), "vm1_safety", self.sdp)         # empty output


if __name__ == "__main__":
    unittest.main()
