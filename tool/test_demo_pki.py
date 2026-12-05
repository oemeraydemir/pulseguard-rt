#!/usr/bin/env python3
"""Tests for tool/demo_pki.py.  EVIDENCE CLASS: DEMO/TEST -- self-issued identities; never production authentication."""
import datetime as dt, json, os, shutil, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import demo_pki as pki  # noqa: E402


@unittest.skipUnless(pki.HAVE_CRYPTO, "cryptography not installed")
class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.assertEqual(pki.init(self.d)["status"], "OK")
        self.root = open(os.path.join(self.d, "root.crt"), "rb").read()
        self.ledger = os.path.join(self.d, "ledger.txt")

    def tearDown(self):
        shutil.rmtree(self.d)

    def env(self, who="PGRT-VM-SAFETY-001", **p):
        return pki.sign(self.d, who, p or {"event": "boot"})

    def test_valid_and_always_demo_class(self):
        r = pki.verify(self.env(), self.root, expect_id="PGRT-VM-SAFETY-001", ledger=self.ledger)
        self.assertEqual((r["status"], r["key_class"], r["production_authenticated"]), ("VERIFIED", "DEMO", False))

    def test_each_identity_signs_as_itself(self):
        for who, role in pki.IDENTITIES.items():
            e = self.env(who)
            self.assertEqual(e["payload"]["role"], role)
            self.assertEqual(pki.verify(e, self.root, expect_id=who)["status"], "VERIFIED")

    def test_wrong_identity_rejected(self):
        r = pki.verify(self.env("PGRT-VM-OBSERVER-001"), self.root, expect_id="PGRT-VM-SAFETY-001")
        self.assertEqual(r["status"], "INVALID"); self.assertIn("expected", r["problems"][0])

    def test_tampered_payload_rejected(self):
        e = self.env(); e["payload"]["event"] = "forged"
        self.assertIn("signature does not match the payload", pki.verify(e, self.root)["problems"])

    def test_relabelled_signer_rejected(self):
        e = self.env("PGRT-VM-OBSERVER-001"); e["payload"]["signer_id"] = "PGRT-VM-SAFETY-001"
        self.assertEqual(pki.verify(e, self.root)["status"], "INVALID")

    def test_foreign_root_rejected(self):
        other = tempfile.mkdtemp()
        try:
            pki.init(other)
            r = pki.verify(self.env(), open(os.path.join(other, "root.crt"), "rb").read())
            self.assertEqual(r["status"], "INVALID")
        finally:
            shutil.rmtree(other)

    def test_expired_certificate_rejected(self):
        r = pki.verify(self.env(), self.root, now=pki._utc() + dt.timedelta(days=90))
        self.assertIn("certificate outside its validity window", r["problems"])

    def test_replay_rejected_by_nonce_ledger(self):
        e = self.env()
        self.assertEqual(pki.verify(e, self.root, ledger=self.ledger)["status"], "VERIFIED")
        r = pki.verify(e, self.root, ledger=self.ledger)
        self.assertEqual(r["status"], "INVALID"); self.assertIn("replay", r["problems"][0])

    def test_fresh_session_each_boot(self):
        a, b = self.env(), self.env()
        self.assertNotEqual(a["payload"]["session_id"], b["payload"]["session_id"])
        self.assertNotEqual(a["payload"]["nonce"], b["payload"]["nonce"])

    def test_malformed_envelope_is_invalid_not_a_crash(self):
        self.assertEqual(pki.verify({"payload": {}}, self.root)["status"], "INVALID")

    def test_bundle_binding_detects_later_change(self):
        run = os.path.join(self.d, "run1"); os.makedirs(run)
        open(os.path.join(run, "manifest.json"), "w").write('{"files":{}}')
        e = pki.sign_bundle(self.d, "PGRT-VM-SAFETY-001", run)
        self.assertEqual(pki.verify_bundle(e, self.root, run)["status"], "VERIFIED")
        open(os.path.join(run, "manifest.json"), "w").write('{"files":{"x":1}}')
        r = pki.verify_bundle(e, self.root, run)
        self.assertEqual(r["status"], "INVALID"); self.assertIn("changed after it was signed", r["problems"][0])

    def test_private_keys_are_not_world_readable(self):
        keys = [f for f in os.listdir(self.d) if f.endswith(".key")]
        self.assertTrue(keys, "no private keys were issued")
        if os.name == "posix":
            for f in keys:
                self.assertEqual(os.stat(os.path.join(self.d, f)).st_mode & 0o077, 0, f)
        else:
            # Windows ignores the POSIX mode argument of os.open(): st_mode reports 0666
            # for every file, so a stat assertion would test the filesystem, not the code.
            # Check the behaviour that is portable: key creation requests 0600.
            from unittest import mock
            d2 = tempfile.mkdtemp()
            try:
                with mock.patch.object(pki.os, "open", wraps=os.open) as opened:
                    pki.init(d2)
                modes = [c.args[2] for c in opened.call_args_list
                         if len(c.args) >= 3 and isinstance(c.args[0], (str, bytes, os.PathLike))
                         and os.fspath(c.args[0]).endswith(".key")]
            finally:
                shutil.rmtree(d2)
            self.assertTrue(modes, "no os.open call created a .key")
            self.assertEqual(modes, [0o600] * len(modes), modes)

    def test_valid_signature_but_claiming_another_identity_rejected(self):
        # the observer's own key signs a payload that names the safety VM: the signature is valid, the claim is not
        import base64
        from cryptography.hazmat.primitives import serialization
        with open(os.path.join(self.d, "PGRT-VM-OBSERVER-001.key"), "rb") as f:
            key = serialization.load_pem_private_key(f.read(), None)
        with open(os.path.join(self.d, "PGRT-VM-OBSERVER-001.crt")) as f:
            crt = f.read()
        body = {"signer_id": "PGRT-VM-SAFETY-001", "role": "safety_vm", "key_class": "DEMO", "nonce": "n1", "event": "boot"}
        env = {"payload": body, "signer_cert": crt, "sig": base64.b64encode(key.sign(pki._canon(body))).decode()}
        r = pki.verify(env, self.root)
        self.assertEqual(r["status"], "INVALID")
        self.assertIn("payload signer_id does not match the certificate subject", r["problems"])

    def test_unknown_identity_cannot_sign(self):
        with self.assertRaises(ValueError):
            pki.sign(self.d, "PGRT-ROGUE-999", {})


if __name__ == "__main__":
    unittest.main(verbosity=1)
