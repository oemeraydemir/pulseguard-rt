"""Compatibility adapter: legacy `pg-evidence-1` runs (tool/pg_evidence_run.py / pg_evidence_verify.py) -> the pgrt
canonical verification interface.

WHY.  Two independent interpretations of "what does this evidence prove" must not coexist.  pgrt.evidence.verify_report
is the single, authoritative entry point and report shape (status, tier_claim, verified_tier, target_binding, grade,
problems).  Legacy bundles are not rewritten and keep their own integrity engine (pg_evidence_verify.verify, used here as
a LIBRARY for hash/manifest checks); everything ABOUT PROVENANCE is decided here, in pgrt terms, and can only be
conservative:
  * HOST_MODEL_TEST      -> tier_claim HOST_MODEL; verified_tier HOST_MODEL only when the legacy integrity result is
                            VERIFIED/VERIFIED_PARTIAL (it is host-model evidence, never target evidence)
  * QNX_GUEST_TEST (or any other kind) -> tier_claim QNX_TARGET but UNAUTHENTICATED: the legacy format has no
                            probe-to-run binding, so verified_tier is ALWAYS None and target_binding is UNBOUND.  The
                            adapter can never upgrade a legacy claim.
  * grade LEGACY_UNMARKED: the legacy format has no synthetic marker, so nothing is asserted about syntheticity.
  * clock_domain UNSTATED: legacy `mono_ns` carries no domain; it is never compared with another clock.
  * integrity != execution != functional success: `status` is integrity only (same meaning as in pgrt).
Original legacy checks are preserved verbatim under `legacy_checks`.
"""
import json, os, sys

LEGACY_SCHEMA = "pg-evidence-1"
_RESULT_TO_STATUS = {"VERIFIED": "VERIFIED", "VERIFIED_PARTIAL": "PARTIAL", "FAILED": "INVALID"}


def _summary(rundir):
    try:
        with open(os.path.join(rundir, "summary.json"), "r", encoding="utf-8") as f:
            s = json.load(f)
        return s if isinstance(s, dict) else None
    except (OSError, ValueError):
        return None


def is_legacy_bundle(rundir):
    s = _summary(rundir)
    return bool(s) and s.get("schema") == LEGACY_SCHEMA and "schema_version" not in s


def verify_legacy(rundir):
    tool_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    if tool_dir not in sys.path:
        sys.path.insert(0, tool_dir)
    import pg_evidence_verify as L      # legacy integrity engine, used as a library
    r = L.verify(rundir)
    result = r.get("result")
    status = _RESULT_TO_STATUS.get(result, "INVALID")
    checks = r.get("checks") if isinstance(r.get("checks"), list) else []
    problems = ["%s: %s" % (c.get("name"), c.get("detail")) for c in checks if isinstance(c, dict) and c.get("status") == "FAIL"]
    if result not in _RESULT_TO_STATUS:
        problems.append("legacy verifier returned an unexpected result %r (treated as INVALID)" % (result,))
    kind = r.get("source_kind")
    host = kind == "HOST_MODEL_TEST"
    integrity_ok = status in ("VERIFIED", "PARTIAL")
    return {
        "status": status, "problems": problems, "legacy": True,
        "run_id": r.get("run_id"),
        "tier_claim": "HOST_MODEL" if host else "QNX_TARGET",
        "verified_tier": "HOST_MODEL" if (host and integrity_ok) else None,
        "target_binding": {"state": "NOT_APPLICABLE" if host else "UNBOUND", "authenticated": False,
                           "reasons": [] if host else ["legacy bundle format has no probe-to-run binding; the QNX claim cannot be authenticated"]},
        "grade": "LEGACY_UNMARKED", "clock_domain": "UNSTATED",
        "integrity_engine": "pg_evidence_verify (legacy format, used as a library)",
        "legacy_checks": checks, "legacy_source_kind": kind,
        "manifest_present": True, "legacy_events": True, "files_checked": r.get("files_checked"),
        "run_dir": rundir,
    }
