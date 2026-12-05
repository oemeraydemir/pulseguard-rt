"""Probe-to-run/session binding for QNX_TARGET provenance.

PROBLEM.  A bundle may claim tier QNX_TARGET.  Before this module the claim was supported by
`target/probe.json` containing the substring "QNX" in `uname` -- an editable JSON file that could be
typed by hand or copied from another run.  That is existence/content checking, not association.

MECHANISM (challenge-response, HMAC-SHA256, single-use nonce).
  1. Host issues a CHALLENGE for one deploy session: a 32-byte random nonce.  Only sha256(nonce) is
     written to the nonce ledger (state "issued").
  2. The nonce is handed to a trusted target-side probe helper, which returns the probe fields
     (uname, target_name, ...) plus a BINDING:
         mac = HMAC-SHA256(key, canonical({v, purpose, session_id, nonce, uname, target_name}))
     `session_id` is the guest lifecycle session id (`run_id` field of every record in
     lifecycle.observations.jsonl, e.g. "guest-1234") so the proof covers THIS guest session.
  3. The bundle builder CONSUMES the nonce, binding sha256(nonce) -> bundle run_id in the ledger.  A
     nonce can be consumed once; a second bundle presenting the same probe fails (NONCE_REUSED).
  4. The verifier recomputes the MAC with the key it holds (never stored in a bundle), checks that
     session_id equals the guest session recorded in the bundle's raw lifecycle JSONL, and checks the
     ledger shows the nonce consumed by exactly THIS run_id.

RESULT STATES (evaluate_binding):
  NOT_APPLICABLE            bundle does not claim QNX_TARGET
  UNBOUND                   no binding block in the probe (legacy / hand-written probe)   -> not authenticated
  KEY_UNAVAILABLE           binding present but the verifier holds no key                 -> not authenticated
  VERIFIED_NO_REPLAY_CHECK  MAC + session valid, but no ledger supplied (copy not excluded) -> not authenticated
  VERIFIED                  MAC + session valid AND ledger binds the nonce to this run_id exactly once
  MISMATCH                  malformed binding, wrong key id, bad MAC, wrong session, nonce unknown /
                            reused / bound to another run                                  -> fail closed
Only VERIFIED authenticates a QNX_TARGET claim.  Everything else is NOT authenticated; MISMATCH is also
a verification failure.

TRUST BOUNDARY (stated plainly; this is NOT remote attestation).
  * HMAC is symmetric: anyone holding the key can mint a valid binding.  It defeats file editing,
    hand-written probes and copying a probe between runs/bundles for parties WITHOUT the key.  It does
    not defend against a compromised target-side helper, a compromised verifier host, or key theft.
  * The ledger is an append-only file on the verifier/collector host.  It is not tamper-proof against an
    attacker with write access to that host.
  * The guest lifecycle harness's own `source.tier` field is a self-claim and is never trusted.
  * A valid binding proves "a holder of the key signed this probe for this session"; it does NOT prove
    the processes ran correctly, that anything was safe, or that physical motion stopped.

KEY LIFECYCLE.  The key (>= 32 random bytes, raw or hex) is generated out-of-band, provisioned to the
target-side probe helper and to the verifier host via a file path (PGRT_PROBE_KEY_FILE or an explicit
argument).  It must never be committed, never copied into a bundle, and should be rotated per target /
per campaign.  `kid` = first 8 hex chars of sha256(key) is carried in the binding only to diagnose a
wrong-key situation.  Nonces are single-use; an expired/unissued nonce is MISMATCH.

No target is contacted by this module.  It performs only local hashing and file I/O.
"""
import datetime, hashlib, hmac, json, os, secrets, sys

BINDING_VERSION = 1
PURPOSE = "pgrt-probe-binding"
STATES = ("NOT_APPLICABLE", "UNBOUND", "KEY_UNAVAILABLE", "VERIFIED_NO_REPLAY_CHECK", "VERIFIED", "MISMATCH")
ENV_KEY_FILE = "PGRT_PROBE_KEY_FILE"
ENV_LEDGER = "PGRT_NONCE_LEDGER"


def _utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def load_key(path=None):
    """Return key bytes or None.  Accepts raw bytes or a hex string; rejects keys shorter than 32 bytes."""
    path = path or os.environ.get(ENV_KEY_FILE)
    if not path or not os.path.isfile(path):
        return None
    try:
        with open(path, "rb") as f:
            raw = f.read().strip()
    except OSError:
        return None
    try:
        k = bytes.fromhex(raw.decode("ascii"))
    except (ValueError, UnicodeDecodeError):
        k = raw
    return k if len(k) >= 32 else None


def key_id(key):
    return hashlib.sha256(key).hexdigest()[:8]


def load_key_class(path=None, key=None):
    """Key custody CLASS declared in the sidecar <keyfile>.meta.json: "TEST", "PRODUCTION" or "UNKNOWN".

    UNKNOWN (never production) when there is no sidecar, it is unreadable, the class is not one of the two values, or its
    kid does not match the key actually used.  The class is a DECLARATION made at keygen time on the verifier's side; it is
    not proof of key custody.  It exists so that a TEST key can never be presented as production authentication."""
    path = path or os.environ.get(ENV_KEY_FILE)
    if not path or key is None:
        return "UNKNOWN"
    try:
        with open(path + ".meta.json", "r", encoding="utf-8") as f:
            meta = json.load(f)
    except (OSError, ValueError):
        return "UNKNOWN"
    if not isinstance(meta, dict) or meta.get("kid") != key_id(key):
        return "UNKNOWN"
    return meta["class"] if meta.get("class") in ("TEST", "PRODUCTION") else "UNKNOWN"


def nonce_hash(nonce_hex):
    return hashlib.sha256(nonce_hex.encode("ascii")).hexdigest()


def _canonical(session_id, nonce, uname, target_name):
    return json.dumps({"v": BINDING_VERSION, "purpose": PURPOSE, "session_id": session_id, "nonce": nonce,
                       "uname": uname, "target_name": target_name},
                      sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")


def _mac(key, session_id, nonce, uname, target_name):
    return hmac.new(key, _canonical(session_id, nonce, uname, target_name), hashlib.sha256).hexdigest()


# ---- ledger --------------------------------------------------------------------------------------
# Restart-safe, append-only, hash-chained JSON-lines file.  Every record carries "prev" = sha256 of the
# previous record's exact line (genesis = 64 zeros).  Consumption is persistent across process restarts
# because it is a durable record (fsync) read back on every check, and check+append run under an exclusive
# file lock so two processes cannot both consume the same nonce.  A broken chain (edited/removed/reordered
# record) makes the whole ledger untrustworthy: every evaluation fails closed (MISMATCH).
# Limits (stated, not hidden): truncating the TAIL of the file or replacing the whole file with an older
# valid copy is not detectable by the chain alone; protect the ledger with host file permissions/backups.
class LedgerError(Exception):
    pass


class AnchorError(LedgerError):
    pass


_GENESIS = "0" * 64
_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def _check_secure(path):
    """Fail closed if an existing ledger/anchor file is a symlink, not a regular file, not owned by the current
    user, or accessible to group/other (POSIX).  On platforms without POSIX ownership/mode the check is limited
    to symlink/regular-file (stated limitation)."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    import stat as _st
    if _st.S_ISLNK(st.st_mode) or not _st.S_ISREG(st.st_mode):
        raise LedgerError("%s is a symlink or not a regular file" % path)
    if hasattr(os, "getuid"):
        if st.st_uid != os.getuid():
            raise LedgerError("%s is not owned by the current user" % path)
        if st.st_mode & 0o077:
            raise LedgerError("%s permissions %o are not private (need 0600)" % (path, st.st_mode & 0o777))


def _fsync_dir(path):
    try:
        fd = os.open(os.path.dirname(os.path.abspath(path)) or ".", os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


def _lock(fd):
    try:
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX)
    except ImportError:
        import msvcrt
        os.lseek(fd, 0, os.SEEK_SET)
        msvcrt.locking(fd, msvcrt.LK_LOCK, 1)


def _unlock(fd):
    try:
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_UN)
    except ImportError:
        import msvcrt
        os.lseek(fd, 0, os.SEEK_SET)
        try:
            msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
        except OSError:
            pass


def _parse_chain(raw):
    """Return (records, last_line_hash).  Raises LedgerError on any chain/format violation."""
    recs, prev = [], _GENESIS
    for ln in raw.split(b"\n"):
        if not ln.strip():
            continue
        try:
            r = json.loads(ln.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise LedgerError("ledger line is not valid JSON")
        if not isinstance(r, dict) or r.get("prev") != prev:
            raise LedgerError("ledger hash chain broken (record edited, removed or reordered)")
        recs.append(r)
        prev = hashlib.sha256(ln).hexdigest()
    return recs, prev


# ---- rollback anchors --------------------------------------------------------------------------
# A hash chain proves internal consistency but cannot, by itself, detect that the WHOLE ledger was replaced by
# an older valid copy.  Rollback resistance needs state the attacker cannot restore together with the ledger.
#   FileHeadAnchor    <ledger>.head (count + last hash), updated atomically after every append.  Detects tail
#                     truncation, a ledger replaced without its head, and a stale head.  It lives in the SAME
#                     trust domain as the ledger: an attacker who can restore BOTH files (e.g. from a backup)
#                     is NOT detected.  It is reported as such and never as rollback-resistant.
#   ExternalAnchor    adapter over a genuinely independent monotonic authority (TPM NV counter, secure element,
#                     HSM, or a remote notary).  The provider object must implement read() -> {"count","last"} | None
#                     and advance(count, last) and must itself be rollback-resistant; this module cannot verify
#                     that property.  Register with register_external_anchor().  Only then is the anchor "strong".
class FileHeadAnchor:
    strong = False
    strength = "LOCAL_FILE (same trust domain): detects truncation/partial rollback; does NOT resist restoring ledger+head together"

    def __init__(self, ledger_path):
        self.path = ledger_path + ".head"

    def read(self):
        _check_secure(self.path)
        try:
            with open(self.path, "rb") as f:
                d = json.loads(f.read().decode("utf-8"))
        except FileNotFoundError:
            return None
        except (ValueError, UnicodeDecodeError, OSError):
            raise AnchorError("ledger head anchor unreadable or malformed")
        if not isinstance(d, dict) or not isinstance(d.get("count"), int) or isinstance(d.get("count"), bool) \
                or not isinstance(d.get("last"), str):
            raise AnchorError("ledger head anchor malformed")
        return d

    def advance(self, count, last):
        tmp = self.path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | _NOFOLLOW, 0o600)
        try:
            os.write(fd, json.dumps({"count": count, "last": last}, sort_keys=True).encode("utf-8"))
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp, self.path)
        _fsync_dir(self.path)


class ExternalAnchor:
    strong = True

    def __init__(self, provider, name):
        self.provider, self.name = provider, name
        self.strength = "EXTERNAL(%s): rollback resistance is provided by the external authority, not verified here" % name

    def read(self):
        try:
            return self.provider.read()
        except Exception as ex:
            raise AnchorError("external anchor %s read failed: %s" % (self.name, ex))

    def advance(self, count, last):
        try:
            self.provider.advance(count, last)
        except Exception as ex:
            raise AnchorError("external anchor %s advance failed: %s" % (self.name, ex))


_EXTERNAL = {"anchor": None}


def register_external_anchor(provider, name):
    """Install a TPM/secure-element/remote-authority backed anchor (see ExternalAnchor).  Until one is
    registered no rollback resistance is claimed."""
    _EXTERNAL["anchor"] = ExternalAnchor(provider, name)


def get_anchor(ledger_path):
    return _EXTERNAL["anchor"] or FileHeadAnchor(ledger_path)


def _check_anchor(anchor, count, last, allow_heal):
    """Compare the ledger state with the anchor.  Returns True if the anchor must be advanced (healed)."""
    head = anchor.read()
    if head is None:
        if count > 0:
            raise AnchorError("ledger has %d record(s) but the anchor is missing (anchor deleted or ledger replaced)" % count)
        return False
    if head["count"] == count and head["last"] == last:
        return False
    if head["count"] > count:
        raise AnchorError("ROLLBACK/TRUNCATION: anchor records %d entries, ledger has %d" % (head["count"], count))
    if head["count"] == count:
        raise AnchorError("ledger content differs from the anchor at the same length")
    if head["count"] == count - 1 and allow_heal:
        return True                       # crash between append and anchor update: heal exactly one record
    raise AnchorError("ledger is ahead of the anchor by %d record(s); manual review required" % (count - head["count"]))


def _read_secure(path):
    _check_secure(path)
    fd = os.open(path, os.O_RDONLY | _NOFOLLOW)
    try:
        raw = b""
        while True:
            chunk = os.read(fd, 1 << 20)
            if not chunk:
                break
            raw += chunk
        return raw
    finally:
        os.close(fd)


def _ledger_read(path):
    """Read-only verification: secure file, valid chain, anchor consistent.  Raises LedgerError otherwise."""
    if not path or not os.path.isfile(path):
        return []
    raw = _read_secure(path)
    if raw and not raw.endswith(b"\n"):
        raise LedgerError("ledger ends with a partial record (torn write or truncation)")
    recs, last = _parse_chain(raw)
    _check_anchor(get_anchor(path), len(recs), last, allow_heal=True)
    return recs


def _ledger_locked_append(path, make_rec, precheck=None):
    """Under an exclusive lock: verify file safety + chain + anchor, run precheck(records) -> (ok, reason), append
    the record built by make_rec(), fsync file and directory, advance the anchor.  Returns (ok, reason).  ANY
    integrity problem fails closed (False, reason): consumption state that cannot be trusted authenticates nothing."""
    d = os.path.dirname(os.path.abspath(path))
    try:
        if not os.path.isdir(d):
            os.makedirs(d, mode=0o700, exist_ok=True)
        _check_secure(path)
        fd = os.open(path, os.O_RDWR | os.O_CREAT | _NOFOLLOW, 0o600)
    except (LedgerError, OSError) as ex:
        return False, "ledger integrity failure: %s" % ex
    try:
        _lock(fd)
        try:
            raw = b""
            while True:
                chunk = os.read(fd, 1 << 20)
                if not chunk:
                    break
                raw += chunk
            if raw and not raw.endswith(b"\n"):
                raise LedgerError("ledger ends with a partial record (torn write or truncation)")
            recs, prev = _parse_chain(raw)
            anchor = get_anchor(path)
            if _check_anchor(anchor, len(recs), prev, allow_heal=True):
                anchor.advance(len(recs), prev)
            if precheck:
                ok, why = precheck(recs)
                if not ok:
                    return False, why
            rec = make_rec(); rec["prev"] = prev
            line = (json.dumps(rec, sort_keys=True) + "\n").encode("utf-8")
            os.lseek(fd, 0, os.SEEK_END)
            os.write(fd, line)
            os.fsync(fd)
            _fsync_dir(path)
            anchor.advance(len(recs) + 1, hashlib.sha256(line.rstrip(b"\n")).hexdigest())
            return True, ""
        finally:
            _unlock(fd)
    except LedgerError as ex:
        return False, "ledger integrity failure: %s" % ex
    except OSError as ex:
        return False, "ledger I/O failure: %s" % ex
    finally:
        os.close(fd)


def issue_challenge(ledger_path):
    """Create a fresh single-use nonce for one deploy session and record only its hash."""
    nonce = secrets.token_hex(32)
    ok, why = _ledger_locked_append(ledger_path, lambda: {"op": "issue", "nonce_sha256": nonce_hash(nonce), "utc": _utc()})
    if not ok:
        raise LedgerError(why)
    return nonce


def consume_nonce(ledger_path, nonce, run_id):
    """Bind an issued nonce to `run_id` exactly once, durably (survives restarts).  Returns (ok, reason)."""
    h = nonce_hash(nonce)
    def pre(recs):
        if not any(r.get("op") == "issue" and r.get("nonce_sha256") == h for r in recs):
            return False, "nonce was never issued by this ledger"
        if any(r.get("op") == "consume" and r.get("nonce_sha256") == h for r in recs):
            return False, "nonce already consumed (NONCE_REUSED)"
        return True, ""
    return _ledger_locked_append(ledger_path, lambda: {"op": "consume", "nonce_sha256": h, "run_id": run_id, "utc": _utc()}, pre)


# ---- target-side reference signer ----------------------------------------------------------------
def sign_probe(key, session_id, nonce, uname, target_name):
    """Reference implementation of the trusted probe helper's signing step (run where the key lives)."""
    return {"v": BINDING_VERSION, "purpose": PURPOSE, "session_id": session_id, "nonce": nonce,
            "kid": key_id(key), "mac": _mac(key, session_id, nonce, uname, target_name)}


# ---- verification --------------------------------------------------------------------------------
def _evaluate_binding_core(probe, session_ids, run_id, key=None, ledger_path=None, require_strong_anchor=None):
    """Evaluate the probe's binding.  Never raises.  Returns {"state", "reasons", "authenticated"}.

    probe        parsed target/probe.json (any JSON value; anything non-dict is MISMATCH-free UNBOUND)
    session_ids  set of guest session ids found in the bundle's raw lifecycle JSONL (may be empty)
    run_id       the bundle's run_id (must match what the ledger bound the nonce to)
    """
    def res(state, *why):
        return {"state": state, "reasons": [w for w in why if w], "authenticated": state == "VERIFIED"}
    try:
        if not isinstance(probe, dict):
            return res("UNBOUND", "probe is absent or not an object")
        b = probe.get("binding")
        if b is None:
            return res("UNBOUND", "probe carries no binding (legacy or hand-written probe)")
        if not isinstance(b, dict):
            return res("MISMATCH", "binding is not an object")
        need = ("v", "purpose", "session_id", "nonce", "kid", "mac")
        miss = [k for k in need if not isinstance(b.get(k), (str, int)) or isinstance(b.get(k), bool)]
        if miss or b.get("v") != BINDING_VERSION or b.get("purpose") != PURPOSE:
            return res("MISMATCH", "malformed binding (missing/invalid: %s)" % (",".join(miss) or "version/purpose"))
        uname, tname = probe.get("uname"), probe.get("target_name", probe.get("target"))
        if not isinstance(uname, str) or not uname or not isinstance(tname, str) or not tname:
            return res("MISMATCH", "probe uname/target_name missing; binding cannot cover them")
        if "QNX" not in uname:
            return res("MISMATCH", "probe uname does not identify QNX")
        if key is None:
            return res("KEY_UNAVAILABLE", "no verification key supplied; association cannot be checked")
        if b["kid"] != key_id(key):
            return res("MISMATCH", "binding was made with a different key (kid mismatch)")
        want = _mac(key, b["session_id"], b["nonce"], uname, tname)
        if not hmac.compare_digest(want, str(b["mac"])):
            return res("MISMATCH", "MAC invalid: probe was edited, forged or signed for different content")
        if session_ids:
            if set(session_ids) != {b["session_id"]}:
                return res("MISMATCH", "binding session_id %r != guest session(s) in this bundle %r"
                           % (b["session_id"], sorted(session_ids)))
        else:
            return res("MISMATCH", "bundle has no guest lifecycle session id to bind the probe to")
        if not ledger_path or not os.path.isfile(ledger_path):
            return res("VERIFIED_NO_REPLAY_CHECK", "MAC and session valid; no nonce ledger, so probe reuse across runs is not excluded")
        h = nonce_hash(b["nonce"])
        try:
            recs = _ledger_read(ledger_path)
        except LedgerError as ex:
            return res("MISMATCH", "nonce ledger integrity failure: %s" % ex)
        if not any(r.get("op") == "issue" and r.get("nonce_sha256") == h for r in recs):
            return res("MISMATCH", "nonce was never issued (stale or foreign probe)")
        cons = [r for r in recs if r.get("op") == "consume" and r.get("nonce_sha256") == h]
        if len(cons) != 1:
            return res("MISMATCH", "nonce consumed %d times (expected exactly once)" % len(cons))
        if cons[0].get("run_id") != run_id:
            return res("MISMATCH", "nonce is bound to a different run (%r)" % cons[0].get("run_id"))
        anchor = get_anchor(ledger_path)
        strong = bool(getattr(anchor, "strong", False))
        need_strong = require_strong_anchor if require_strong_anchor is not None else os.environ.get("PGRT_REQUIRE_STRONG_ANCHOR") == "1"
        if need_strong and not strong:
            return res("VERIFIED_NO_REPLAY_CHECK", "a rollback-resistant (external) anchor is required but only a same-trust-domain file anchor is available")
        out = res("VERIFIED", "MAC valid, session matches, nonce bound to this run exactly once (authenticates identity only)",
                  "rollback protection: " + anchor.strength)
        out["rollback_protection"] = anchor.strength
        out["rollback_resistant"] = strong
        return out
    except Exception as exc:   # never let a malformed bundle crash the verifier
        return res("MISMATCH", "binding evaluation error: %s" % exc)


def evaluate_binding(probe, session_ids, run_id, key=None, ledger_path=None, require_strong_anchor=None, key_class=None):
    """Public entry.  Adds the key custody class to the core result.  `authenticated` still means only "a key the verifier
    holds validated this probe"; `production_authenticated` additionally requires that key to be declared PRODUCTION.  A TEST or
    UNKNOWN-class key therefore never yields production_authenticated (and is not evidence of physical or target execution)."""
    r = _evaluate_binding_core(probe, session_ids, run_id, key=key, ledger_path=ledger_path, require_strong_anchor=require_strong_anchor)
    kc = "NONE" if key is None else (key_class if key_class in ("TEST", "PRODUCTION") else "UNKNOWN")
    r["key_class"] = kc
    r["production_authenticated"] = bool(r.get("authenticated")) and kc == "PRODUCTION"
    if r.get("authenticated") and kc != "PRODUCTION":
        r["reasons"] = list(r.get("reasons", [])) + ["key class is %s: NOT production authentication" % kc]
    return r


def keygen(path, key_class, rotates_kid=None):
    """Create a 32-byte random key file (hex, mode 0600) plus a sidecar <path>.meta.json {kid, class, created, rotates_kid}.
    class TEST is a NON-PRODUCTION key for exercising the workflow (the verifier output says nothing more than 'authenticated by
    a key'; a TEST key must never be used for a bundle that is presented as production evidence).  PRODUCTION keys must be
    generated on the owner's key-custody host, never committed, never copied into a bundle.  Refuses to overwrite an existing key
    (rotation = a NEW file whose meta names the key it rotates)."""
    if key_class not in ("TEST", "PRODUCTION"):
        print("key class must be TEST or PRODUCTION", file=sys.stderr); return 2
    if os.path.exists(path) or os.path.exists(path + ".meta.json"):
        print("refusing to overwrite an existing key or metadata file", file=sys.stderr); return 1
    key = secrets.token_bytes(32)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f: f.write(key.hex() + "\n")
    meta = {"kid": key_id(key), "class": key_class, "created": _utc(), "rotates_kid": rotates_kid,
            "non_production": key_class == "TEST", "note": "the key itself is NOT in this file"}
    with open(path + ".meta.json", "w") as f: json.dump(meta, f, indent=1)
    print(json.dumps(meta)); return 0


def main(argv=None):
    a = list(sys.argv[1:] if argv is None else argv)
    if a[:1] == ["challenge"] and len(a) == 2:
        print(issue_challenge(a[1])); return 0
    if a[:1] == ["sign"] and len(a) == 6:     # sign <keyfile> <session_id> <nonce> <uname> <target_name>
        k = load_key(a[1])
        if k is None: print("key unavailable or shorter than 32 bytes", file=sys.stderr); return 1
        print(json.dumps(sign_probe(k, a[2], a[3], a[4], a[5]))); return 0
    if a[:1] == ["keygen"] and len(a) in (3, 4):     # keygen <keyfile> TEST|PRODUCTION [rotates_kid]
        return keygen(a[1], a[2], a[3] if len(a) == 4 else None)
    print("usage: python -m pgrt.probe_binding challenge <ledger> | sign <keyfile> <session_id> <nonce> <uname> <target_name> | keygen <keyfile> TEST|PRODUCTION [rotates_kid]")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
