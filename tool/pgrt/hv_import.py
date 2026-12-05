"""Hypervisor host/VM/guest observation JSONL (hv.observations.jsonl) -> HV_* pgrt events.

No QNX Hypervisor exists yet (stage H0), so no genuine producer exists; hv_producer.py is the strict WRITER that a
future host-domain collector uses, and this is the strict CONSUMER.  Record (one JSON object per line):
  event_type          HV_HOST_OBSERVATION | HV_VM_OBSERVATION | HV_GUEST_OBSERVATION
  observer            "target:<collector>"     who observed (identity, never inferred)
  observation_origin  "hypervisor_host_collector" | "guest_agent" | "fixture"   explicit provenance
  synthetic           bool (REQUIRED true for origin "fixture")
  collector_session   str                       one collector run (session association)
  run_ref             str | null                the guest lifecycle session id this observation belongs to, if the
                                                collector knows it; checked against the bundle's guest session(s)
  t_mono_ns           int | null                the producing domain's OWN clock (hv_host for HOST/VM records, the named
                                                guest for GUEST records).  null is allowed ONLY for guest records
                                                (clock.available=false); hv_host records without a timestamp are REJECTED.
  vm_id               str (not for HOST)        must exist in the deployment model
  state               launched|running|failed|stopped|unknown
  qvm_config_sha256 / guest_image_sha256        optional, 64 lowercase hex; compared with the model's declared values
Missing values stay missing: nothing is defaulted, estimated or host-substituted.  Configured (model), observed
(these records) and verified (verifier result) are three different things; a record never raises the bundle tier.
Each layer's observation says nothing about the other layers.
"""
import datetime, hashlib, json, os, re

from .events import now_ns
from .hypervisor import load_deployment
from .schema import HV_EVENT_TYPES, HV_STATES

_HEX = re.compile(r"^[0-9a-f]{64}$")
ORIGINS = ("hypervisor_host_collector", "guest_agent", "fixture")
_LAYER = {"HV_HOST_OBSERVATION": "hypervisor_host", "HV_VM_OBSERVATION": "vm", "HV_GUEST_OBSERVATION": "guest_os"}


def scan_synthetic(path):
    """True if the file contains ANY record declaring synthetic=true or origin 'fixture'.  Used by the bundle builder
    BEFORE the tier is decided, so a bundle containing synthetic data can never receive a target tier.  Unreadable /
    malformed lines are ignored here (the importer rejects them); absence of the file is not synthetic."""
    if not os.path.isfile(path):
        return False
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for ln in f:
                try:
                    r = json.loads(ln)
                except ValueError:
                    continue
                if isinstance(r, dict) and (r.get("synthetic") is True or r.get("observation_origin") == "fixture"):
                    return True
    except OSError:
        return False
    return False


def import_hv_observations(log, path, model_path, scenario_id, guest_session_ids=()):
    S = {"present": os.path.isfile(path), "accepted": 0, "rejected": [], "mismatch": 0, "synthetic": False,
         "run_ref_mismatch": 0, "sessions": []}
    if not S["present"]:
        return S
    model = load_deployment(model_path)
    vms = {v["id"]: v for v in model["vms"]}
    gsids = set(guest_session_ids)
    sessions = set()
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().split("\n")
    for n, ln in enumerate(lines, 1):
        if not ln.strip():
            continue
        def rej(w): S["rejected"].append({"line": n, "reason": w})
        try: r = json.loads(ln)
        except ValueError: rej("not valid JSON"); continue
        if not isinstance(r, dict) or r.get("event_type") not in HV_EVENT_TYPES: rej("unknown event_type"); continue
        et, st, t, vm = r["event_type"], r.get("state"), r.get("t_mono_ns"), r.get("vm_id")
        obs, org, sess = r.get("observer"), r.get("observation_origin"), r.get("collector_session")
        if not isinstance(obs, str) or not obs.startswith("target:"): rej("observer must start with target:"); continue
        if org not in ORIGINS: rej("observation_origin must be one of %s" % ", ".join(ORIGINS)); continue
        syn = r.get("synthetic", False)
        if not isinstance(syn, bool) or (org == "fixture" and syn is not True): rej("fixtures must declare synthetic=true"); continue
        if not isinstance(sess, str) or not sess: rej("collector_session required"); continue
        if st not in HV_STATES: rej("invalid state"); continue
        if t is None:
            if et != "HV_GUEST_OBSERVATION": rej("hv_host record without its own timestamp (never host-substituted)"); continue
        elif not isinstance(t, int) or isinstance(t, bool) or t < 0: rej("invalid t_mono_ns"); continue
        if et != "HV_HOST_OBSERVATION" and vm not in vms: rej("vm_id not in deployment model"); continue
        rr = r.get("run_ref")
        if rr is not None and not isinstance(rr, str): rej("run_ref must be a string or null"); continue
        pl = {"state": st, "origin": "hv_observations_jsonl", "origin_line": n, "layer": _LAYER[et],
              "observation_origin": org, "synthetic": syn, "collector_session": sess, "run_ref": rr,
              "implies_safety_state": False,
              "establishes": "this layer only; says nothing about other layers, processes or actuator state"}
        if vm: pl["vm_id"] = vm
        if rr is not None and gsids and rr not in gsids:
            pl["run_ref_mismatch"] = True; S["run_ref_mismatch"] += 1
        bad = False
        for k in ("qvm_config_sha256", "guest_image_sha256"):
            v = r.get(k)
            if v is None: continue
            if not isinstance(v, str) or not _HEX.match(v): rej("%s must be 64 lowercase hex" % k); bad = True; break
            pl[k] = v
            want = vms.get(vm, {}).get(k)
            if want is not None and want != v: pl["config_identity_mismatch"] = k; S["mismatch"] += 1
        if bad: continue
        dom = "guest" if et == "HV_GUEST_OBSERVATION" else "hv_host"
        log.emit(et, scenario=scenario_id, payload=pl, component=obs, domain=dom, t_mono_ns=t,
                 vm_id=(vm if dom == "guest" else None), clock_available=(t is not None))
        S["accepted"] += 1
        sessions.add(sess)
        if syn: S["synthetic"] = True
    S["sessions"] = sorted(sessions)
    # Host-side IMPORT observation (not target collection time), like the lifecycle/telemetry imports.
    raw = open(path, "rb").read()
    reasons = []
    if S["rejected"]: reasons.append("%d record(s) rejected" % len(S["rejected"]))
    if S["mismatch"]: reasons.append("%d config/image hash mismatch(es) vs the deployment model" % S["mismatch"])
    if S["run_ref_mismatch"]: reasons.append("%d observation(s) reference a different guest session than this bundle" % S["run_ref_mismatch"])
    if raw and not raw.endswith(b"\n"): reasons.append("file ends with a partial line (truncated collection)")
    if S["accepted"] == 0: reasons.append("no observation was accepted")
    S["complete"] = not reasons
    S["reasons"] = reasons
    S["sha256"] = hashlib.sha256(raw).hexdigest()
    log.emit("LIFECYCLE_IMPORT", scenario=scenario_id, component="harness:hv_import", domain="host", t_mono_ns=now_ns(),
             payload={"observation": "host import of hv.observations.jsonl (NOT target collection time)", "scope": "hv_observations",
                      "source_file": "raw/hv.observations.jsonl", "sha256": S["sha256"], "size_bytes": len(raw),
                      "accepted": S["accepted"], "rejected": S["rejected"][:50], "collector_sessions": S["sessions"],
                      "synthetic": S["synthetic"], "config_identity_mismatch": S["mismatch"],
                      "run_ref_mismatch": S["run_ref_mismatch"], "complete": S["complete"], "incomplete_reasons": reasons,
                      "stage_note": "observations do not change the deployment stage; stages above H0 need verified evidence",
                      "host_import_wall_utc": datetime.datetime.now(datetime.timezone.utc).isoformat()})
    if not S["complete"]:
        log.emit("COLLECTION_INCOMPLETE", scenario=scenario_id, component="harness:hv_import", domain="host", t_mono_ns=now_ns(),
                 payload={"scope": "hv_observations", "reasons": reasons})
    return S
