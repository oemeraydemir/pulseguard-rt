#!/usr/bin/env python3
"""QNX Hypervisor build/artifact/runtime pipeline for component 14 (software side).

HONEST SCOPE.  What this module can do without the product: detect prerequisites, refuse to proceed, bind artifacts to
hashes, reject stale artifacts, and run/clean up processes through an injectable launcher.  What it deliberately does NOT do:
  * generate qvm configuration text: the qvm syntax of the INSTALLED product is not available here, and nothing is
    invented.  A qvm configuration is an INPUT file named by vms[].qvm_config_ref and hash-pinned by qvm_config_sha256;
  * guess a qvm command line: vms[].launch.argv must come from the model;
  * claim a build: "ARTIFACTS_COLLECTED" means files exist and match pinned hashes, nothing more.

Five separate levels (never merged): config_valid -> build_succeeded (artifacts verified) -> guest_booted ->
guest_service_ready -> scenario_passed.  Runtime PASS needs every level PASS, the REAL launcher, and observations whose
origin is "target".  A test double can never yield PASS.

CLI:  hv_build.py prereq | collect --out DIR | verify --manifest FILE | clean --out DIR | run --manifest FILE [--out DIR]
Exit: 0 ok, 1 failed/stale/inconsistent, 2 BLOCKED (prerequisite missing).
"""
import glob, hashlib, json, os, signal, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
import hv_static_check

MANIFEST_SCHEMA = "pulseguard.hv_artifact_manifest/1"
OWN_MARK = ".pg_hv_owned"
LEVELS = ("config_valid", "build_succeeded", "guest_booted", "guest_service_ready", "scenario_passed")


class HvBlocked(Exception):
    def __init__(self, missing):
        self.missing = list(missing)
        Exception.__init__(self, "BLOCKED: " + "; ".join(self.missing))


class HvStale(Exception):
    pass


def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def model_sha256(model):
    return hashlib.sha256(json.dumps(model, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def find_qvm(sdp_base, expected_arch=None):
    """Look for an installed 'qvm' executable under the SDP.  Nothing is assumed about its location.

    The Hypervisor Core package installs qvm for SEVERAL target architectures side by side.  Returning the first match found by
    os.walk() would hand back whichever directory happened to sort first, which on this host is the aarch64le binary.  So every
    candidate is inspected: binaries whose ELF machine contradicts their own target directory, or the requested `expected_arch`,
    are rejected instead of silently satisfying an x86_64 deployment with an ARM executable.
    """
    if not sdp_base or not os.path.isdir(sdp_base):
        return None
    seen = []
    for pat in ("target/qnx/*/sbin/qvm", "target/qnx/*/usr/sbin/qvm", "target/qnx/*/usr/bin/qvm", "host/*/*/usr/bin/qvm*", "**/qvm"):
        for c in sorted(glob.glob(os.path.join(sdp_base, pat), recursive=True)):
            # glob() splices the pattern onto the base verbatim, so on Windows the returned path mixes separators
            # ("...\target/qnx\x86_64\usr\sbin\qvm").  normalise so the value is usable as a path, comparable with
            # os.path.join() output, and stable when it is written into the hash-bound artifact manifest.
            c = os.path.normpath(c)
            if not (os.path.isfile(c) and os.path.basename(c) in ("qvm", "qvm.exe")):
                continue
            if c in seen:
                continue
            seen.append(c)
            # require_proven: qvm runs on the target, so an unreadable ELF identity in a target directory is a
            # corrupt/placeholder file, not an acceptable "unknown"
            ok, _ = hv_static_check.arch_consistent(c, expected_arch, require_proven=True)
            if ok:
                return c
    return None


def _resolve(p, base):
    return p if os.path.isabs(p) else os.path.join(base, p)


def detect_prerequisites(model, sdp_base=None, repo=REPO):
    """Returns a list of {id, satisfied, detail}.  `satisfied` is only True for what THIS environment proves; model-declared
    facts (licence, hardware, BSP) are recorded as declared-not-verified and never count as the product being present."""
    out = []
    add = lambda i, ok, det: out.append({"id": i, "satisfied": bool(ok), "detail": det})
    p0 = model.get("platform") or {}
    want = hv_static_check.ELF_MACHINES.get(hv_static_check.ARCH_DIRS.get(p0.get("target_arch"), -1))
    qvm = find_qvm(sdp_base, expected_arch=want)
    add("qnx_sdp", bool(sdp_base and os.path.isdir(sdp_base)), sdp_base or "no QNX SDP directory found")
    if qvm:
        verdict, mach_detail = hv_static_check.arch_verdict(qvm, want, require_proven=True)
        add("qvm_binary", verdict == "match", "%s [%s]" % (qvm, mach_detail))
    else:
        add("qvm_binary", False, "no architecture-consistent 'qvm' executable found under the SDP: QNX Hypervisor 8.0 product "
                                 "not installed for this target (other targets' binaries do not count)")
    p = model.get("platform") or {}
    for k, label in (("hypervisor_product", "hypervisor product identity"), ("hardware", "supported 64-bit hardware"), ("bsp", "BSP"), ("licence", "QNX Hypervisor licence")):
        v = p.get(k)
        add("platform." + k, v not in (None, ""), ("declared in model (not verified here): %s" % v) if v not in (None, "") else "%s not confirmed" % label)
    add("owner_authorization", model.get("authorized_isolated") is True, "authorized_isolated=%r" % model.get("authorized_isolated"))
    for v in model.get("vms") or []:
        if not v.get("enabled"):
            continue
        vid = v["id"]
        for ref, sha in (("qvm_config_ref", "qvm_config_sha256"), ("guest_image_ref", "guest_image_sha256")):
            if v.get(ref) in (None, ""):
                add("%s.%s" % (vid, ref), False, "not set"); continue
            path = _resolve(v[ref], repo)
            if not os.path.isfile(path):
                add("%s.%s" % (vid, ref), False, "file missing: %s" % path)
            elif v.get(sha) in (None, ""):
                add("%s.%s" % (vid, sha), False, "hash not pinned in model")
            else:
                got = sha256_file(path)
                add("%s.%s" % (vid, ref), got == v[sha], "sha256 matches pin" if got == v[sha] else "sha256 MISMATCH (pinned %s, actual %s)" % (v[sha], got))
        argv = (v.get("launch") or {}).get("argv")
        add("%s.launch.argv" % vid, isinstance(argv, list) and bool(argv) and all(isinstance(a, str) for a in argv), "launch.argv %s" % ("set" if argv else "not set (qvm command line is never guessed)"))
        rd = v.get("readiness") or {}
        add("%s.readiness" % vid, bool(rd.get("boot_marker")) and bool(rd.get("service_marker")), "readiness boot_marker/service_marker %s" % ("set" if rd.get("boot_marker") and rd.get("service_marker") else "not set"))
    for c in model.get("channels") or []:
        add("channel.%s.transport" % c.get("id"), bool(c.get("transport")), "transport %s" % (c.get("transport") or "unresolved"))
    return out


def missing(prereqs):
    return ["%s: %s" % (x["id"], x["detail"]) for x in prereqs if not x["satisfied"]]


def toolchain_identity(sdp_base):
    qvm = find_qvm(sdp_base)
    return {"sdp_base": sdp_base, "qvm_path": qvm, "qvm_sha256": sha256_file(qvm) if qvm else None}


def collect(model, out_dir, sdp_base=None, repo=REPO, profile=None):
    """Verify prerequisites + static model, then copy-free COLLECT: write a manifest binding config, toolchain and every
    enabled guest's config/image to their hashes.  Raises HvBlocked / ValueError.  Never writes a manifest for a blocked or inconsistent model."""
    st = hv_static_check.check(model, repo)
    if st["model"] != "CONSISTENT":
        # An artifact whose recorded sha256 no longer matches its file is a STALE/MISMATCHED pin, i.e. a blocked prerequisite,
        # not a malformed model.  Surfaced as HvBlocked so callers can report the exact missing item.
        art = [e for e in st["errors"] if "STALE or modified artifact" in e or "does not exist (artifact missing)" in e or "unbound artifact" in e]
        if art:
            raise HvBlocked(["artifact MISMATCH: %s" % e for e in art])
        raise ValueError("static model INCONSISTENT: %s" % "; ".join(st["errors"]))
    miss = missing(detect_prerequisites(model, sdp_base, repo))
    if miss:
        raise HvBlocked(miss)
    tc = toolchain_identity(sdp_base)
    vms = {}
    for v in model["vms"]:
        if not v.get("enabled"):
            continue
        vms[v["id"]] = {"role": v["role"],
                        "qvm_config_ref": v["qvm_config_ref"], "qvm_config_sha256": sha256_file(_resolve(v["qvm_config_ref"], repo)),
                        "guest_image_ref": v["guest_image_ref"], "guest_image_sha256": sha256_file(_resolve(v["guest_image_ref"], repo)),
                        "launch_argv": v["launch"]["argv"], "readiness": v["readiness"]}
    prof = {}
    if profile is not None:
        import hv_target_profile as _tp
        rep = _tp.validate_profile(profile, None)
        if not rep["usable"]:
            raise HvBlocked(["target profile not usable (%s)" % rep["verdict"]])
        prof = {"profile_sha256": rep["profile_sha256"], "allocation": {v["id"]: {k: v.get(k) for k in ("vcpus", "vcpu_affinity", "memory", "devices")} for v in model["vms"] if v.get("enabled")}}
        prof["allocation_sha256"] = _tp.canon_sha256(prof["allocation"])
    man = {"schema": MANIFEST_SCHEMA, "profile": prof, "model_sha256": model_sha256(model), "toolchain": tc, "vms": vms,
           "created_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "meaning": "artifacts exist and match pinned hashes; this is NOT a hypervisor build, boot or isolation result"}
    man["manifest_identity_sha256"] = hashlib.sha256(json.dumps({k: man[k] for k in ("model_sha256", "toolchain", "vms", "profile")}, sort_keys=True).encode()).hexdigest()
    os.makedirs(out_dir, exist_ok=True)
    mark = os.path.join(out_dir, OWN_MARK)
    if not os.path.exists(mark):
        if os.listdir(out_dir):
            raise ValueError("refusing to use non-empty directory %s that this pipeline does not own" % out_dir)
        open(mark, "w").write("owned by hv_build.py\n")
    path = os.path.join(out_dir, "hv_manifest.json")
    json.dump(man, open(path, "w"), indent=1, sort_keys=True)
    return path, man


def verify(manifest, model, sdp_base=None, repo=REPO, profile=None):
    """Reject stale artifacts: any difference between the manifest and the CURRENT model/files/toolchain is a failure.  Returns [] if fresh."""
    stale = []
    if manifest.get("schema") != MANIFEST_SCHEMA:
        return ["manifest schema %r unsupported" % manifest.get("schema")]
    if manifest.get("model_sha256") != model_sha256(model):
        stale.append("deployment model changed since collection")
    mp = manifest.get("profile") or {}
    if mp.get("profile_sha256"):
        import hv_target_profile as _tp
        if profile is None: stale.append("manifest is bound to a target profile but none was supplied")
        elif _tp.canon_sha256(profile) != mp["profile_sha256"]: stale.append("target profile changed since collection")
    elif profile is not None:
        stale.append("manifest was collected without a target profile")
    tc = toolchain_identity(sdp_base)
    if tc["qvm_sha256"] != (manifest.get("toolchain") or {}).get("qvm_sha256"):
        stale.append("qvm toolchain differs from the collected one")
    expected = {v["id"] for v in model.get("vms") or [] if v.get("enabled")}
    if set((manifest.get("vms") or {}).keys()) != expected:
        stale.append("enabled VM set differs (manifest %s vs model %s)" % (sorted(manifest.get("vms") or {}), sorted(expected)))
    for vid, rec in (manifest.get("vms") or {}).items():
        for ref, sha in (("qvm_config_ref", "qvm_config_sha256"), ("guest_image_ref", "guest_image_sha256")):
            p = _resolve(rec[ref], repo)
            if not os.path.isfile(p): stale.append("%s: %s missing" % (vid, rec[ref]))
            elif sha256_file(p) != rec[sha]: stale.append("%s: %s changed after collection" % (vid, rec[ref]))
    return stale


def clean(out_dir):
    """Remove only a directory this pipeline created (ownership mark present), and only the files it writes."""
    if not os.path.isdir(out_dir):
        return []
    if not os.path.exists(os.path.join(out_dir, OWN_MARK)):
        raise ValueError("refusing to clean %s: not owned by hv_build.py" % out_dir)
    removed = []
    for n in ("hv_manifest.json", "hv_run.json", OWN_MARK):
        p = os.path.join(out_dir, n)
        if os.path.exists(p):
            os.remove(p); removed.append(n)
    try: os.rmdir(out_dir)
    except OSError: pass
    return removed


# ----------------------------------------------------------------------------- runtime orchestration
class OwnedProcess:
    """A child we started, in its own process group so cleanup cannot miss descendants and cannot touch anything else."""
    real = True

    def __init__(self, argv, lines):
        kw = {"start_new_session": True} if os.name != "nt" else {"creationflags": getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)}
        self.p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **kw)
        self.lines = lines
        self.t = threading.Thread(target=self._pump, daemon=True); self.t.start()

    def _pump(self):
        for ln in self.p.stdout:
            self.lines.append(ln.rstrip("\n"))

    def alive(self):
        return self.p.poll() is None

    def stop(self, grace=3.0):
        if self.p.poll() is None:
            try:
                if os.name != "nt": os.killpg(self.p.pid, signal.SIGTERM)
                else: self.p.terminate()
            except (ProcessLookupError, OSError): pass
            try: self.p.wait(grace)
            except subprocess.TimeoutExpired:
                try:
                    if os.name != "nt": os.killpg(self.p.pid, signal.SIGKILL)
                    else: self.p.kill()
                except (ProcessLookupError, OSError): pass
                try: self.p.wait(grace)
                except subprocess.TimeoutExpired: pass
        return self.p.poll() is not None


def _default_launcher(argv, lines):
    return OwnedProcess(argv, lines)


_default_launcher.real = True


def run_runtime(model, manifest, sdp_base=None, boot_timeout_s=60.0, service_timeout_s=60.0, scenario=None,
                launcher=_default_launcher, repo=REPO, poll_s=0.05, profile=None):
    """Launch order: safety guest first, observer(s) after the safety guest is service-ready.  Every started process is owned and stopped
    in `finally`.  `scenario(ctx)` must return True only for an actual observed scenario outcome; None/absent => scenario NOT_RUN.
    Returns a dict with the five levels, per-VM detail, cleanup result and a verdict that is PASS only for a real launcher."""
    lv = {k: "NOT_RUN" for k in LEVELS}
    res = {"levels": lv, "vms": {}, "cleanup": {}, "blocked": [], "launcher_real": bool(getattr(launcher, "real", False))}
    st = hv_static_check.check(model)
    lv["config_valid"] = "PASS" if st["model"] == "CONSISTENT" else "FAIL"
    if lv["config_valid"] != "PASS":
        res["verdict"] = "FAIL"; res["reason"] = st["errors"]; return res
    miss = missing(detect_prerequisites(model, sdp_base, repo))
    if miss:
        lv["build_succeeded"] = "BLOCKED"; res.update(verdict="BLOCKED", blocked=miss, reason="prerequisites missing; nothing launched"); return res
    stale = verify(manifest, model, sdp_base, repo, profile)
    if stale:
        lv["build_succeeded"] = "FAIL"; res.update(verdict="FAIL", reason=["stale artifacts: " + s for s in stale]); return res
    lv["build_succeeded"] = "PASS"
    procs, order = {}, sorted(manifest["vms"], key=lambda k: manifest["vms"][k]["role"] != "safety_guest")
    boot_ok, svc_ok, obs = {}, {}, {}
    try:
        for vid in order:
            rec = manifest["vms"][vid]
            lines = []
            try:
                procs[vid] = launcher(rec["launch_argv"], lines)
            except OSError as ex:
                res["vms"][vid] = {"launch_error": str(ex)}; boot_ok[vid] = False; break
            d = res["vms"][vid] = {"lines": lines}
            for key, tmo, tab in (("boot_marker", boot_timeout_s, boot_ok), ("service_marker", service_timeout_s, svc_ok)):
                t0, hit = time.time(), False
                while time.time() - t0 < tmo:
                    if any(rec["readiness"][key] in ln for ln in list(lines)): hit = True; break
                    if not procs[vid].alive(): d["exited_early"] = True; break
                    time.sleep(poll_s)
                tab[vid] = hit
                d[key + "_seen"] = hit
                if not hit:
                    d["timeout" if not d.get("exited_early") else "exit"] = key; break
            if vid == order[0] and not (boot_ok.get(vid) and svc_ok.get(vid)):
                break   # safety guest not ready: observers are not started (they have no authority and no purpose without it)
        enabled = list(manifest["vms"])
        lv["guest_booted"] = "PASS" if all(boot_ok.get(v) for v in enabled) else "FAIL"
        lv["guest_service_ready"] = "PASS" if all(svc_ok.get(v) for v in enabled) else ("FAIL" if lv["guest_booted"] == "PASS" or any(svc_ok.values()) or any(boot_ok.values()) else "NOT_RUN")
        if lv["guest_booted"] == "FAIL" and not any(boot_ok.values()): lv["guest_service_ready"] = "NOT_RUN"
        if lv["guest_service_ready"] == "PASS" and scenario is not None:
            try: lv["scenario_passed"] = "PASS" if scenario({"lines": {v: res["vms"][v]["lines"] for v in res["vms"]}}) is True else "FAIL"
            except Exception as ex: lv["scenario_passed"] = "FAIL"; res["scenario_error"] = repr(ex)
    finally:
        for vid, pr in procs.items():
            res["cleanup"][vid] = "stopped" if pr.stop() else "STILL_RUNNING"
    for v in res["vms"].values():
        if "lines" in v: v["lines"] = v["lines"][-40:]
    left = [k for k, s in res["cleanup"].items() if s != "stopped"]
    if left:
        res["verdict"] = "FAIL"; res["reason"] = ["cleanup failed, process may remain: %s" % left]
    elif all(lv[k] == "PASS" for k in LEVELS):
        res["verdict"] = "PASS" if res["launcher_real"] else "NOT_RUN"
        if not res["launcher_real"]: res["reason"] = ["launcher is a test double: host-test evidence only, never runtime PASS"]
    else:
        res["verdict"] = "FAIL" if "FAIL" in lv.values() else "INCOMPLETE"
    res["evidence_class"] = "TARGET_RUNTIME" if res["launcher_real"] else "HOST_TEST_DOUBLE"
    return res


def classify(static_model, prereqs, artifacts_state, runtime):
    """Evidence classification kept strictly layered: static_model != build/artifacts != boot != service != scenario != physical."""
    return {"static_model": static_model, "prerequisites_missing": missing(prereqs) if prereqs else [],
            "artifacts": artifacts_state, "runtime_levels": (runtime or {}).get("levels"),
            "runtime_verdict": (runtime or {}).get("verdict", "NOT_RUN"),
            "isolation_proven": False, "physical_acceptance": "NOT_RUN",
            "note": "isolation is not provable from configuration or from a host run"}


def _sdp():
    try:
        import pg_master
        return pg_master.find_sdp()[0]
    except Exception:
        return None


def main(argv):
    if not argv:
        print(__doc__); return 1
    cmd, rest = argv[0], argv[1:]
    model = json.load(open(hv_static_check.DEFAULT))
    sdp = _sdp()
    opt = lambda k, d=None: rest[rest.index(k) + 1] if k in rest else d
    if cmd == "prereq":
        pr = detect_prerequisites(model, sdp)
        print(json.dumps({"prerequisites": pr, "blocked": bool(missing(pr))}, indent=1)); return 2 if missing(pr) else 0
    try:
        if cmd == "collect":
            path, _ = collect(model, opt("--out", os.path.join(REPO, "evidence", "hv_artifacts")), sdp); print(path); return 0
        if cmd == "verify":
            s = verify(json.load(open(opt("--manifest"))), model, sdp); print(json.dumps({"stale": s})); return 1 if s else 0
        if cmd == "clean":
            print(clean(opt("--out"))); return 0
        if cmd == "run":
            r = run_runtime(model, json.load(open(opt("--manifest"))), sdp)
            if opt("--out"):
                os.makedirs(opt("--out"), exist_ok=True); json.dump(r, open(os.path.join(opt("--out"), "hv_run.json"), "w"), indent=1, default=str)
            print(json.dumps(r, indent=1, default=str)); return {"PASS": 0, "BLOCKED": 2}.get(r["verdict"], 1)
    except HvBlocked as ex:
        print(json.dumps({"status": "BLOCKED", "missing": ex.missing}, indent=1)); return 2
    except (ValueError, OSError) as ex:
        print("ERROR: %s" % ex); return 1
    print(__doc__); return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
