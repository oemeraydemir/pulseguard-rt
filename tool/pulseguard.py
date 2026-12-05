#!/usr/bin/env python3
"""pulseguard — developer tool for running real-time messaging / fault scenarios on an authorised,
isolated QNX 8.0 guest (or the host-side C model) and producing a reproducible evidence bundle.

  pulseguard.py targets                      list configured targets
  pulseguard.py probe  <target>              probe a target and show what a run could honestly claim
  pulseguard.py scenarios                    list scenarios and which target classes define them
  pulseguard.py validate                     validate all configuration files
  pulseguard.py plan   <profile>             show what a run would do (nothing is executed)
  pulseguard.py run    <profile>             execute and write evidence/<run_id>/
  pulseguard.py verify <run_dir> [--evidence-root DIR] [--json]
                                             re-check a bundle: VERIFIED | PARTIAL | NO_MANIFEST | HASH_MISMATCH | INVALID | NOT_AVAILABLE
  pulseguard.py show   <run_dir>             print the summary of a bundle

Exit codes (run): 0 ok, 1 a scenario FAILED or verification found problems, 2 usage/config error, 3 BLOCKED.
Exit codes (verify): 0 VERIFIED, 1 HASH_MISMATCH/INVALID, 3 NOT_AVAILABLE, 4 PARTIAL/NO_MANIFEST.
"""
import argparse, json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pgrt import __version__
from pgrt.config import load_targets, load_scenarios, load_run_profile
from pgrt.schema import ConfigError, QNX_KINDS, TIER_QNX_TARGET
from pgrt.targets import probe
from pgrt.runner import Runner
from pgrt import evidence as ev
from pgrt.io import read_json

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

def _cfg(a):
    d = os.path.abspath(a.config)
    return load_targets(os.path.join(d, "targets.json")), load_scenarios(os.path.join(d, "scenarios")), d

def _profile(a, d):
    p = a.profile if os.path.exists(a.profile) else os.path.join(d, "profiles", a.profile if a.profile.endswith(".json") else a.profile + ".json")
    return load_run_profile(p)

def banner(tier):
    return {"HOST_MODEL": "[HOST MODEL — simulation on the developer host; NOT QNX]",
            "QNX_TARGET": "[QNX TARGET — commands executed on a verified QNX target]",
            "REPLAY": "[REPLAY — nothing executed]", "BLOCKED": "[BLOCKED — nothing executed]"}[tier]

def cmd_targets(a):
    t, _, _ = _cfg(a)
    for n, x in t.items():
        extra = " authorized_isolated=%s" % x.get("authorized_isolated") if x["kind"] in QNX_KINDS else ""
        print("%-14s %-10s%s\n    %s" % (n, x["kind"], extra, x.get("description", "")))
    return 0

def cmd_probe(a):
    t, _, _ = _cfg(a)
    if a.target not in t: print("unknown target", a.target); return 2
    r = probe(a.target, t[a.target])
    print(banner(r["tier"])); print(json.dumps(r, indent=1)); return 0 if r["tier"] != "BLOCKED" else 3

def cmd_scenarios(a):
    _, s, _ = _cfg(a)
    for i, x in s.items():
        print("%-24s variants: %-16s %s" % (i, ",".join(sorted(x["variants"])), x["title"]))
    return 0

def cmd_validate(a):
    t, s, d = _cfg(a)
    n = 0
    for p in sorted(os.listdir(os.path.join(d, "profiles"))):
        pr = load_run_profile(os.path.join(d, "profiles", p)); n += 1
        if pr["target"] not in t: raise ConfigError("profile %s: unknown target %s" % (p, pr["target"]))
        for sid in pr["scenarios"]:
            if sid not in s: raise ConfigError("profile %s: unknown scenario %s" % (p, sid))
    print("OK: %d targets, %d scenarios, %d profiles valid" % (len(t), len(s), n)); return 0

def cmd_plan(a):
    t, s, d = _cfg(a); pr = _profile(a, d); tg = t[pr["target"]]
    cls = "qnx" if tg["kind"] in QNX_KINDS else "host-model"
    print("target: %s (%s)  authorized_isolated=%s" % (pr["target"], tg["kind"], tg.get("authorized_isolated", "n/a")))
    if tg["kind"] in QNX_KINDS and not tg.get("authorized_isolated"):
        print("NOTE: this run would be BLOCKED — the tool does not connect unless authorized_isolated=true.")
    for sid in pr["scenarios"]:
        v = s[sid]["variants"].get(cls)
        print("- %s: %s" % (sid, "no %s variant -> NOT RUN" % cls if not v else "%d step(s), %d expectation(s)" % (len(v.get("steps", [])), len(v.get("expect", [])))))
        for st in (v or {}).get("steps", []): print("    %-10s %s" % (st["type"], st["id"]))
    return 0

def cmd_run(a):
    t, s, d = _cfg(a); pr = _profile(a, d)
    if a.target: pr["target"] = a.target
    if pr["target"] not in t: print("unknown target", pr["target"]); return 2
    for sid in pr["scenarios"]:
        if sid not in s: print("unknown scenario", sid); return 2
    root = os.path.abspath(a.out)
    os.makedirs(root, exist_ok=True)
    rd, summ = Runner(REPO, t, s, pr["target"], pr, root, command_line=" ".join(sys.argv)).run()
    print(banner(summ["tier"])); print("run:", rd); print("source kind:", summ["source_kind"])
    for x in summ["scenarios"]:
        lim = (" | limits: " + ", ".join(x["limits"])) if x.get("limits") else (" | " + x["reason"] if x.get("reason") else "")
        print("  %-8s %s%s" % (x["classification"], x["id"], lim))
    for m in summ["measurements"]: print("  measurement %s (%s): %s" % (m["name"], m["measured_on"], m["stats"]))
    print("  latency/jitter on QNX:", summ["latency"]["qnx_latency_jitter"])
    probs = ev.verify_bundle(rd)
    print("verify:", "OK" if not probs else "PROBLEMS"); [print("   -", p) for p in probs]
    tot = summ["totals"]["scenarios"]
    return 1 if probs or tot["FAIL"] else (3 if summ["tier"] == "BLOCKED" else 0)

EXIT_BY_STATUS = {"VERIFIED": 0, "HASH_MISMATCH": 1, "INVALID": 1, "NOT_AVAILABLE": 3, "PARTIAL": 4, "NO_MANIFEST": 4}

def cmd_verify(a):
    rd = os.path.abspath(a.run_dir)
    r = ev.verify_report(rd, os.path.abspath(a.evidence_root) if a.evidence_root else None,
                         require_bound_target=bool(getattr(a, "require_bound_target", False)))
    if a.json:
        print(json.dumps(r))
    else:
        print("%s%s" % (r["status"], (": " + r["reason"]) if r.get("reason") else ""))
        print("grade:", r.get("grade"), "| files hash-checked:", r.get("files_checked"), "| events checked:", r.get("events_checked", 0))
        for p in r["problems"]: print(" -", p)
    return EXIT_BY_STATUS[r["status"]]

def cmd_bundle(a):
    """Host-side: results directory (+ optional Cockpit telemetry capture) -> pgrt v2 bundle.  No target contact.
    Without a fully authenticated probe (probe + key + nonce ledger) the bundle is BLOCKED, never QNX_TARGET."""
    from pgrt import probe_binding as pb
    from pgrt.lifecycle_bundle import build_lifecycle_bundle
    probe = read_json(a.probe) if a.probe else None
    key = pb.load_key(a.probe_key_file) if a.probe_key_file else None
    rd, summ = build_lifecycle_bundle(os.path.abspath(a.results_dir), os.path.abspath(a.out), probe=probe, probe_key=key,
                                      nonce_ledger=a.nonce_ledger, synthetic=a.synthetic,
                                      telemetry_capture=os.path.abspath(a.telemetry_capture) if a.telemetry_capture else None,
                                      build_identity=os.path.abspath(a.build_identity) if a.build_identity else None)
    print("bundle:", rd)
    print(banner(summ["tier"]))
    print("totals:", json.dumps(summ["totals"]["scenarios"]))
    r = ev.verify_report(rd)
    print("verify:", r["status"], "| tier claim:", r.get("tier_claim"), "| verified tier:", r.get("verified_tier"),
          "| binding:", (r.get("target_binding") or {}).get("state"))
    return EXIT_BY_STATUS.get(r["status"], 1)

def cmd_build_identity(a):
    """Compare a recorded BUILD_IDENTITY.json with a source tree (read-only)."""
    from pgrt.build_identity import check_build_identity
    r = check_build_identity(os.path.abspath(a.identity), os.path.abspath(a.src))
    print(json.dumps(r, indent=1))
    return 0 if r["source_identity"] == "MATCH" else 1

def cmd_hv_collect(a):
    """Append Hypervisor observations from a registered collector to <results_dir>/hv.observations.jsonl.
    Collector 'none' (default) writes nothing (stage H0).  'fixture' is synthetic.  Real collectors are refused while
    the deployment model says authorized_isolated=false.  No target is contacted by this command."""
    from pgrt import hv_collector
    from pgrt.hv_producer import HvProducerError
    model = os.path.join(REPO, "config", "pulseguard", "hypervisor_deployment.json")
    out = os.path.join(os.path.abspath(a.results_dir), "hv.observations.jsonl")
    try:
        r = hv_collector.run_collection(model, out, a.collector, a.observer, run_ref=a.run_ref, fixture=a.fixture)
    except HvProducerError as ex:
        print("REFUSED:", ex); return 3
    print(json.dumps(r, indent=1)); return 0

def cmd_incident(a):
    """Command-confirmation ledger for a bundle: requested / received / confirmed (simulated) / unknown, plus what is NOT
    established.  Deterministic, read-only, no inference."""
    from pgrt import incident
    rp = incident.incident_report(os.path.abspath(a.run_dir))
    print(json.dumps(rp, indent=1) if a.json else incident.render_text(rp))
    return 0

def cmd_advise(a):
    """Offline advisory findings for a bundle (rules only; never authority).  Appends only NEW findings (by fingerprint)."""
    from pgrt import advisor
    try:
        res = advisor.advise_bundle(os.path.abspath(a.run_dir))
    except advisor.AdvisoryUnavailable as ex:
        print("ADVISORY UNAVAILABLE (no findings generated):", ex); return 3
    if a.out:
        print("appended %d new finding(s) (duplicates skipped)" % advisor.write_findings_jsonl(a.out, res))
    else:
        print(json.dumps({"advisory": True, "authority": advisor.AUTHORITY, "findings": res}, indent=2))
    return 0

def cmd_show(a):
    s = read_json(os.path.join(a.run_dir, "summary.json"))
    print(banner(s["tier"])); print(s["source_kind"]); print(json.dumps(s["totals"]))
    for x in s["scenarios"]: print(" ", x["classification"], x["id"])
    return 0

def main(argv=None):
    ap = argparse.ArgumentParser(prog="pulseguard", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--version", action="version", version="pulseguard " + __version__)
    ap.add_argument("--config", default=os.path.join(REPO, "config", "pulseguard"))
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("targets").set_defaults(f=cmd_targets)
    p = sub.add_parser("probe"); p.add_argument("target"); p.set_defaults(f=cmd_probe)
    sub.add_parser("scenarios").set_defaults(f=cmd_scenarios)
    sub.add_parser("validate").set_defaults(f=cmd_validate)
    p = sub.add_parser("plan"); p.add_argument("profile"); p.set_defaults(f=cmd_plan)
    p = sub.add_parser("run"); p.add_argument("profile"); p.add_argument("--target"); p.add_argument("--out", default=os.path.join(REPO, "evidence")); p.set_defaults(f=cmd_run)
    p = sub.add_parser("verify"); p.add_argument("run_dir"); p.add_argument("--require-bound-target", action="store_true", help="fail unless a QNX_TARGET claim is authenticated for this run"); p.add_argument("--evidence-root", help="require run_dir to be a real directory inside this root (no .., no symlinks)"); p.add_argument("--json", action="store_true", help="machine-readable result"); p.set_defaults(f=cmd_verify)
    p = sub.add_parser("show"); p.add_argument("run_dir"); p.set_defaults(f=cmd_show)
    p = sub.add_parser("bundle", help="build a pgrt v2 bundle from a collection directory (host-side only)")
    p.add_argument("results_dir"); p.add_argument("--out", default=os.path.join(REPO, "evidence"))
    p.add_argument("--telemetry-capture"); p.add_argument("--build-identity"); p.add_argument("--probe"); p.add_argument("--probe-key-file"); p.add_argument("--nonce-ledger")
    p.add_argument("--synthetic", action="store_true"); p.set_defaults(f=cmd_bundle)
    p = sub.add_parser("build-identity", help="compare a recorded BUILD_IDENTITY.json with a source tree (read-only)")
    p.add_argument("identity"); p.add_argument("--src", default=os.path.join(REPO, "src")); p.set_defaults(f=cmd_build_identity)
    p = sub.add_parser("hv-collect", help="append Hypervisor observations from a registered collector (default: none = H0)")
    p.add_argument("results_dir"); p.add_argument("--collector", default="none"); p.add_argument("--fixture")
    p.add_argument("--observer", default="target:hv_collector"); p.add_argument("--run-ref"); p.set_defaults(f=cmd_hv_collect)
    p = sub.add_parser("incident", help="command-confirmation ledger and what is NOT established (read-only)")
    p.add_argument("run_dir"); p.add_argument("--json", action="store_true"); p.set_defaults(f=cmd_incident)
    p = sub.add_parser("advise", help="offline advisory findings for a bundle (read-only, no authority)")
    p.add_argument("run_dir"); p.add_argument("--out"); p.set_defaults(f=cmd_advise)
    a = ap.parse_args(argv)
    try: return a.f(a)
    except ConfigError as ex:
        print("config error:", ex, file=sys.stderr); return 2

if __name__ == "__main__": sys.exit(main())
