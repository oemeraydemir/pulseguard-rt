"""Evidence bundle: unique run directory, manifest with SHA-256 of every file, and an independent verifier."""
import datetime, hashlib, json, os, subprocess
from .io import read_json, write_json, read_lines
from .schema import (SCHEMA_VERSION, TIER_QNX_TARGET, TIER_HOST_MODEL, TIERS, OBSERVED_TYPES, validate_event)

def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()

def git_info(repo):
    def g(*a):
        try: return subprocess.run(["git", "-C", repo] + list(a), capture_output=True, text=True).stdout.strip()
        except OSError: return ""
    return {"commit": g("rev-parse", "HEAD"), "branch": g("branch", "--show-current"), "status": g("status", "--short")}

def new_run_dir(root, repo, target_name):
    g = git_info(repo); short = (g["commit"] or "nogit")[:7]
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    base = "run_%s_%s_%s" % (stamp, short, target_name)
    run_id, n = base, 1
    while os.path.exists(os.path.join(root, run_id)):
        n += 1; run_id = "%s_%d" % (base, n)
    d = os.path.join(root, run_id)
    for sub in ("logs", "bin", "events", "raw", "source", "target"): os.makedirs(os.path.join(d, sub))
    return run_id, d, g

def write_manifest(rundir, run_id, tier):
    files = {}
    for dp, _, fn in os.walk(rundir):
        for f in sorted(fn):
            p = os.path.join(dp, f); rel = os.path.relpath(p, rundir).replace("\\", "/")
            if rel != "manifest.json": files[rel] = sha256_file(p)
    m = {"schema_version": SCHEMA_VERSION, "run_id": run_id, "tier": tier,
         "created_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(), "files": files}
    write_json(os.path.join(rundir, "manifest.json"), m)
    return m

def validate_measurement(m, tier, rundir):
    """Provenance rules for a latency/jitter record. Returns list of problems (empty = acceptable)."""
    pr = []
    raw = os.path.join(rundir, m.get("raw_file", "")) if m.get("raw_file") else ""
    if not raw or not os.path.exists(raw): return ["raw measurement file missing"]
    if sha256_file(raw) != m.get("raw_sha256"): pr.append("raw_sha256 does not match raw file")
    if m.get("measured_on") != tier: pr.append("measured_on %r != run tier %r" % (m.get("measured_on"), tier))
    if m.get("rt_claim") is not False: pr.append("rt_claim must be false (no hard-real-time/certification claims)")
    try: rawj = read_json(raw)
    except ValueError: return pr + ["raw file is not JSON"]
    if m.get("measured_on") == TIER_QNX_TARGET:
        if rawj.get("platform") != "qnx": pr.append("raw file platform is %r (a QNX-built measurement program writes platform=qnx)" % rawj.get("platform"))
    else:
        if str(m.get("name", "")).startswith("qnx"): pr.append("non-QNX tier must not carry a qnx_* measurement name")
    return pr

# ---------------------------------------------------------------------------------------------
# Verification. Typed problems let callers (CLI --json, Cockpit) tell apart:
#   VERIFIED       manifest present, every hash matches, events/tier/measurement checks pass
#   PARTIAL        manifest ok but something could not be strictly checked (legacy event schema, no events file)
#   NO_MANIFEST    no manifest.json: integrity of the files cannot be shown (older bundle)
#   HASH_MISMATCH  a file listed in the manifest is modified or missing
#   INVALID        structural/consistency problem (bad paths, symlinks, events, tier claim, measurements)
#   NOT_AVAILABLE  the run directory cannot be verified at all (missing, outside root, symlink, ..)
# `grade` says what the data is: SYNTHETIC_TEST_DATA (summary.synthetic == true) is never real evidence.
# ---------------------------------------------------------------------------------------------
STATUSES = ("VERIFIED", "PARTIAL", "NO_MANIFEST", "HASH_MISMATCH", "INVALID", "NOT_AVAILABLE")

def check_run_path(rundir, evidence_root):
    """Return (ok, reason). The run dir must be a real directory inside evidence_root: no '..', no symlinks, no escape."""
    if not rundir or not evidence_root: return False, "run directory or evidence root not given"
    if ".." in rundir.replace("\\", "/").split("/"): return False, "path contains '..'"
    root = os.path.abspath(evidence_root); run = os.path.abspath(rundir)
    if not os.path.isdir(root): return False, "evidence root is not a directory"
    if os.path.islink(root): return False, "evidence root is a symlink"
    try:
        if os.path.commonpath([os.path.realpath(root), os.path.realpath(run)]) != os.path.realpath(root): return False, "run directory is outside the evidence root"
        rel = os.path.relpath(run, root)
    except ValueError: return False, "run directory is outside the evidence root"
    if rel.startswith("..") or rel == ".": return False, "run directory is outside the evidence root"
    cur = root
    for part in rel.replace("\\", "/").split("/"):
        cur = os.path.join(cur, part)
        if os.path.islink(cur): return False, "symlink in run path: " + part
    if not os.path.isdir(run): return False, "run directory does not exist"
    return True, ""

def _safe_rel(rel):
    n = rel.replace("\\", "/")
    return not (os.path.isabs(rel) or n.startswith("/") or ".." in n.split("/") or (len(n) > 1 and n[1] == ":") or "\\" in rel)

def _guest_session_ids(rundir):
    """Guest session ids recorded in the bundle's own raw lifecycle JSONL (empty set if none)."""
    from .lifecycle_import import parse_lifecycle_jsonl
    try: return set(parse_lifecycle_jsonl(os.path.join(rundir, "raw", "lifecycle.observations.jsonl")).session_ids)
    except Exception: return set()

def _collect(rundir, probe_key=None, nonce_ledger=None, require_bound_target=False, probe_key_class=None, require_production_key=False):
    """Return (problems[(kind,msg)], meta). Never raises on malformed bundle content."""
    P = []; meta = {"tier": None, "target_binding": {"state": "NOT_APPLICABLE", "reasons": [], "authenticated": False}, "files_checked": 0, "manifest_present": False, "events_checked": 0, "legacy_events": False, "synthetic": False, "events_missing": False}
    def add(k, m): P.append((k, m))
    mp = os.path.join(rundir, "manifest.json")
    man = None
    if not os.path.exists(mp): add("MANIFEST_MISSING", "manifest.json missing")
    else:
        meta["manifest_present"] = True
        try: man = read_json(mp)
        except (ValueError, OSError): add("INVALID", "manifest.json unreadable")
        if man is not None and not isinstance(man.get("files"), dict): add("INVALID", "manifest.json has no files{}"); man = None
    if man:
        for rel, h in man["files"].items():
            if not _safe_rel(str(rel)): add("PATH", "unsafe path in manifest: %r" % rel); continue
            p = os.path.join(rundir, rel)
            if os.path.islink(p): add("PATH", "symlink inside bundle: " + rel); continue
            if not os.path.exists(p): add("HASH", "file missing: " + rel)
            else:
                meta["files_checked"] += 1
                if sha256_file(p) != h: add("HASH", "hash mismatch (modified after run): " + rel)
        cur = set()
        for dp, dn, fn in os.walk(rundir):
            for f in fn + dn:
                pp = os.path.join(dp, f)
                if os.path.islink(pp): add("PATH", "symlink inside bundle: " + os.path.relpath(pp, rundir).replace("\\", "/"))
            for f in fn: cur.add(os.path.relpath(os.path.join(dp, f), rundir).replace("\\", "/"))
        for extra in sorted(cur - set(man["files"]) - {"manifest.json"}): add("HASH", "file not in manifest: " + extra)
    sp = os.path.join(rundir, "summary.json")
    if not os.path.exists(sp): add("INVALID", "summary.json missing"); return P, meta
    try: s = read_json(sp)
    except (ValueError, OSError): add("INVALID", "summary.json unreadable"); return P, meta
    if not isinstance(s, dict): add("INVALID", "summary.json is not an object"); return P, meta
    # Artifact-to-run identity: summary and manifest must name the SAME non-empty run_id (a manifest regenerated for another
    # run, or a summary without identity, cannot be bound to the events and files it describes).
    if not isinstance(s.get("run_id"), str) or not s.get("run_id"): add("INVALID", "summary.json has no run_id (the bundle cannot be bound to its events)")
    elif man and man.get("run_id") != s.get("run_id"): add("INVALID", "manifest run_id %r != summary run_id %r" % (man.get("run_id"), s.get("run_id")))
    tier = s.get("tier"); meta["tier"] = tier; meta["synthetic"] = bool(s.get("synthetic", False))
    if meta["synthetic"] and tier == TIER_QNX_TARGET:
        add("TIER", "a bundle marked SYNTHETIC cannot claim QNX_TARGET (synthetic data is never target evidence)")
    if tier is not None:
        if tier not in TIERS: add("INVALID", "summary tier invalid")
        if man and tier != man.get("tier"): add("INVALID", "manifest/summary tier disagree")
    evp = os.path.join(rundir, "events", "events.jsonl"); evs = []
    if os.path.exists(evp):
        try: lines = read_lines(evp)
        except (OSError, UnicodeDecodeError): lines = []; add("EVENTS", "events.jsonl unreadable")
        for i, ln in enumerate(lines, 1):
            if not ln.strip(): continue
            try: e = json.loads(ln)
            except ValueError: add("EVENTS", "events line %d not JSON" % i); continue
            if not isinstance(e, dict): add("EVENTS", "events line %d not an object" % i); continue
            if "schema_version" not in e and "kind" in e: meta["legacy_events"] = True; evs.append(None); continue
            for er in validate_event(e): add("EVENTS", "event %d: %s" % (i, er))
            evs.append(e)
        meta["events_checked"] = len(evs)
        real = [e for e in evs if e is not None]
        if not meta["legacy_events"]:
            if [e.get("seq") for e in real] != list(range(1, len(real) + 1)): add("EVENTS", "event seq not contiguous 1..N")
            last = {}
            for e in real:
                if "clock" not in e or "t_mono_ns" not in e or "source" not in e: continue
                try:
                    k = (e["clock"]["source"], e["clock"]["domain"], e["clock"].get("vm_id"))
                    if e["t_mono_ns"] is not None:   # null only for an explicit clock.available=false target event
                        if e["t_mono_ns"] < last.get(k, 0): add("EVENTS", "time went backwards in clock %s at seq %s" % (k, e.get("seq")))
                        last[k] = max(last.get(k, 0), e["t_mono_ns"])
                    if e.get("run_id") != s.get("run_id"): add("EVENTS", "event run_id mismatch at seq %s" % e.get("seq"))
                    if e["event_type"] in OBSERVED_TYPES and not (e["source"]["component"].startswith(("harness:", "target:", "test:", "replay:"))):
                        add("TIER", "observed event %s at seq %s has non-observer source %r" % (e["event_type"], e.get("seq"), e["source"]["component"]))
                    if e["source"]["tier"] == TIER_QNX_TARGET and tier != TIER_QNX_TARGET: add("TIER", "QNX-tier event in a %s run (seq %s)" % (tier, e.get("seq")))
                except (KeyError, TypeError): continue   # already reported by validate_event
            # Advisory findings: unique fingerprints (no duplicates), and every source reference must name an
            # EARLIER, non-advisory event of this same run.  Dangling/forward/self references are verification failures.
            by_seq = {e.get("seq"): e for e in real if isinstance(e.get("seq"), int)}
            seen_fp = set()
            for e in real:
                if e.get("event_type") != "ADVISORY_FINDING": continue
                pl = e.get("payload") if isinstance(e.get("payload"), dict) else {}
                fp = pl.get("fingerprint")
                if fp in seen_fp: add("EVENTS", "duplicate advisory fingerprint at seq %s" % e.get("seq"))
                seen_fp.add(fp)
                for r in (pl.get("source_refs") if isinstance(pl.get("source_refs"), list) else []):
                    sq = r.get("seq") if isinstance(r, dict) else None
                    ok = (isinstance(r, dict) and r.get("run_id") == s.get("run_id") and isinstance(sq, int) and 1 <= sq < e.get("seq", 0)
                          and sq in by_seq and by_seq[sq].get("event_type") != "ADVISORY_FINDING")
                    if not ok: add("EVENTS", "advisory at seq %s has an invalid source reference %r" % (e.get("seq"), r))
    else:
        meta["events_missing"] = True
        add("EVENTS_MISSING", "events/events.jsonl missing")
    pp = os.path.join(rundir, "target", "probe.json"); probe = None
    if os.path.exists(pp):
        try: probe = read_json(pp)
        except (ValueError, OSError): add("INVALID", "target/probe.json unreadable")
    if tier == TIER_QNX_TARGET:
        if not isinstance(probe, dict) or probe.get("tier") != TIER_QNX_TARGET or "QNX" not in str(probe.get("uname", "")):
            add("TIER", "QNX_TARGET claimed without a probe showing uname == QNX")
        else:
            # Existence + uname text is NOT association.  Re-evaluate the probe-to-run/session binding
            # independently of whatever the builder recorded.  Key/ledger come from the verifier's own
            # environment (never from the bundle).
            from . import probe_binding as pb
            key = probe_key if probe_key is not None else pb.load_key()
            kcls = probe_key_class if probe_key is not None else pb.load_key_class(key=key)
            ledger = nonce_ledger or os.environ.get(pb.ENV_LEDGER)
            b = pb.evaluate_binding(probe, _guest_session_ids(rundir), s.get("run_id"), key=key, ledger_path=ledger, key_class=kcls)
            meta["target_binding"] = b
            if b["state"] == "MISMATCH":
                add("TIER", "QNX_TARGET probe is NOT bound to this run/session: " + "; ".join(b["reasons"]))
            elif (require_production_key or os.environ.get("PGRT_REQUIRE_PRODUCTION_KEY") == "1" or s.get("evidence_class") == "PRODUCTION") and not b.get("production_authenticated"):
                add("TIER", "a production QNX claim needs a PRODUCTION-class key; key class is %s (a TEST/UNKNOWN key never authenticates production evidence)" % b.get("key_class"))
            elif not b["authenticated"] and (require_bound_target or os.environ.get("PGRT_REQUIRE_BOUND_TARGET") == "1"):
                add("TIER", "QNX_TARGET claim is not authenticated (%s): %s" % (b["state"], "; ".join(b["reasons"])))
    if tier == TIER_HOST_MODEL and isinstance(probe, dict) and probe.get("tier") != TIER_HOST_MODEL: add("TIER", "probe tier disagrees with HOST_MODEL run")
    ms = s.get("measurements", [])
    for m in (ms if isinstance(ms, list) else []):
        if not isinstance(m, dict): add("MEASURE", "measurement entry is not an object"); continue
        for pr in validate_measurement(m, tier, rundir): add("MEASURE", "measurement %s: %s" % (m.get("name"), pr))
    if tier != TIER_QNX_TARGET and any(isinstance(m, dict) and str(m.get("name", "")).startswith("qnx") for m in (ms if isinstance(ms, list) else [])):
        add("MEASURE", "qnx measurement in non-QNX run")
    return P, meta

def verify_bundle(rundir):
    """Independent re-check. Returns list of problem messages; empty list means consistent (compat API)."""
    if not os.path.isdir(rundir): return ["run directory does not exist"]
    P, _ = _collect(rundir)
    return [m for k, m in P if k not in ("MANIFEST_MISSING", "EVENTS_MISSING")] + ([m for k, m in P if k == "MANIFEST_MISSING"] or []) \
        + ([m for k, m in P if k == "EVENTS_MISSING"] or [])

def verify_report(rundir, evidence_root=None, probe_key=None, nonce_ledger=None, require_bound_target=False, probe_key_class=None, require_production_key=False):
    # Single authoritative verification entry point.  Legacy pg-evidence-1 bundles are interpreted through the
    # compatibility adapter (conservative provenance, never upgraded); everything else is pgrt schema v2.
    from . import legacy_adapter as _la
    if _la.is_legacy_bundle(rundir):
        return _la.verify_legacy(rundir)
    """Structured verification result. If evidence_root is given the run dir must be inside it (no '..', no symlinks)."""
    if evidence_root is not None:
        ok, why = check_run_path(rundir, evidence_root)
        if not ok: return {"status": "NOT_AVAILABLE", "reason": why, "problems": [], "files_checked": 0, "grade": "UNKNOWN", "run_dir": rundir}
    if not os.path.isdir(rundir): return {"status": "NOT_AVAILABLE", "reason": "run directory does not exist", "problems": [], "files_checked": 0, "grade": "UNKNOWN", "run_dir": rundir}
    P, meta = _collect(rundir, probe_key=probe_key, nonce_ledger=nonce_ledger, require_bound_target=require_bound_target, probe_key_class=probe_key_class, require_production_key=require_production_key)
    kinds = {k for k, _ in P}
    if not meta["manifest_present"] and "INVALID" not in kinds: status = "NO_MANIFEST"
    elif "PATH" in kinds or "INVALID" in kinds or "EVENTS" in kinds or "TIER" in kinds or "MEASURE" in kinds:
        status = "NO_MANIFEST" if (not meta["manifest_present"] and not (kinds & {"PATH", "TIER", "MEASURE", "EVENTS"})) else "INVALID"
        if "HASH" in kinds and "PATH" not in kinds and "INVALID" not in kinds: status = "HASH_MISMATCH"
    elif "HASH" in kinds: status = "HASH_MISMATCH"
    elif meta["legacy_events"] or meta["events_missing"]: status = "PARTIAL"
    else: status = "VERIFIED"
    msgs = [m for k, m in P]
    return {"status": status, "reason": "", "problems": msgs, "files_checked": meta["files_checked"], "events_checked": meta["events_checked"],
            "manifest_present": meta["manifest_present"], "legacy_events": meta["legacy_events"],
            # Integrity (`status`) is NOT execution status and NOT target provenance.  `tier_claim` is what the
            # bundle says; `verified_tier` is what this verifier could independently establish.  A QNX_TARGET
            # claim whose probe is not authenticated for THIS run has verified_tier == None (fail closed).
            "tier_claim": meta["tier"],
            "verified_tier": (meta["tier"] if meta["tier"] != TIER_QNX_TARGET
                              else (TIER_QNX_TARGET if (meta["target_binding"]["authenticated"] and not meta["synthetic"] and status in ("VERIFIED", "PARTIAL")) else None)),
            "target_binding": meta["target_binding"],
            # Authentication CLASS of the target claim.  Integrity (status) != authentication != execution proof != physical proof.
            "production_authenticated": bool(meta["target_binding"].get("production_authenticated", False)),
            "authentication_class": ("NONE" if not meta["target_binding"].get("authenticated") else
                                     ("PRODUCTION_KEY" if meta["target_binding"].get("production_authenticated") else "NON_PRODUCTION_KEY")),
            "grade": "SYNTHETIC_TEST_DATA" if meta["synthetic"] else "NOT_MARKED_SYNTHETIC", "run_dir": rundir}
