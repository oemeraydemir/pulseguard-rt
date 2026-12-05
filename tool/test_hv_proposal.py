#!/usr/bin/env python3
"""Regression tests for tool/hv_proposal.py - the propose/approve boundary for Component 14.

The point of these tests is the BOUNDARY, not the numbers: a proposal must never become evidence on its own, and approving
one must never be a way to overwrite a decision that was already recorded.  Run: python3 tool/test_hv_proposal.py
"""
import copy, json, os, sys, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hv_proposal as hpv          # noqa: E402
import hv_static_check as sc       # noqa: E402

BASE = json.load(open(sc.DEFAULT, encoding="utf-8"))


def model():
    return copy.deepcopy(BASE)


_UNALLOC = ("vcpus", "vcpu_affinity", "memory", "devices", "qvm_config_ref", "qvm_config_sha256",
            "guest_image_ref", "guest_image_sha256")


def bare_model():
    """A model with nothing approved and nothing allocated.

    The shipped model carries an approved allocation (2026-12-03, `oemer`), so tests that mean "before any decision" must
    strip it explicitly - deep-copying the shipped file would silently turn every one of them into a re-approval test.
    """
    m = model()
    for v in m["vms"]:
        for k in _UNALLOC:
            v[k] = None
        v.pop("guest_image_build", None)
        if v.get("role") == "observer_hmi_guest":
            v["guest_os"] = None
    p = m["platform"]
    for k in ("host_cpus", "host_memory_mib", "host_reserved_memory_mib"):
        p[k] = None
    p.pop("owner_decisions", None)
    return m


class ProposalShape(unittest.TestCase):
    def test_proposal_is_labelled_not_evidence(self):
        p, why = hpv.propose(model(), host={"logical_cpus": 12, "memory_mib": 16384})
        self.assertIn("NOT APPROVED", p["status"]); self.assertIn("NOT EVIDENCE", p["status"])
        self.assertTrue(why)
        self.assertIn("reference_host_warning", p)
        self.assertIn("NOT the intended Hypervisor target", p["reference_host_warning"])

    def test_proposal_never_answers_owner_only_questions(self):
        """A proposal must not invent the licence, the BSP, the hardware model, the observer OS or the transport."""
        p, _ = hpv.propose(model(), host={"logical_cpus": 8, "memory_mib": 8192})
        flat = json.dumps(p["proposed"])
        for k in ("hardware", "bsp", "licence", "guest_os", "transport"):
            self.assertNotIn(k, flat, "a proposal must not propose %r" % k)
        for k in ("platform.hardware", "platform.bsp", "platform.licence", "vm2_observer.guest_os", "channels[].transport"):
            self.assertIn(k, p["left_to_the_owner"])

    def test_split_never_overlaps_and_respects_host_size(self):
        for cpus, mem in ((2, 2048), (4, 4096), (8, 16384), (12, 15150), (16, 32768), (64, 131072)):
            p, _ = hpv.propose(model(), host={"logical_cpus": cpus, "memory_mib": mem})
            a = p["proposed"]["vms"]["vm1_safety"]["vcpu_affinity"]
            b = p["proposed"]["vms"]["vm2_observer"]["vcpu_affinity"]
            self.assertFalse(set(a) & set(b), (cpus, a, b))                    # never share a cpu
            self.assertTrue(all(x < cpus for x in a + b), (cpus, a, b))        # never reference a cpu the host lacks
            self.assertEqual(len(a), p["proposed"]["vms"]["vm1_safety"]["vcpus"])
            self.assertEqual(len(b), p["proposed"]["vms"]["vm2_observer"]["vcpus"])
            sa = p["proposed"]["vms"]["vm1_safety"]["memory"]["size_mib"]
            so = p["proposed"]["vms"]["vm2_observer"]["memory"]["size_mib"]
            self.assertLessEqual(sa + so + p["proposed"]["platform"]["host_reserved_memory_mib"], mem, cpus)

    def test_rationale_matches_the_numbers_it_describes(self):
        """The rationale is prose, so it can silently contradict the values.  It must not: that is how an owner approves a
        split believing it says something else."""
        p, why = hpv.propose(model(), host={"logical_cpus": 12, "memory_mib": 15150})
        text = " ".join(why)
        sa = p["proposed"]["vms"]["vm1_safety"]["memory"]["size_mib"]
        so = p["proposed"]["vms"]["vm2_observer"]["memory"]["size_mib"]
        self.assertIn("%d MiB safety / %d MiB observer" % (sa, so), text)
        self.assertIn("12 logical CPU", text)
        self.assertEqual(p["proposed"]["vms"]["vm1_safety"]["vcpus"], len(p["proposed"]["vms"]["vm1_safety"]["vcpu_affinity"]))

    def test_no_network_device_for_the_safety_guest(self):
        p, _ = hpv.propose(model(), host={"logical_cpus": 12, "memory_mib": 16384})
        ids = [d["id"] for d in p["proposed"]["vms"]["vm1_safety"]["devices"]]
        self.assertFalse(any("net" in i or "peer" in i for i in ids), ids)

    def test_proposal_validates_against_the_real_checker(self):
        p, _ = hpv.propose(model(), host={"logical_cpus": 12, "memory_mib": 15150})
        r = hpv.validate(model(), p)
        self.assertEqual(r["model"], "CONSISTENT", r["errors"])


class ApprovalBoundary(unittest.TestCase):
    def test_apply_requires_a_named_approver(self):
        self.assertEqual(hpv.main(["--apply", "--model", self.tmpmodel()]), 2)     # no --approved-by

    def tmpmodel(self):
        import tempfile
        t = tempfile.mkdtemp(prefix="hvprop_"); self.addCleanup(__import__("shutil").rmtree, t, True)
        p = os.path.join(t, "m.json")
        json.dump(model(), open(p, "w"))
        return p

    def test_apply_refuses_to_overwrite_a_recorded_decision(self):
        m = bare_model()
        for v in m["vms"]:
            if v["id"] == "vm1_safety":
                v.update(vcpus=8, vcpu_affinity=list(range(8)))                 # an earlier, different decision
        p, _ = hpv.propose(m, host={"logical_cpus": 12, "memory_mib": 15150})
        applied, conflicts, why = hpv.apply_proposal(m, p, "tester")
        self.assertTrue(conflicts, "overwriting a recorded allocation must be refused")
        self.assertIn("vm1_safety.vcpus", " ".join(conflicts))

    def test_apply_sets_only_allocation_fields_and_records_who_approved(self):
        m = bare_model()
        p, _ = hpv.propose(m, host={"logical_cpus": 12, "memory_mib": 15150})
        applied, conflicts, why = hpv.apply_proposal(m, p, "OWNER-NAME")
        self.assertEqual(conflicts, [])
        self.assertTrue(applied)
        for v in m["vms"]:
            if v["id"] == "vm1_safety":
                self.assertEqual(v["vcpus"], p["proposed"]["vms"]["vm1_safety"]["vcpus"])
        rec = m["platform"]["owner_decisions"]["allocation"]
        self.assertEqual(rec["approved_by"], "OWNER-NAME")
        self.assertEqual(len(rec["proposal_sha256"]), 64)
        # the things a proposal may NEVER decide must still be unset after an approval
        self.assertIsNone(m["platform"]["licence"]); self.assertIsNone(m["platform"]["bsp"]); self.assertIsNone(m["platform"]["hardware"])
        self.assertIsNone(m["vms"][1]["guest_os"])
        self.assertIsNone(m["channels"][0]["transport"])
        self.assertEqual(m["stage"], "H0"); self.assertFalse(m["authorized_isolated"])

    def test_approval_leaves_the_model_consistent(self):
        m = bare_model()
        p, _ = hpv.propose(m, host={"logical_cpus": 12, "memory_mib": 15150})
        hpv.apply_proposal(m, p, "OWNER-NAME")
        self.assertEqual(sc.check(m)["model"], "CONSISTENT", sc.check(m)["errors"])

    def test_approval_is_write_once_even_when_the_values_agree(self):
        """The conflict check only catches a *differing* value, so a re-run against an identical allocation would sail
        straight through and overwrite who approved and when.  That is the failure this command produced on 2026-12-03
        before it was fixed: a second `--apply --approved-by "someone-else"` rewrote the record and erased the real
        approver.  An approval is write-once."""
        m = bare_model()
        p, _ = hpv.propose(m, host={"logical_cpus": 12, "memory_mib": 15150})
        applied, conflicts, why = hpv.apply_proposal(m, p, "FIRST-OWNER")
        self.assertEqual((conflicts, why), ([], "APPLIED"))
        first = dict(m["platform"]["owner_decisions"]["allocation"])
        # identical proposal, different person: must be refused, and must leave the record untouched
        applied2, conflicts2, why2 = hpv.apply_proposal(m, p, "IMPOSTOR")
        self.assertEqual(why2, "ALREADY_APPLIED")
        self.assertTrue(conflicts2, "a re-approval must report why it was refused")
        self.assertEqual(m["platform"]["owner_decisions"]["allocation"], first,
                         "re-approving must not change a single field of the existing record")

    def test_shipped_model_allocations_are_covered_by_an_approval_record(self):
        """An allocation that appeared without an approval record would be exactly the fabricated evidence this file exists to
        prevent.  The invariant is therefore not "the model ships unallocated" (the owner may legitimately have approved one)
        but "no allocation value exists that an approval record does not account for"."""
        m = json.load(open(sc.DEFAULT, encoding="utf-8"))
        dec = (m["platform"].get("owner_decisions") or {}).get("allocation")
        allocated = [(v["id"], k) for v in m["vms"] if v["id"] in ("vm1_safety", "vm2_observer")
                     for k in ("vcpus", "vcpu_affinity", "memory", "devices") if v.get(k) is not None]
        if not allocated:
            self.assertIsNone(dec, "an approval record with no allocation is stale evidence and must not be shipped")
            return
        self.assertIsNotNone(dec, "the model carries allocations %s but no owner_decisions.allocation record - "
                                  "that is fabricated evidence" % (allocated,))
        self.assertTrue(dec.get("approved_by"), "an approval record must name who approved it")
        self.assertTrue(dec.get("approved_at"), "an approval record must say when it was approved")
        self.assertRegex(dec.get("proposal_sha256") or "", r"^[0-9a-f]{64}$",
                         "an approval record must pin the exact proposal that was approved")
        # the scope must name every field family that was actually filled in: a scope that silently omitted one of them
        # would let a value through that the owner never saw
        scope = (dec.get("scope") or "").lower()
        for vid, k in allocated:
            family = {"vcpus": ("vcpu", "cpu"), "vcpu_affinity": ("affinity",),
                      "memory": ("memory",), "devices": ("device",)}[k]
            self.assertTrue(any(w in scope for w in family),
                            "approval scope does not mention %r, yet %s.%s is set" % (family, vid, k))
        # and the licence must still be the owner's: approving an allocation is not approving a licence
        self.assertIsNone(m["platform"]["licence"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
