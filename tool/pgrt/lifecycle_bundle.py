"""Lifecycle -> pgrt v2 bundle adapter (HOST-side observations only).

Consumes a host-side lifecycle collection directory produced by
tool/qnx_deploy_run.sh (i.e. build/deploy/<ARCH>/<stamp>/<ts>/ containing
<proc>.log files, optionally guest_run.console.txt, and collection.json) and
assembles a schema-v2 evidence bundle that records ONLY the observations the
HOST actually made:

  * LOG_COLLECTION            - one event per expected process log: collected?,
                                line count, sha256, size, and the host wall-clock
                                (UTC) recorded at collection.
  * COLLECTION_INCOMPLETE     - emitted when fewer than all expected logs were
                                collected.
  * NOTE                      - emitted when a present collection.json is
                                malformed or cannot be compared.

Honesty rules (the pgrt v2 provenance rules are preserved, never weakened):
  * Every event is HOST-clock (domain="host") and carries an observer source prefix
    ("harness:lifecycle_bundle"). Guest-origin process facts (launch PID, liveness,
    termination results) are NOT represented here: the guest script has no trusted
    monotonic clock source, and validate_event requires an integer t_mono_ns, so
    inventing one is forbidden.
  * Timestamp contract (adapter/import observation): the host monotonic timestamp
    (time.monotonic_ns) is captured when THIS adapter runs (i.e. at import time,
    after collection has completed) and is passed to the event emitter. It is
    therefore an adapter/import observation, NOT collection-time evidence: the
    deploy wrapper records host wall-clock UTC at collection (created_host_wall_utc)
    but does not capture a monotonic timestamp at the collection moment. Host
    wall-clock UTC is recorded separately and is never presented as the event's
    monotonic timestamp. No monotonic timestamp is ever fabricated for earlier
    observations.
  * Collection integrity: the adapter does NOT blindly trust collection.json. For
    every expected process log it verifies actual disk state (existence, regular
    file, SHA-256 from actual bytes, byte size, line count) and compares it with
    any recorded values. Missing files, unreadable files, malformed metadata, and
    value mismatches are detected and represented honestly; a mismatch is never
    silently declared a success.
  * The bundle tier is BLOCKED unless a directly verified QNX identity is supplied
    (probe.uname containing "QNX"); otherwise QNX_TARGET provenance is never claimed.
  * Raw logs and the collection record are copied byte-for-byte into raw/ so the
    manifest hashes prove preservation.
  * These lifecycle events never imply SAFE_STOP / STOPPED / ACK / heartbeat /
    zero motion / recovery / flow resumption / latency or jitter.
"""
import datetime, hashlib, json, os, shutil, sys

from . import __version__
from . import evidence as ev
from .events import EventLog, now_ns
from .io import write_json
from .schema import (SCHEMA_VERSION, TIER_QNX_TARGET, TIER_BLOCKED)
from . import probe_binding as pb
from .lifecycle_import import parse_lifecycle_jsonl, emit_lifecycle_events
from .telemetry_import import import_telemetry_capture
from .cell_import import import_cell_observations
from .manager_import import import_manager_observations, import_controller_observations

EXPECTED_PROCS = ("safe_state_manager", "virtual_cell", "rt_controller",
                  "sensor_sim", "telemetry_bridge")
EXPECTED = len(EXPECTED_PROCS)
COMPONENT = "harness:lifecycle_bundle"
SCENARIO_ID = "lifecycle_5proc"

SK = {
    TIER_QNX_TARGET: "QNX TARGET — host-side lifecycle collection",
    TIER_BLOCKED: "BLOCKED — host-side lifecycle collection; no authorized QNX target executed",
}


def _wall_utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def _file_facts(path):
    """Observed facts about one collected file (host side). No inference."""
    if not os.path.isfile(path):
        return {"exists": False, "lines": 0, "sha256": "", "size_bytes": 0}
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            digest.update(b)
    lines = 0
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = sum(1 for _ in f)
    except OSError:
        pass
    return {"exists": True, "lines": lines, "sha256": digest.hexdigest(),
            "size_bytes": os.path.getsize(path)}


def _read_collection(collection_path):
    """Parse collection.json (if present). Returns (record, note).

    record is a dict {proc: {lines, sha256, size_bytes}} from the recorded
    metadata, or None if the file is absent. note is a non-empty string when the
    file exists but is malformed or unreadable, else "".

    Two record shapes are accepted (the recorded format is not trusted, but both
    documented shapes are understood): a dict mapping process name -> record, or
    a list of records each carrying a "proc" key (as written by
    tool/qnx_deploy_run.sh).
    """
    if not os.path.isfile(collection_path):
        return None, ""
    try:
        with open(collection_path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        return None, "collection.json present but unreadable/malformed: %s" % e
    if not isinstance(data, dict):
        return None, "collection.json root is not an object"
    procs = data.get("procs") or data.get("processes") or data.get("files")
    if isinstance(procs, dict):
        items = procs.items()
    elif isinstance(procs, list):
        items = [(v.get("proc"), v) for v in procs if isinstance(v, dict)]
    else:
        return None, "collection.json has no per-process record (dict or list)"
    record = {}
    for k, v in items:
        if k is None or not isinstance(v, dict):
            continue
        lines = v.get("lines")
        sha = v.get("sha256") or v.get("sha")
        size = v.get("size") or v.get("size_bytes")
        record[str(k)] = {"lines": lines, "sha256": sha, "size_bytes": size}
    return record, ""


def _integrity(actual, recorded, recorded_present):
    """Classify comparison between actual disk facts and recorded metadata."""
    if not actual.get("exists"):
        return "MISSING_ACTUAL"
    if not recorded_present or not recorded:
        return "NO_RECORD"
    # Compare line count only if both are integers.
    rec_lines = recorded.get("lines")
    if isinstance(rec_lines, int) and rec_lines != actual["lines"]:
        return "MISMATCH"
    rec_sha = recorded.get("sha256")
    if isinstance(rec_sha, str) and rec_sha and rec_sha != actual["sha256"]:
        return "MISMATCH"
    rec_size = recorded.get("size_bytes")
    if isinstance(rec_size, int) and rec_size != actual["size_bytes"]:
        return "MISMATCH"
    return "MATCH"


def _copy_raw(rd, src_dir, name):
    d = os.path.join(rd, "raw")
    os.makedirs(d, exist_ok=True)
    src = os.path.join(src_dir, name)
    if os.path.isfile(src):
        shutil.copyfile(src, os.path.join(d, name))   # byte-for-byte preservation


def build_lifecycle_bundle(results_dir, out_root, target_name="qnx-qemu",
                           probe=None, synthetic=False, probe_key=None, nonce_ledger=None,
                           telemetry_capture=None, build_identity=None):
    """Build a schema-v2 bundle from a host-side collection directory.

    Returns (run_id_dir, summary). tier is QNX_TARGET ONLY if the probe is AUTHENTICATED
    for this run/session (pgrt.probe_binding: HMAC over the guest session id + a
    single-use nonce consumed by this run in the nonce ledger).  A probe that merely
    contains "QNX" in its uname, has no binding, is unverifiable (no key/ledger), or
    belongs to another run yields a BLOCKED bundle: QNX target provenance is never
    claimed.  Structured guest lifecycle JSONL (if present) is imported as lifecycle
    events (see pgrt.lifecycle_import); it never creates safety/protocol events.
    """
    results_dir = os.path.abspath(results_dir)
    if not os.path.isdir(results_dir):
        raise ValueError("results dir not found: " + results_dir)
    # Parse the structured guest lifecycle JSONL FIRST: its guest session id is part of what the
    # probe binding must cover.  (Parsing has no side effects.)
    parsed = parse_lifecycle_jsonl(os.path.join(results_dir, "lifecycle.observations.jsonl"))

    # ONE tier decision, made BEFORE anything is stamped on events: synthetic input (the --synthetic flag or any
    # fixture/synthetic Hypervisor observation) is recognised first, so such a bundle can never receive a target tier
    # (and the verifier, which rejects synthetic + QNX_TARGET, always agrees with the builder).
    from .hv_import import scan_synthetic
    synthetic = bool(synthetic) or scan_synthetic(os.path.join(results_dir, "hv.observations.jsonl"))

    run_id, rd, git = ev.new_run_dir(out_root, results_dir, target_name)
    started = _wall_utc()

    # Probe-to-run binding.  Fail closed: only an AUTHENTICATED binding yields QNX_TARGET.
    key = probe_key if probe_key is not None else pb.load_key()
    ledger = nonce_ledger or os.environ.get(pb.ENV_LEDGER)
    binding = pb.evaluate_binding(probe, parsed.session_ids, run_id, key=key, ledger_path=None)
    if binding["state"] == "VERIFIED_NO_REPLAY_CHECK" and ledger and not synthetic:   # a synthetic bundle never burns a real nonce
        ok, why = pb.consume_nonce(ledger, probe["binding"]["nonce"], run_id)
        binding = pb.evaluate_binding(probe, parsed.session_ids, run_id, key=key, ledger_path=ledger)
        if not ok and binding["state"] != "MISMATCH":
            binding = {"state": "MISMATCH", "reasons": [why], "authenticated": False}
    if synthetic and binding.get("authenticated"):
        binding = dict(binding, authenticated=False)
    if synthetic:
        binding = dict(binding, authenticated=False, synthetic_override=True,
                       reasons=list(binding.get("reasons", [])) + ["bundle contains SYNTHETIC data: a target tier is never granted"])
    verified_qnx = bool(binding["authenticated"])
    tier = TIER_QNX_TARGET if verified_qnx else TIER_BLOCKED
    if isinstance(probe, dict):
        write_json(os.path.join(rd, "target", "probe.json"), probe)
    write_json(os.path.join(rd, "target", "probe_binding_result.json"),
               dict(binding, evaluated_by="pgrt.probe_binding.evaluate_binding",
                    note="builder-side evaluation; the verifier re-evaluates independently"))
    log = EventLog(os.path.join(rd, "events", "events.jsonl"), run_id, tier,
                   component=COMPONENT)
    log.emit("NOTE", scenario=SCENARIO_ID, domain="host",
             payload={"note": "probe binding state: %s" % binding["state"],
                      "binding_reasons": binding["reasons"],
                      "authenticated_qnx_target": verified_qnx,
                      "host_import_wall_utc": _wall_utc()})

    # Optional recorded metadata (not blindly trusted).
    record, record_note = _read_collection(os.path.join(results_dir, "collection.json"))
    if record_note:
        log.emit("NOTE", scenario=SCENARIO_ID,
                 payload={"note": "collection metadata: " + record_note,
                          "host_import_wall_utc": _wall_utc()},
                 domain="host")

    missing = []
    collected = 0
    integrity_fail = False
    integrity_notes = []
    for p in EXPECTED_PROCS:
        # Record host monotonic NOW (adapter/import time) and reuse it for this
        # observation rather than letting the emitter mint a replacement. This
        # is an adapter-time observation, not the collection-time monotonic: the
        # deploy wrapper captures host wall-clock UTC at collection but no
        # monotonic, so we must not label this import-time value as collection
        # time. Separate host wall-clock UTC is recorded alongside.
        import_mono_ns = now_ns()
        host_wall = _wall_utc()
        facts = _file_facts(os.path.join(results_dir, p + ".log"))
        recorded_present = bool(record) and p in record
        rec = record.get(p) if recorded_present else None
        integ = _integrity(facts, rec, recorded_present)
        if integ == "MISMATCH":
            integrity_fail = True
            integrity_notes.append("%s: metadata mismatch (actual vs recorded)" % p)
        ok = facts["exists"] and facts["size_bytes"] > 0
        payload = {"proc": p, "collected": ok,
                   "lines": facts["lines"], "sha256": facts["sha256"],
                   "size_bytes": facts["size_bytes"],
                   "host_import_wall_utc": host_wall,
                   "integrity": integ}
        if recorded_present and rec is not None:
            payload["recorded_lines"] = rec.get("lines")
            payload["recorded_sha256"] = rec.get("sha256")
            payload["recorded_size_bytes"] = rec.get("size_bytes")
        payload["note"] = "host-side observation; does not imply readiness or safety"
        log.emit("LOG_COLLECTION", scenario=SCENARIO_ID, payload=payload,
                 domain="host", t_mono_ns=import_mono_ns)
        if ok:
            collected += 1
            _copy_raw(rd, results_dir, p + ".log")
        else:
            missing.append(p)

    _copy_raw(rd, results_dir, "guest_run.console.txt")
    _copy_raw(rd, results_dir, "lifecycle.observations.jsonl")
    _copy_raw(rd, results_dir, "collection.json")
    # Structured guest lifecycle observations -> pgrt events (lifecycle layer only).
    emit_lifecycle_events(log, parsed, SCENARIO_ID, COMPONENT, tier,
                          "raw/lifecycle.observations.jsonl")
    # Optional Cockpit telemetry capture (receipts + link states; never verified state).
    # The capture normally lives in results_dir; an explicit path (e.g. $PGRT_CAPTURE_DIR written by the Cockpit)
    # may point elsewhere.  Either way it is preserved byte-for-byte under raw/ and imported from its source.
    cap_src = telemetry_capture or os.path.join(results_dir, "telemetry.capture.jsonl")
    if telemetry_capture and os.path.isfile(cap_src):
        os.makedirs(os.path.join(rd, "raw"), exist_ok=True)
        shutil.copyfile(cap_src, os.path.join(rd, "raw", "telemetry.capture.jsonl"))
    else:
        _copy_raw(rd, results_dir, "telemetry.capture.jsonl")
    # Structured PLC-adapter observations written by virtual_cell about itself (never parsed from logs).
    _copy_raw(rd, results_dir, "cell.observations.jsonl")
    cellobs = import_cell_observations(log, os.path.join(results_dir, "cell.observations.jsonl"), SCENARIO_ID,
                                       "raw/cell.observations.jsonl", guest_session_ids=parsed.session_ids)
    # Structured command/ACK episode observations written by safe_state_manager about itself (observer only).
    _copy_raw(rd, results_dir, "manager.observations.jsonl")
    mgrobs = import_manager_observations(log, os.path.join(results_dir, "manager.observations.jsonl"), SCENARIO_ID,
                                         "raw/manager.observations.jsonl", guest_session_ids=parsed.session_ids)
    # Structured controller fault-latch / heartbeat observations (the controller's own record; observer only).
    _copy_raw(rd, results_dir, "controller.observations.jsonl")
    ctlobs = import_controller_observations(log, os.path.join(results_dir, "controller.observations.jsonl"), SCENARIO_ID,
                                            "raw/controller.observations.jsonl", guest_session_ids=parsed.session_ids)
    # Optional Hypervisor host/VM/guest observations (none exist at stage H0; strict consumer only).
    _copy_raw(rd, results_dir, "hv.observations.jsonl")
    from .hv_import import import_hv_observations
    _hvm = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "config", "pulseguard", "hypervisor_deployment.json")
    try:
        hvi = import_hv_observations(log, os.path.join(results_dir, "hv.observations.jsonl"), _hvm, SCENARIO_ID,
                                     guest_session_ids=parsed.session_ids)
    except Exception as _hx:          # invalid/missing deployment model: fail closed, never accept unchecked observations
        hvi = {"present": True, "accepted": 0, "mismatch": 0, "rejected": [{"line": 0, "reason": "deployment model unusable: %s" % _hx}]}
    # Build identity (optional): the recorded identity of the binaries that were deployed, compared with the CURRENT
    # source tree.  Toolchain strings in it are recorded text, never independently verified.  A MISMATCH means the
    # recorded build is NOT evidence for the current source; it is surfaced, not hidden.
    bid = {"present": False}
    if build_identity and os.path.isfile(build_identity):
        from .build_identity import check_build_identity
        os.makedirs(os.path.join(rd, "raw"), exist_ok=True)
        shutil.copyfile(build_identity, os.path.join(rd, "raw", "BUILD_IDENTITY.json"))
        src_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "src")
        try:
            r_ = check_build_identity(build_identity, src_dir)
            bid = {"present": True, "arch": r_["arch"], "stamp": r_["stamp"], "git_commit": r_["git_commit"],
                   "source_identity": r_["source_identity"], "changed": r_["changed"][:20], "missing": r_["missing"][:20],
                   "added": r_["added"][:20], "binaries": r_["binaries"], "toolchain_fields_unset": r_["toolchain_fields_unset"],
                   "all_processes_built": r_["all_processes_built"], "meaning": r_["meaning"], "not_established": r_["not_established"]}
        except Exception as _bx:
            bid = {"present": True, "source_identity": "UNREADABLE", "error": str(_bx)}
        with open(build_identity, "rb") as _bf:
            bid["sha256"] = hashlib.sha256(_bf.read()).hexdigest()
        log.emit("LIFECYCLE_IMPORT", scenario=SCENARIO_ID, component=COMPONENT, domain="host", t_mono_ns=now_ns(),
                 payload=dict(bid, observation="host comparison of a recorded build identity with the current source tree "
                              "(NOT target collection; toolchain strings are recorded text, not verified)",
                              scope="build_identity", source_file="raw/BUILD_IDENTITY.json", host_import_wall_utc=_wall_utc(),
                              complete=(bid.get("source_identity") == "MATCH")))
    if hvi.get("synthetic"):
        synthetic = True        # fixture Hypervisor observations make the whole bundle SYNTHETIC; never target evidence
    tel = import_telemetry_capture(log, cap_src, SCENARIO_ID, "raw/telemetry.capture.jsonl")

    if collected < EXPECTED:
        log.emit("COLLECTION_INCOMPLETE", scenario=SCENARIO_ID,
                 payload={"collected": collected, "expected": EXPECTED,
                          "missing": missing, "host_import_wall_utc": _wall_utc()},
                 domain="host")
    if integrity_fail:
        log.emit("COLLECTION_INCOMPLETE", scenario=SCENARIO_ID,
                 payload={"collected": collected, "expected": EXPECTED,
                          "missing": missing,
                          "integrity": "MISMATCH",
                          "integrity_notes": integrity_notes,
                          "host_import_wall_utc": _wall_utc()},
                 domain="host")
    # Cell/manager/controller logs are written CONCURRENTLY on the guest, so importing them
    # source-by-source is not chronological. Sort by each event's own timestamp before any
    # advisory findings are emitted; otherwise the shared target CLOCK_MONOTONIC is seen
    # going backwards and the bundle verifies INVALID despite all records being genuine.
    log.reorder_by_timestamp()
    # Offline advisory findings, serialized through the same EventLog.  Rules come from the shared definition;
    # if unavailable, record that fact (never silently "no findings").
    from .advisor import load_rules, advise_events, emit_findings, AdvisoryUnavailable
    try:
        emit_findings(log, advise_events(log.emitted, load_rules(), run_id), SCENARIO_ID)
    except AdvisoryUnavailable as _ax:
        log.emit("NOTE", scenario=SCENARIO_ID, domain="host",
                 payload={"note": "advisory UNAVAILABLE (no findings were generated): %s" % _ax})
    log.close()

    reason = ("QNX target identity authenticated by probe binding (identity only; not execution correctness or safety)"
              if verified_qnx else "no authenticated QNX target (probe binding: %s); host-side collection only" % binding["state"])
    incomplete = (collected < EXPECTED) or integrity_fail or (not parsed.complete) or (parsed.state != "complete") or (tel["present"] and not tel["complete"]) or (cellobs["present"] and not cellobs["complete"]) or (mgrobs["present"] and not mgrobs["complete"]) or (ctlobs["present"] and not ctlobs["complete"]) or bool(hvi["rejected"]) or bool(hvi["mismatch"]) or bool(hvi.get("run_ref_mismatch"))
    if not verified_qnx:
        cl = "BLOCKED"
    elif incomplete:
        cl = "FAIL"          # authenticated target but incomplete/inconsistent collection: never PASS
        reason += "; collection INCOMPLETE"
    else:
        cl = "PASS"
    cl_counts = {"PASS": 1 if cl == "PASS" else 0, "FAIL": 1 if cl == "FAIL" else 0,
                 "BLOCKED": 1 if cl == "BLOCKED" else 0, "NOT RUN": 0}
    scenario = {"id": SCENARIO_ID, "title": "Five-process lifecycle log collection (host-side)",
                "variant": "host-collection", "classification": cl,
                "limits": missing, "reason": reason}
    summ = {"schema_version": SCHEMA_VERSION, "tool_version": __version__,
            "run_id": run_id, "tier": tier, "source_kind": SK[tier],
            "synthetic": bool(synthetic),
            "started_utc": started, "finished_utc": _wall_utc(),
            "command_line": "lifecycle_bundle %s" % results_dir,
            "target": {"name": target_name, "kind": "qnx-qemu", "probe": probe or {},
                       "binding": {"state": binding["state"], "authenticated": verified_qnx}},
            "controller_import": {"present": ctlobs["present"], "accepted": ctlobs["accepted"], "rejected": len(ctlobs["rejected"]),
                                  "controller_sessions": ctlobs["sessions"], "complete": ctlobs["complete"] if ctlobs["present"] else None},
            "manager_import": {"present": mgrobs["present"], "accepted": mgrobs["accepted"], "rejected": len(mgrobs["rejected"]),
                               "manager_sessions": mgrobs["sessions"], "complete": mgrobs["complete"] if mgrobs["present"] else None},
            "plc_adapter_import": {"present": cellobs["present"], "accepted": cellobs["accepted"], "health_records": cellobs["health"],
                                   "event_records": cellobs["events"], "rejected": len(cellobs["rejected"]),
                                   "provenance": cellobs["provenance"], "complete": cellobs["complete"] if cellobs["present"] else None,
                                   "meaning": "adapter-path health only; simulated adapter state is never physical PLC communication"},
            "build_identity": {k: bid.get(k) for k in ("present", "arch", "stamp", "git_commit", "source_identity", "sha256", "all_processes_built")},
            "hypervisor_import": {"present": bool(hvi.get("present")), "accepted": hvi.get("accepted", 0),
                                  "rejected": len(hvi.get("rejected", [])), "collector_sessions": hvi.get("sessions", []),
                                  "synthetic": bool(hvi.get("synthetic")), "run_ref_mismatch": hvi.get("run_ref_mismatch", 0),
                                  "config_identity_mismatch": hvi.get("mismatch", 0), "complete": hvi.get("complete"),
                                  "stage": "H0 unless verified stage evidence exists (observations alone never raise it)"},
            "lifecycle_import": {"present": parsed.present, "accepted": len(parsed.records),
                                 "rejected": len(parsed.rejected), "complete": parsed.complete, "state": parsed.state,
                                 "guest_session_ids": sorted(parsed.session_ids),
                                 "clock_domain": "target (guest CLOCK_MONOTONIC; never compared with host time)"},
            "git": {"commit": (git.get("commit") or "nogit")[:7], "branch": git.get("branch") or "",
                    "dirty_entries": len([l for l in (git.get("status") or "").splitlines() if l.strip()])},
            "scenarios": [scenario], "tests": [], "measurements": [],
            "latency": {"qnx_latency_jitter": "NOT MEASURED",
                        "safe_stop_to_ack": "NOT MEASURED"},
            "totals": {"scenarios": cl_counts, "tests": {"PASS": 0, "FAIL": 0}},
            "binary_hashes": {}, "host_guest_hash_match": {}}
    write_json(os.path.join(rd, "summary.json"), summ)
    ev.write_manifest(rd, run_id, tier)
    return rd, summ


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    synthetic = "--synthetic" in argv
    argv = [a for a in argv if a != "--synthetic"]
    opts = {}
    for flag in ("--telemetry-capture", "--probe", "--probe-key-file", "--nonce-ledger", "--build-identity"):
        if flag in argv:
            i = argv.index(flag)
            if i + 1 >= len(argv):
                print("missing value for", flag); return 2
            opts[flag] = argv[i + 1]
            del argv[i:i + 2]
    if len(argv) < 2:
        print("usage: python -m pgrt.lifecycle_bundle <results_dir> <out_root> [--synthetic] [--telemetry-capture FILE] "
              "[--probe probe.json --probe-key-file KEY --nonce-ledger LEDGER]")
        return 2
    probe = None
    if "--probe" in opts:
        with open(opts["--probe"], "r", encoding="utf-8") as pf:
            probe = json.load(pf)
    key = pb.load_key(opts["--probe-key-file"]) if "--probe-key-file" in opts else None
    rd, summ = build_lifecycle_bundle(argv[0], argv[1], synthetic=synthetic, probe=probe, probe_key=key,
                                      nonce_ledger=opts.get("--nonce-ledger"),
                                      telemetry_capture=opts.get("--telemetry-capture"),
                                      build_identity=opts.get("--build-identity"))
    print("bundle:", rd)
    print(json.dumps({k: summ[k] for k in ("run_id", "tier", "synthetic")}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
