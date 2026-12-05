"""Host tests for component 14 software path (hv_static_check extensions, hv_channel, hv_build).
HOST ONLY: no QNX, no qvm, no hypervisor was used.  Fake guests are plain python processes and are labelled HOST_TEST_DOUBLE."""
import copy, json, os, sys, tempfile, time, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hv_static_check as hs, hv_build as hb
from pgrt.hv_channel import ChannelValidator, Rejected


def model():
    with open(hs.DEFAULT) as f:
        return json.load(f)


def allocated(td, with_launch=True):
    """A fully allocated model pointing at temp files.  The 'guest images' are placeholder bytes, used only to exercise hashing."""
    d = model()
    # The flat platform.host_cpus/host_memory_mib keys are what the checker actually reads (platform.resources.* is only a
    # fallback), so both must be set here.  Setting only `resources` made this fixture silently depend on whatever host
    # budget the shipped model happened to carry.
    d["platform"].update(hardware="TESTHW", bsp="TESTBSP", licence="TESTLIC",
                         host_cpus=4, host_memory_mib=4096, host_reserved_memory_mib=512,
                         resources={"host_cpus": 4, "host_memory_mib": 4096})
    d["authorized_isolated"] = True
    d["stage"], d["stage_evidence"] = "H1", ["fixture_run_id"]   # test fixture only
    cpu = {"vm1_safety": [0, 1], "vm2_observer": [2, 3]}
    for v in d["vms"]:
        if not v["enabled"]:
            continue
        v["vcpus"], v["vcpu_affinity"] = 2, cpu[v["id"]]
        v["memory"] = {"size_mib": 1024}
        v["devices"] = [{"id": "uart_" + v["id"], "mode": "passthrough"}]
        for kind in ("qvm_config", "guest_image"):
            p = os.path.join(td, v["id"] + "." + kind)
            open(p, "wb").write((v["id"] + kind).encode())
            v[kind + "_ref"] = p
            v[kind + "_sha256"] = hb.sha256_file(p)
        if v["role"] == "observer_hmi_guest":
            v["guest_os"] = "TESTOS"
        if with_launch:
            v["launch"] = {"argv": [sys.executable, "-u", "-c", "import time;print('BOOT');print('SVC');time.sleep(30)"]}
            v["readiness"] = {"boot_marker": "BOOT", "service_marker": "SVC"}
    # A resolved transport must also declare its message spec and cite the installed-product evidence (transport_evidence_ref);
    # both were added to the checker after these fixtures were first written.
    d["channels"][0].update(transport="TESTTRANSPORT", envelope={"msg_id": 7, "version": 1, "max_len": 64, "stale_after_ms": 100},
                            message={"version": 1, "max_len": 64}, transport_evidence_ref="TEST_DOC_SECTION")
    return d


class TestStaticExtensions(unittest.TestCase):
    def test_baseline_still_consistent_and_blocked(self):
        r = hs.check(model())
        self.assertEqual(r["model"], "CONSISTENT")
        self.assertTrue(r["prerequisites_missing"])
        self.assertIn("BLOCKED", r["hypervisor_runtime"])

    def test_allocated_model_consistent(self):
        with tempfile.TemporaryDirectory() as td:
            self.assertEqual(hs.check(allocated(td))["errors"], [])

    def test_cpu_conflict(self):
        with tempfile.TemporaryDirectory() as td:
            d = allocated(td); d["vms"][1]["vcpu_affinity"] = [1, 2]
            self.assertTrue(any("cpu 1" in e for e in hs.check(d)["errors"]))

    def test_cpu_outside_host_and_vcpus_exceed_affinity(self):
        with tempfile.TemporaryDirectory() as td:
            d = allocated(td); d["vms"][1]["vcpu_affinity"] = [2, 9]
            self.assertTrue(any("outside the host" in e for e in hs.check(d)["errors"]))
            d = allocated(td); d["vms"][0]["vcpus"] = 3
            self.assertTrue(any("exceeds its affinity" in e for e in hs.check(d)["errors"]))

    def test_memory_overlap_and_overcommit(self):
        with tempfile.TemporaryDirectory() as td:
            d = allocated(td); d["vms"][0]["memory"] = {"size_mib": 1024, "host_base_mib": 0}; d["vms"][1]["memory"] = {"size_mib": 1024, "host_base_mib": 512}
            self.assertTrue(any("overlap" in e for e in hs.check(d)["errors"]))
            d = allocated(td); d["vms"][0]["memory"] = {"size_mib": 4000}
            self.assertTrue(any("exceeds host_memory_mib" in e for e in hs.check(d)["errors"]))

    def test_passthrough_device_conflict_and_shared_safety_device(self):
        with tempfile.TemporaryDirectory() as td:
            d = allocated(td); d["vms"][1]["devices"] = [{"id": "uart_vm1_safety", "mode": "passthrough"}]
            self.assertTrue(any("assigned to both" in e for e in hs.check(d)["errors"]))
            d = allocated(td); d["vms"][0]["devices"] = [{"id": "x", "mode": "shared_readonly"}]
            self.assertTrue(any("safety guest must not use shared" in e for e in hs.check(d)["errors"]))
            d = allocated(td); d["vms"][0]["devices"] = [{"id": "x", "mode": "bogus"}]
            self.assertTrue(hs.check(d)["errors"])

    def test_protective_process_in_observer_rejected(self):
        d = model(); d["vms"][1]["contains_components"].append("safe_state_manager")
        self.assertTrue(any("protective process" in e for e in hs.check(d)["errors"]))

    def test_safety_guest_disabled_rejected(self):
        d = model(); d["vms"][0]["enabled"] = False
        self.assertIn("safety guest must be enabled", hs.check(d)["errors"])

    def test_cycle_among_non_safety_guests(self):
        d = model(); d["vms"][1]["depends_on"] = ["vm3_dev_sim"]; d["vms"][2]["depends_on"] = ["vm2_observer"]
        self.assertTrue(any("cycle" in e for e in hs.check(d)["errors"]))

    def test_duplicate_vm_and_channel_ids(self):
        d = model(); d["vms"].append(copy.deepcopy(d["vms"][1]))
        self.assertIn("duplicate vm ids", hs.check(d)["errors"])
        d = model(); d["channels"].append(copy.deepcopy(d["channels"][0]))
        self.assertIn("duplicate channel ids", hs.check(d)["errors"])

    def test_safety_traffic_on_observer_channel_rejected(self):
        d = model(); d["channels"][0]["carries"].append("resume")
        self.assertTrue(any("safety-critical" in e for e in hs.check(d)["errors"]))

    def test_static_cannot_claim_validated_channel(self):
        d = model(); d["channels"][0]["status"] = "VALIDATED"
        self.assertTrue(any("may not claim validation" in e for e in hs.check(d)["errors"]))

    def test_incomplete_envelope_rejected(self):
        d = model(); d["channels"][0]["envelope"] = {"msg_id": 1, "version": 1}
        self.assertTrue(any("envelope missing" in e for e in hs.check(d)["errors"]))

    def test_non_positive_resources_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            d = allocated(td); d["vms"][0]["vcpus"] = 0
            self.assertTrue(hs.check(d)["errors"])
            d = allocated(td); d["vms"][0]["vcpus"] = True
            self.assertTrue(hs.check(d)["errors"])


class TestLaunchReadinessValidation(unittest.TestCase):
    def test_invalid_launch_and_readiness_rejected(self):
        for mut in ({"launch": {"argv": []}}, {"launch": {"argv": ["a", ""]}}, {"launch": {}}, {"readiness": {"boot_marker": "X", "service_marker": "X"}}, {"readiness": {"boot_marker": "", "service_marker": "Y"}}, {"readiness": "x"}):
            d = model(); d["vms"][0].update(mut)
            self.assertTrue(hs.check(d)["errors"], mut)


class TestChannelEnvelope(unittest.TestCase):
    ENV = {"msg_id": 7, "version": 1, "max_len": 8, "stale_after_ms": 100}

    def m(self, **kw):
        d = {"msg_id": 7, "version": 1, "seq": 1, "corr": 1, "payload": b"abc"}; d.update(kw); return d

    def test_accept_then_gap_flagged(self):
        v = ChannelValidator(self.ENV)
        self.assertFalse(v.check(self.m(seq=1), 1)["gap"])
        self.assertTrue(v.check(self.m(seq=5), 1)["gap"])

    def test_rejections(self):
        for bad, age in ((self.m(msg_id=8), 1), (self.m(version=2), 1), (self.m(payload=b""), 1), (self.m(payload=b"x" * 9), 1),
                         (self.m(seq=-1), 1), (self.m(corr=None), 1), (self.m(), 101), (self.m(), None), (self.m(), True), ("x", 1), (self.m(payload=5), 1)):
            with self.assertRaises(Rejected, msg=str(bad)):
                ChannelValidator(self.ENV).check(bad, age)

    def test_replay_rejected(self):
        v = ChannelValidator(self.ENV); v.check(self.m(seq=3), 1)
        with self.assertRaises(Rejected): v.check(self.m(seq=3), 1)
        with self.assertRaises(Rejected): v.check(self.m(seq=2), 1)

    def test_incomplete_envelope_refused(self):
        with self.assertRaises(Rejected): ChannelValidator({"msg_id": 1})


class TestPrereqsAndBlocked(unittest.TestCase):
    def test_unavailable_tooling_is_blocked_not_pass(self):
        with tempfile.TemporaryDirectory() as td:
            with self.assertRaises(hb.HvBlocked) as c:
                hb.collect(model(), os.path.join(td, "o"), sdp_base=None)
            self.assertTrue(any("qvm_binary" in m for m in c.exception.missing))
            self.assertFalse(os.path.exists(os.path.join(td, "o", "hv_manifest.json")))

    def test_runtime_blocked_without_launch(self):
        r = hb.run_runtime(model(), {}, sdp_base=None)
        self.assertEqual(r["verdict"], "BLOCKED"); self.assertEqual(r["levels"]["guest_booted"], "NOT_RUN"); self.assertEqual(r["cleanup"], {})

    def test_declared_model_facts_not_treated_as_product(self):
        ids = {x["id"]: x for x in hb.detect_prerequisites(model(), None)}
        self.assertFalse(ids["qvm_binary"]["satisfied"])
        self.assertIn("not verified", ids["platform.hypervisor_product"]["detail"])

    def test_inconsistent_model_refused(self):
        d = model(); d["vms"][0]["depends_on"] = ["vm2_observer"]
        with self.assertRaises(ValueError): hb.collect(d, "/nonexistent", None)

    def test_find_qvm_only_finds_real_file(self):
        with tempfile.TemporaryDirectory() as td:
            self.assertIsNone(hb.find_qvm(td))
            os.makedirs(os.path.join(td, "target", "qnx", "x86_64", "usr", "sbin"))
            self.assertIsNone(hb.find_qvm(td))
            q = os.path.join(td, "target", "qnx", "x86_64", "usr", "sbin", "qvm")
            with open(q, "w") as f:
                f.write("x")                     # a placeholder with no ELF identity: must NOT satisfy the detection
            self.assertIsNone(hb.find_qvm(td), "a non-ELF placeholder in a target directory must not be accepted")
            write_elf(q)                          # now it is a real x86_64 binary
            self.assertEqual(hb.find_qvm(td), q)

    def test_find_qvm_returns_a_normalised_path(self):
        """glob() splices the pattern onto the base verbatim, so on Windows the result mixed separators
        ("...\\target/qnx\\x86_64\\usr\\sbin\\qvm").  That path is written into the hash-bound artifact manifest, so an
        unnormalised value would make the manifest differ between hosts for the same installation.
        Re-applied after the v3 payload (built from a pre-fix base) dropped it."""
        with tempfile.TemporaryDirectory() as td:
            d = os.path.join(td, "target", "qnx", "x86_64", "usr", "sbin")
            os.makedirs(d)
            write_elf(os.path.join(d, "qvm"))     # real x86_64 ELF: the path shape is what this test is about
            got = hb.find_qvm(td)
            self.assertIsNotNone(got)
            self.assertEqual(got, os.path.normpath(got), "find_qvm must return a normalised path")
            self.assertEqual(got, os.path.join(td, "target", "qnx", "x86_64", "usr", "sbin", "qvm"))
            self.assertTrue(got.startswith(os.path.normpath(td)), "result must stay under the SDP base")

    def _elf(self, path, machine):
        """Write a minimal ELF header with the given e_machine so the architecture readers have something real to read.
        Layout: e_ident(16) | e_type(2) | e_machine(2, offset 18) | e_version(4) ... — e_machine must land at byte 18."""
        h = bytearray(b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8))   # e_ident = 16 bytes
        h += (2).to_bytes(2, "little")                                # e_type = ET_EXEC
        h += machine.to_bytes(2, "little")                            # e_machine at offset 18
        h += bytes(20)                                                # rest of the header
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(bytes(h))

    def test_find_qvm_rejects_another_targets_binary(self):
        """The 'Hypervisor Core' package installs qvm for x86_64 AND aarch64le in one go, and os.walk() reaches
        target/qnx/aarch64le first.  Accepting that file as proof that an x86_64 deployment can launch would be exactly the
        false PASS this project must never emit, so the first match must not win."""
        with tempfile.TemporaryDirectory() as td:
            arm = os.path.join(td, "target", "qnx", "aarch64le", "sbin", "qvm")
            x86 = os.path.join(td, "target", "qnx", "x86_64", "sbin", "qvm")
            self._elf(arm, 183)
            self._elf(x86, 62)
            self.assertEqual(hb.find_qvm(td, expected_arch="x86_64"), x86)
            self.assertEqual(hb.find_qvm(td, expected_arch="aarch64"), arm)

    def test_find_qvm_refuses_binary_that_contradicts_its_own_directory(self):
        """Even without a declared deployment arch, a binary whose ELF machine contradicts the target directory it sits in is
        not usable: it means the installation is mixed up, not that the tool is present."""
        with tempfile.TemporaryDirectory() as td:
            wrong = os.path.join(td, "target", "qnx", "x86_64", "sbin", "qvm")
            self._elf(wrong, 183)             # an aarch64 binary in the x86_64 target directory
            self.assertIsNone(hb.find_qvm(td))
            self.assertIsNone(hb.find_qvm(td, expected_arch="x86_64"))

    def test_arch_verdict_distinguishes_unknown_from_mismatch(self):
        """"unknown" (a host tool, a script, a test double) must not be treated as a rejection, otherwise every legitimate
        host tool fails; "mismatch" must not be treated as an acceptance."""
        import hv_static_check as hs
        with tempfile.TemporaryDirectory() as td:
            fake = os.path.join(td, "qvm")
            with open(fake, "w") as f:
                f.write("not an elf")
            self.assertEqual(hs.arch_verdict(fake)[0], "unknown")
            self.assertTrue(hs.arch_consistent(fake, "x86_64")[0], "'unknown' is not proof of being wrong")
            bad = os.path.join(td, "target", "qnx", "x86_64", "sbin", "qvm")
            self._elf(bad, 183)
            self.assertEqual(hs.arch_verdict(bad, "x86_64")[0], "mismatch")
            self.assertFalse(hs.arch_consistent(bad, "x86_64")[0])

    def test_target_binary_with_unreadable_identity_is_refused_when_proof_is_required(self):
        """The report's own limitation, closed: "unknown" is acceptable for a host tool or a test double, but NOT for a
        binary that must run on the target.  A target-directory `qvm` whose ELF identity cannot be read is a corrupt,
        truncated or placeholder file - exactly what a half-finished install or a zero-byte download looks like - and it
        used to be accepted, which reported the hypervisor product as present when nothing runnable was there."""
        import hv_static_check as hs, hv_build as hb, hv_pipeline as hp
        with tempfile.TemporaryDirectory() as td:
            d = os.path.join(td, "target", "qnx", "x86_64", "sbin")
            os.makedirs(d)
            p = os.path.join(d, "qvm")
            with open(p, "wb") as f:
                f.write(b"corrupt, not an ELF at all")
            os.chmod(p, 0o755)
            self.assertEqual(hs.arch_verdict(p, "x86_64")[0], "unknown", "without proof required it stays 'unknown'")
            self.assertEqual(hs.arch_verdict(p, "x86_64", require_proven=True)[0], "mismatch")
            self.assertIsNone(hp.find_tool("qvm", td, expected_arch="x86_64", require_proven=True))
            self.assertIsNone(hb.find_qvm(td, expected_arch="x86_64"))
            # and a genuine x86_64 binary in the same place is still found, so the rule is not just "refuse everything"
            self._elf(p, 62)
            self.assertEqual(hs.arch_verdict(p, "x86_64", require_proven=True)[0], "match")
            self.assertIsNotNone(hp.find_tool("qvm", td, expected_arch="x86_64", require_proven=True))
            self.assertIsNotNone(hb.find_qvm(td, expected_arch="x86_64"))

    def test_arch_verdict_accepts_both_the_name_and_the_number(self):
        """A numeric e_machine (62) is as legitimate a way to name the target as the string form, and comparing a number
        against a name silently reported a perfectly correct binary as a mismatch."""
        import hv_static_check as hs
        with tempfile.TemporaryDirectory() as td:
            p = os.path.join(td, "qvm"); self._elf(p, 62)
            self.assertEqual(hs.arch_verdict(p, 62)[0], "match")
            self.assertEqual(hs.arch_verdict(p, "x86_64")[0], "match")
            self.assertEqual(hs.arch_verdict(p, 183)[0], "mismatch")

    def test_host_tool_is_not_architecture_filtered(self):
        """host/win64/x86_64/usr/bin also lives under an 'x86_64' directory name, but mkifs there is a host PE executable, not
        a QNX target binary.  Filtering it by target architecture silently removed mkifs from the prerequisite list."""
        import hv_static_check as hs
        with tempfile.TemporaryDirectory() as td:
            hostdir = os.path.join(td, "host", "win64", "x86_64", "usr", "bin")
            os.makedirs(hostdir)
            tool = os.path.join(hostdir, "mkifs.exe")
            with open(tool, "wb") as f:
                f.write(b"MZ" + bytes(30))          # a PE, not an ELF
            self.assertIsNone(hs.arch_dir_of(tool), "host tool must not be reported as a target-arch binary")
            self.assertTrue(hs.arch_consistent(tool)[0])


def write_elf(path, machine=62):
    """Write a minimal but REAL ELF header so the architecture readers have an identity to verify.

    This matters since `qvm` detection started requiring a PROVEN identity: a text file named `qvm` inside a target
    directory is now correctly refused as a corrupt/placeholder binary, so a fixture that stubs the toolchain with text
    no longer describes a usable SDP.
    """
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    h = bytearray(b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8))   # e_ident = 16 bytes
    h += (2).to_bytes(2, "little")                                # e_type = ET_EXEC
    h += machine.to_bytes(2, "little")                            # e_machine at offset 18
    h += bytes(20)
    with open(path, "wb") as f:
        f.write(bytes(h))
    os.chmod(path, 0o755)


class Base(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory(); self.addCleanup(self.td.cleanup)
        self.sdp = os.path.join(self.td.name, "sdp", "target", "qnx", "x86_64", "usr", "sbin")
        os.makedirs(self.sdp); write_elf(os.path.join(self.sdp, "qvm"))   # a real x86_64 ELF, not a placeholder
        self.sdp_base = os.path.join(self.td.name, "sdp")
        self.d = allocated(self.td.name)
        self.out = os.path.join(self.td.name, "out")


class TestCollectStaleCleanup(Base):
    def test_collect_binds_hashes(self):
        path, man = hb.collect(self.d, self.out, self.sdp_base)
        self.assertEqual(set(man["vms"]), {"vm1_safety", "vm2_observer"})
        self.assertEqual(man["toolchain"]["qvm_sha256"], hb.sha256_file(os.path.join(self.sdp, "qvm")))
        self.assertEqual(hb.verify(man, self.d, self.sdp_base), [])
        self.assertIn("NOT a hypervisor build", man["meaning"])

    def test_stale_image_config_model_toolchain_rejected(self):
        _, man = hb.collect(self.d, self.out, self.sdp_base)
        open(self.d["vms"][0]["guest_image_ref"], "ab").write(b"x")
        self.assertTrue(any("changed after collection" in s for s in hb.verify(man, self.d, self.sdp_base)))
        d2 = copy.deepcopy(self.d); d2["vms"][0]["vcpus"] = 1
        self.assertIn("deployment model changed since collection", hb.verify(man, d2, self.sdp_base))
        with open(os.path.join(self.sdp, "qvm"), "ab") as f:
            f.write(b"different")          # still a valid x86_64 ELF, different bytes
        self.assertIn("qvm toolchain differs from the collected one", hb.verify(man, self.d, self.sdp_base))

    def test_missing_artifact_and_vm_set_change(self):
        _, man = hb.collect(self.d, self.out, self.sdp_base)
        os.remove(self.d["vms"][1]["qvm_config_ref"])
        self.assertTrue(any("missing" in s for s in hb.verify(man, self.d, self.sdp_base)))
        d2 = copy.deepcopy(self.d); d2["vms"][1]["enabled"] = False
        self.assertTrue(any("enabled VM set" in s for s in hb.verify(man, d2, self.sdp_base)))

    def test_pin_mismatch_blocks_collect(self):
        open(self.d["vms"][0]["guest_image_ref"], "ab").write(b"x")
        with self.assertRaises(hb.HvBlocked) as c: hb.collect(self.d, self.out, self.sdp_base)
        self.assertTrue(any("MISMATCH" in m for m in c.exception.missing))

    def test_clean_only_owned(self):
        foreign = os.path.join(self.td.name, "foreign"); os.makedirs(foreign); open(os.path.join(foreign, "keep"), "w").write("k")
        with self.assertRaises(ValueError): hb.clean(foreign)
        with self.assertRaises(ValueError): hb.collect(self.d, foreign, self.sdp_base)
        self.assertTrue(os.path.exists(os.path.join(foreign, "keep")))
        hb.collect(self.d, self.out, self.sdp_base)
        self.assertIn("hv_manifest.json", hb.clean(self.out)); self.assertFalse(os.path.exists(self.out))

    def test_unauthorized_model_blocked(self):
        # A model at H1 with authorized_isolated=false is now CONTRADICTORY and rejected as such, before any
        # prerequisite is even inspected - authorization cannot be withdrawn while the stage claims H1.
        self.d["authorized_isolated"] = False
        with self.assertRaises(ValueError) as c: hb.collect(self.d, self.out, self.sdp_base)
        self.assertIn("requires authorized_isolated=true", str(c.exception))

    def test_owner_authorization_is_a_hard_prerequisite_at_h0(self):
        # The authorization gate itself is still exercised: at H0 the model is consistent but unauthorized, and
        # `owner_authorization` must appear among the missing prerequisites.
        self.d["authorized_isolated"] = False
        self.d["stage"], self.d["stage_evidence"] = "H0", None
        with self.assertRaises(hb.HvBlocked) as c: hb.collect(self.d, self.out, self.sdp_base)
        self.assertTrue(any("owner_authorization" in m for m in c.exception.missing))


class FakeLauncher:
    """Host-test double: real python subprocess, but flagged non-real so it can never yield runtime PASS."""
    real = False

    def __init__(self, real=False, argv_override=None):
        self.real = real; self.argv_override = argv_override; self.procs = []

    def __call__(self, argv, lines):
        p = hb.OwnedProcess(self.argv_override or argv, lines); self.procs.append(p); return p


class TestRuntime(Base):
    def _run(self, **kw):
        _, man = hb.collect(self.d, self.out, self.sdp_base)
        kw.setdefault("boot_timeout_s", 5); kw.setdefault("service_timeout_s", 5)
        return man, hb.run_runtime(self.d, man, self.sdp_base, **kw)

    def test_double_never_passes_and_cleans_up(self):
        L = FakeLauncher()
        man, r = self._run(launcher=L, scenario=lambda ctx: True)
        self.assertEqual(r["levels"], {k: "PASS" for k in hb.LEVELS})
        self.assertEqual(r["verdict"], "NOT_RUN"); self.assertEqual(r["evidence_class"], "HOST_TEST_DOUBLE")
        self.assertTrue(all(not p.alive() for p in L.procs)); self.assertEqual(len(L.procs), 2)
        self.assertEqual(set(r["cleanup"].values()), {"stopped"})

    def test_real_launcher_flag_with_all_levels_is_pass(self):
        # exercises only the verdict logic with host processes; a real target run is not claimed by this test
        man, r = self._run(launcher=FakeLauncher(real=True), scenario=lambda ctx: True)
        self.assertEqual(r["verdict"], "PASS"); self.assertEqual(r["evidence_class"], "TARGET_RUNTIME")

    def test_scenario_not_run_means_no_pass(self):
        man, r = self._run(launcher=FakeLauncher(real=True))
        self.assertEqual(r["levels"]["scenario_passed"], "NOT_RUN"); self.assertNotEqual(r["verdict"], "PASS")

    def test_scenario_false_or_exception_fails(self):
        self.assertEqual(self._run(launcher=FakeLauncher(), scenario=lambda c: False)[1]["levels"]["scenario_passed"], "FAIL")
        def boom(c): raise RuntimeError("x")
        self.assertEqual(self._run(launcher=FakeLauncher(), scenario=boom)[1]["levels"]["scenario_passed"], "FAIL")

    def test_readiness_timeout_fails_and_cleans(self):
        for v in self.d["vms"]:
            if v["enabled"]: v["readiness"]["service_marker"] = "NEVER_PRINTED"
        _, man = hb.collect(self.d, self.out, self.sdp_base)
        L = FakeLauncher(real=True)
        t0 = time.time(); r = hb.run_runtime(self.d, man, self.sdp_base, boot_timeout_s=2, service_timeout_s=0.5, launcher=L)
        self.assertEqual(r["levels"]["guest_booted"], "FAIL")   # not every enabled guest booted (observer never started)
        self.assertEqual(r["levels"]["guest_service_ready"], "FAIL"); self.assertEqual(r["verdict"], "FAIL")
        self.assertEqual(r["vms"]["vm1_safety"]["timeout"], "service_marker")
        self.assertEqual(len(L.procs), 1, "observer must not start while the safety guest is not ready")
        self.assertTrue(all(not p.alive() for p in L.procs)); self.assertLess(time.time() - t0, 10)

    def test_early_exit_detected_and_cleanup(self):
        L = FakeLauncher(real=True, argv_override=[sys.executable, "-c", "print('BOOT')"])
        man, r = self._run(launcher=L)
        self.assertTrue(r["vms"]["vm1_safety"].get("exited_early")); self.assertEqual(r["verdict"], "FAIL")

    def test_launch_error_fails_closed(self):
        L = FakeLauncher(real=True, argv_override=["/nonexistent/qvm-binary"])
        man, r = self._run(launcher=L)
        self.assertEqual(r["verdict"], "FAIL"); self.assertIn("launch_error", r["vms"]["vm1_safety"])

    def test_stale_artifacts_never_launched(self):
        _, man = hb.collect(self.d, self.out, self.sdp_base)
        open(self.d["vms"][0]["guest_image_ref"], "ab").write(b"x")
        L = FakeLauncher(real=True)
        r = hb.run_runtime(self.d, man, self.sdp_base, launcher=L)
        self.assertEqual(L.procs, [])
        self.assertIn(r["verdict"], ("BLOCKED", "FAIL")); self.assertNotEqual(r["levels"]["build_succeeded"], "PASS")

    def test_inconsistent_model_never_launched(self):
        _, man = hb.collect(self.d, self.out, self.sdp_base)
        self.d["vms"][0]["depends_on"] = ["vm2_observer"]
        L = FakeLauncher(real=True); r = hb.run_runtime(self.d, man, self.sdp_base, launcher=L)
        self.assertEqual((r["verdict"], L.procs), ("FAIL", []))

    def test_missing_launch_argv_is_blocked(self):
        d = allocated(self.td.name, with_launch=False)
        r = hb.run_runtime(d, {}, self.sdp_base, launcher=FakeLauncher(real=True))
        self.assertEqual(r["verdict"], "BLOCKED"); self.assertTrue(any("launch.argv" in m for m in r["blocked"]))

    def test_sigterm_ignoring_process_is_killed(self):
        code = "import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);print('BOOT');print('SVC');time.sleep(60)"
        L = FakeLauncher(real=True, argv_override=[sys.executable, "-u", "-c", code])
        man, r = self._run(launcher=L)
        self.assertTrue(all(not p.alive() for p in L.procs)); self.assertEqual(set(r["cleanup"].values()), {"stopped"})


class TestClassification(unittest.TestCase):
    def test_static_never_implies_runtime_or_isolation(self):
        c = hb.classify("CONSISTENT", hb.detect_prerequisites(model(), None), "NOT_COLLECTED", None)
        self.assertEqual(c["runtime_verdict"], "NOT_RUN"); self.assertFalse(c["isolation_proven"]); self.assertEqual(c["physical_acceptance"], "NOT_RUN")
        self.assertTrue(c["prerequisites_missing"])


class TestMasterIntegration(unittest.TestCase):
    # Component 14's current pipeline (tool/hv_pipeline.py) REPLACES the earlier hv_build.py stage family:
    # S17a stays, S17b-S17d were redefined and S17e-S17g were added. Only S17a is preserved from the older design,
    # so this test asserts the CURRENT ids. The old ids (S17b_hv_config / S17c_hv_build / S17d_hv_artifacts) no longer exist.
    def test_stage_ids_preserved_and_new_stages_present(self):
        sys.path.insert(0, HERE)
        import pg_master as m
        self.assertIn("S17a_hv_static", m.STAGES); self.assertIn("S17_hypervisor", m.STAGES)
        for s in ("S17b_hv_prereq", "S17c_hv_qvmconf", "S17d_hv_build", "S17e_hv_artifacts", "S17f_hv_boot", "S17g_hv_service"):
            self.assertIn(s, m.STAGES)
        self.assertEqual(m.STAGES["S17_hypervisor"][1], ["S17a_hv_static"])
        self.assertTrue(set(m.COMPONENTS[14]["need"]) <= set(m.STAGES))

    def test_stages_blocked_in_this_environment(self):
        import pg_master as m
        caps, why = m.capabilities()
        if caps.get("hypervisor"): self.skipTest("a real hypervisor environment is present")
        self.assertFalse(caps["hypervisor"]); self.assertIn("hypervisor", why)
        # Prerequisite detection executes read-only; it PASSes as a *detection* and the pipeline stages stay BLOCKED
        # because the product, target profile and authorization are absent.
        ctx = {"caps": caps, "why": why}
        st, d = m.stage_hv_prereq(ctx); self.assertEqual(st, "PASS")
        # detection PASS is not readiness: the stage that needs a bootable partition must not be ready.
        # NOTE (2026-12-03): "build" moved to ready when vm2_observer received a real QNX image + hash - that is a
        # GUEST-IMAGE build, not a hypervisor partition.  launch still requires the partition, so it must stay unready.
        self.assertFalse(d["per_stage"]["launch"]["ready"])
        # QVMCONF_GENERATED may legitimately PASS: it is pure text rendering from a verified vendor-derived template and
        # needs no partition.  Every stage that would require actually running something must stay BLOCKED.
        self.assertIn(m._hv_stage("QVMCONF_GENERATED")(ctx)[0], ("PASS", "BLOCKED"))
        # BUILD/ARTIFACTS build and collect GUEST IMAGES with mkifs and need no hypervisor; they may PASS.
        # Everything that would have to actually RUN something must stay BLOCKED without a real partition.
        for s in ("GUEST_BOOTED", "GUEST_SERVICE_READY"):
            st, _ = m._hv_stage(s)(ctx); self.assertEqual(st, "BLOCKED", "%s must not pass without a real partition" % s)
        # and a generation PASS must never aggregate into a runtime claim
        self.assertNotEqual(m.stage_hypervisor_runtime(ctx)[0], "PASS")


class TestGuestImageRecipes(unittest.TestCase):
    """`--name` selects a RECIPE, not just an output directory.

    Regression: before 2026-12-03 there was one hardcoded PROCS list, so `--name vm2_observer` wrote the SAFETY image
    (byte-identical to vm1, sha 869bb2a7) under the observer's name.  Each guest now has an explicit process set, and
    an unknown name is refused instead of silently reusing vm1's recipe.
    """

    def test_observer_recipe_never_contains_the_protective_core(self):
        """The observer guest must not be the safety guest under another name (regression: it was, sha 869bb2a7)."""
        import hv_guest_image as G
        safe, obs = G.RECIPES["vm1_safety"]["procs"], G.RECIPES["vm2_observer"]["procs"]
        self.assertNotEqual(safe, obs)
        for forbidden in ("safe_state_manager", "virtual_cell", "sensor_sim", "rt_controller"):
            self.assertNotIn(forbidden, obs, "the protective core must not run in the observer VM")
        self.assertIn("telemetry_bridge", obs)

    def test_unknown_guest_name_is_refused(self):
        import hv_guest_image as G
        r = G.build("vm9_nonexistent")
        self.assertEqual(r["status"], "REFUSED")
        self.assertIsNone(r.get("sha256"))

    def test_every_recipe_is_named_and_non_empty(self):
        import hv_guest_image as G
        self.assertEqual(G.SAFETY_VM, "vm1_safety")
        for name, rec in G.RECIPES.items():
            self.assertTrue(rec["procs"], name)
            self.assertTrue(all(isinstance(x, str) for x in rec["procs"]), name)


if __name__ == "__main__":
    unittest.main()
