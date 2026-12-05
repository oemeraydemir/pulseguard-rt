"""Scenario runner. Executes scenarios on the host model or on a verified QNX target and writes one evidence bundle.

Honesty rules enforced here (and re-checked independently by evidence.verify_report):
  * tier is decided by targets.probe(); an unauthorised/unreachable/non-QNX/SDK-less target is BLOCKED and nothing runs;
  * numbers only ever come from raw files written by a program in the same run; the raw file and its SHA-256 are kept;
  * observed events are emitted only on behalf of a harness/target/test/replay source, never as the runner itself;
  * an unmet required expectation is a FAIL; a scenario without a variant for the target class is NOT RUN, never PASS.
"""
import datetime, json, os, re, shlex, subprocess
from . import __version__
from . import evidence as ev
from .events import EventLog
from .io import read_json, write_json, write_text, read_lines
from .schema import (QNX_KINDS, EVENT_TYPES, TIER_HOST_MODEL, TIER_QNX_TARGET, TIER_REPLAY, TIER_BLOCKED)
from .targets import probe, SshTransport

PASSTHROUGH = frozenset("SAFE_STOP_SENT STATE_STOPPED ZERO_MOTION_VERIFIED ACK_NOT_OBSERVED RESUME_RECEIVED "
                        "MODEL_ADVANCED FLOW_RESTART_CONFIRMED".split())
CASE_RE = re.compile(r"^\s*(PASS|FAIL)\s*:?\s+(\S.*?)\s*$")
STATUSES = ("PASS", "FAIL", "NOT RUN", "BLOCKED")

def _utc(): return datetime.datetime.now(datetime.timezone.utc).isoformat()
def _posix(p): return str(p).replace("\\", "/")

# POSIX shell used for build/exec steps.
#
# On Windows, a bare "bash" does NOT reliably resolve to Git Bash: PATH often
# contains C:\Windows\System32\bash.exe, which is the WSL launcher.  Invoking it
# from a non-interactive context fails with a UTF-16 "Zugriff verweigert" /
# "Access is denied" message and exit code 1 - which then looks like a compiler
# or build failure although no compiler ever ran.  That is exactly how every
# `qnx`-variant build was reported as failing until 2026-11-29.
#
# Resolution order: $PRT_SH, then the shells that actually work here (Git for
# Windows bash, its usr/bin sibling, sh), and only then a bare "bash".
def _shell():
    cands = [os.environ.get("PRT_SH")]
    if os.name == "nt":
        for pf in (os.environ.get("ProgramFiles"), r"C:\Program Files"):
            if pf:
                cands += [os.path.join(pf, "Git", "bin", "bash.exe"),
                          os.path.join(pf, "Git", "usr", "bin", "bash.exe")]
    # bash BEFORE sh: the build/exec commands use bash features (`source`, process substitution).  On Linux `sh` is often dash,
    # where `source` is a syntax error and every qnx-variant build then reads as a failure.  The probe below still skips a
    # launcher that cannot run `exit 0` (e.g. the Windows WSL stub), so a bare "bash" is safe to try early.
    cands += ["bash", "sh"]
    for c in cands:
        if not c: continue
        try:
            p = subprocess.run([c, "-c", "exit 0"], capture_output=True, timeout=20)
            if p.returncode == 0: return c
        except (OSError, subprocess.SubprocessError): continue
    return "bash"

_SHELL = None

def _built_output(out):
    """Resolve the file a compiler actually produced for a requested -o path.

    MinGW appends .exe even when -o names an extensionless file, so a successful
    build would otherwise read as a failure here (`rc=0` but `out` absent).
    Rename it back to the requested name so the logical binary name, the hash
    manifest key and the {bin}/... command all stay identical on every host.
    Git-Bash executes an extensionless PE without difficulty.  Only a real
    .exe next to a missing requested output is considered; a genuinely failed
    compile still has no output and still fails.
    """
    if os.path.isfile(out): return out
    if os.name == "nt" and not out.lower().endswith(".exe") and os.path.isfile(out + ".exe"):
        os.replace(out + ".exe", out)
        return out
    return None

def _local(cmd, cwd, timeout):
    global _SHELL
    if _SHELL is None: _SHELL = _shell()
    try:
        p = subprocess.run([_SHELL, "-c", cmd], capture_output=True, text=True, encoding="utf-8", errors="replace", cwd=cwd, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except FileNotFoundError: return 127, "", "shell not found: %s" % _SHELL
    except subprocess.TimeoutExpired as ex: return 124, "", "timeout after %ss" % timeout

class Runner:
    def __init__(self, repo, targets, scenarios, target_name, profile, out_root, command_line="", transport=None):
        self.repo, self.targets, self.scenarios = os.path.abspath(repo), targets, scenarios
        self.tname, self.profile, self.root = target_name, profile, os.path.abspath(out_root)
        self.command_line, self.transport = command_line, transport

    # ---- helpers -------------------------------------------------------------------------------------------
    def _ctx(self, sc_id, on_target, target):
        c = {"repo": _posix(self.repo), "bin": _posix(os.path.join(self.rd, "bin")), "run_dir": _posix(self.rd),
             "logs_dir": _posix(os.path.join(self.rd, "logs")), "raw_dir": _posix(os.path.join(self.rd, "raw")),
             "seed": self.profile.get("seed", 0), "iterations": self.profile.get("iterations", 1), "run_id": self.run_id}
        if on_target:
            d = target.get("deploy", {}).get("dir", "/data/home/root").rstrip("/"); c["deploy_dir"] = d; c["out_dir"] = d
        else: c["out_dir"] = c["raw_dir"]
        c["events_out"] = "%s/%s.events.jsonl" % (c["out_dir"], sc_id); c["latency_out"] = "%s/%s.latency.json" % (c["out_dir"], sc_id)
        return c

    @staticmethod
    def _sub(s, ctx, quote):
        return re.sub(r"\{(\w+)\}", lambda m: (shlex.quote(str(ctx[m.group(1)])) if quote else str(ctx[m.group(1)])) if m.group(1) in ctx else m.group(0), s)

    def _logs(self, sc_id, step_id, out, err):
        base = "%s.%s" % (sc_id, step_id)
        write_text(os.path.join(self.rd, "logs", base + ".out.txt"), out or ""); write_text(os.path.join(self.rd, "logs", base + ".err.txt"), err or "")
        return "logs/%s.out.txt" % base

    def _ingest(self, sc_id, step_id, path, domain, binary):
        """Convert a harness's own event lines (legacy v1 JSONL) into schema-v2 events carrying an observer source."""
        n = 0
        for ln in read_lines(path):
            if not ln.strip(): continue
            try: h = json.loads(ln)
            except ValueError: h = None
            if not isinstance(h, dict): self.log.emit("NOTE", sc_id, step_id, {"harness_line_unparsable": ln[:200]}, domain=domain); continue
            kind = h.get("kind") if isinstance(h.get("kind"), str) else ""
            t = h.get("t_mono_ns"); t = t if isinstance(t, int) and not isinstance(t, bool) and t >= 0 else None
            payload = {"harness_kind": kind, "harness_scenario": h.get("scenario"), "detail": str(h.get("detail", ""))[:500], "harness_seq": h.get("seq")}
            if "model_clock_ms" in h: payload["model_clock_ms"] = h["model_clock_ms"]
            et = kind if kind in PASSTHROUGH else "NOTE"
            if t is None: et = "NOTE"; payload["note"] = "harness timestamp missing/invalid"
            self.log.emit(et, sc_id, step_id, payload, component="harness:" + binary, domain=domain, t_mono_ns=t); n += 1
        return n

    # ---- steps ---------------------------------------------------------------------------------------------
    def _build(self, sc_id, st, target, cls):
        b = target.get("build", {}); out = os.path.join(self.rd, "bin", st["output"])
        srcs = [s if os.path.isabs(s) else os.path.join(self.repo, s) for s in st["sources"]]
        # Target-level include dirs (e.g. a test double whose "qcc" wraps the host
        # compiler) apply to every step; step-level dirs add to them. A real QNX
        # target config declares none, so production builds are unaffected.
        inc_dirs = list(b.get("include", [])) + list(st.get("include", []))
        inc = ["-I" + (i if os.path.isabs(i) else os.path.join(self.repo, i)) for i in inc_dirs]
        if cls == "host-model":
            cc = b.get("cc", "gcc"); flags = b.get("cflags", ["-O2", "-Wall", "-Wextra"]); pre = ""
        else:
            cc = b.get("cc", "qcc"); flags = list(b.get("cc_args", [])) + list(b.get("cflags", []))
            # expanduser BEFORE _posix: doing it the other way round yields a mixed
            # separator path ("<home>/qnx800/...") that the POSIX shell cannot source.
            pre = "source %s >/dev/null 2>&1; " % shlex.quote(_posix(os.path.expanduser(b.get("qnx_sdp_env", ""))))
        cmd = pre + " ".join(shlex.quote(x) for x in [cc] + flags + ["-o", _posix(out)] + [_posix(s) for s in srcs] + inc + list(st.get("ldflags", [])))
        self.log.emit("BUILD_START", sc_id, st["id"], {"compiler": cc, "sources": st["sources"], "output": st["output"]})
        missing = [s for s in srcs if not os.path.isfile(s)]
        if missing: rc, so, se = 2, "", "source not found: " + ", ".join(missing)
        else: rc, so, se = _local(cmd, self.repo, 300)
        log = self._logs(sc_id, st["id"], so, se)
        built = _built_output(out) if rc == 0 else None
        ok = built is not None
        payload = {"rc": rc}
        if ok: self.binary_hashes[st["output"]] = ev.sha256_file(built); payload["sha256"] = self.binary_hashes[st["output"]]
        self.log.emit("BUILD_END", sc_id, st["id"], payload)
        return {"classification": "PASS" if ok else "FAIL", "reason": "" if ok else "build failed (rc=%s): %s" % (rc, (se or "").strip()[:300]), "exit_code": rc, "log": log}

    def _exec(self, sc_id, st, cls, tr, target):
        t = st["type"]; on_target = cls == "qnx" and st.get("where", "target") == "target"
        ctx = self._ctx(sc_id, on_target, target); res = {"exit_code": None}
        fail = lambda why: dict(res, classification="FAIL", reason=why)
        outs = list(st.get("outputs", []))
        for k, suf in (("events_out", ".events.jsonl"), ("latency_out", ".latency.json")):
            if "{%s}" % k in st.get("command", ""): outs.append(sc_id + suf)
        ddir = ctx.get("deploy_dir")
        if on_target:
            for f in st.get("deploy_files", []):
                local = self._sub(f, ctx, False)
                if not os.path.isfile(local): return fail("deploy file missing: " + local)
                base = os.path.basename(local); remote = ddir + "/" + base
                if tr.put(local, remote) != 0: return fail("deploy failed: " + base)
                hc = target.get("deploy", {}).get("hash_command", "sha256sum {path}").replace("{path}", shlex.quote(remote))
                rc, so, _ = tr.run(hc, timeout=60); tok = (so or "").split()
                # GNU sha256sum prefixes the whole line with '\' when the file name contains
                # characters it must escape (a Windows path with backslashes does). That marker
                # is not part of the digest; strip only that one leading byte before comparing.
                gh = tok[0][1:] if rc == 0 and tok and tok[0].startswith("\\") else (tok[0] if rc == 0 and tok else "")
                hh = ev.sha256_file(local)
                self.hash_match[base] = "MATCH" if gh == hh else ("MISMATCH" if gh else "NOT VERIFIED")
                self.log.emit("ARTIFACT", sc_id, st["id"], {"deployed": base, "host_sha256": hh, "guest_sha256": gh, "match": self.hash_match[base]})
                if gh != hh: return fail("host/guest SHA-256 mismatch for %s (host %s, guest %s)" % (base, hh[:12], gh[:12] or "n/a"))
            for o in outs: tr.run("rm -f " + shlex.quote(ddir + "/" + o), timeout=30)     # never fetch a stale file from an earlier run
        rc, so, se = 0, "", ""
        if st.get("command"):
            cmd = self._sub(st["command"], ctx, True); to = st.get("timeout", 120)
            rc, so, se = tr.run(cmd, timeout=to, cwd=ddir) if on_target else _local(cmd, self.repo, to)
        res["exit_code"] = rc; res["log"] = self._logs(sc_id, st["id"], so, se)
        if on_target:
            for o in outs:
                if tr.get(ddir + "/" + o, os.path.join(self.rd, "raw", o)) == 0: self.pending_art.append((sc_id, st["id"], "raw/" + o))
        elif outs:
            for o in outs:
                if os.path.isfile(os.path.join(self.rd, "raw", o)): self.pending_art.append((sc_id, st["id"], "raw/" + o))
        p = st["parse"]; f = p["format"]
        if t == "measure": return self._measure(sc_id, st, res, rc)
        if f == "exit_code":
            return dict(res, classification="PASS" if rc == 0 else "FAIL", reason="" if rc == 0 else "exit code %s" % rc)
        if f == "cases":
            cases = [(m.group(1), m.group(2)) for m in (CASE_RE.match(l) for l in (so or "").splitlines()) if m]
            comp = "test:%s.%s" % (sc_id, st["id"])
            for verdict, name in cases:
                self.log.emit("TEST_CASE_PASS" if verdict == "PASS" else "TEST_CASE_FAIL", sc_id, st["id"], {"name": name}, component=comp)
                if verdict == "PASS": self.cases_pass.append(name)
            nf = sum(1 for v, _ in cases if v == "FAIL"); res["cases"] = {"pass": len(cases) - nf, "fail": nf}
            if not cases: return fail("no PASS/FAIL case lines in the output (exit code %s)" % rc)
            ok = rc == 0 and nf == 0
            return dict(res, classification="PASS" if ok else "FAIL", reason="" if ok else "%d case(s) failed, exit code %s" % (nf, rc))
        if f == "events_jsonl":
            ep = os.path.join(self.rd, "raw", p.get("file", sc_id + ".events.jsonl"))
            if not os.path.isfile(ep): return fail("harness event file was not produced (exit code %s)" % rc)
            binary = os.path.basename(self._sub(st["deploy_files"][0], ctx, False)) if (on_target and st.get("deploy_files")) else self._harness_name(st)
            n = self._ingest(sc_id, st["id"], ep, "target" if on_target else "host", binary); res["events"] = n
            ok = rc == 0 and n > 0
            return dict(res, classification="PASS" if ok else "FAIL", reason="" if ok else "harness exit code %s, %d event(s)" % (rc, n))
        return fail("unsupported parse format " + f)

    @staticmethod
    def _harness_name(st):
        m = re.search(r"\{bin\}/([A-Za-z0-9_.-]+)", st.get("command", ""))
        return m.group(1) if m else "harness"

    def _measure(self, sc_id, st, res, rc):
        p = st["parse"]; fail = lambda why: dict(res, classification="FAIL", reason=why)
        if st.get("command") and rc != 0: return fail("measurement program exit code %s" % rc)
        path = os.path.join(self.rd, "raw", p["file"])
        if not os.path.isfile(path): return fail("raw measurement file was not produced: raw/" + p["file"])
        try: raw = read_json(path)
        except (OSError, ValueError): return fail("raw measurement file is not JSON")
        if not isinstance(raw, dict): return fail("raw measurement file is not a JSON object")
        plat = raw.get("platform")
        if self.tier == TIER_QNX_TARGET:
            if plat != "qnx": return fail("raw file platform is %r: only a QNX-built measurement program writes platform=qnx" % (plat,))
        else:
            if plat == "qnx": return fail("raw file claims platform=qnx in a %s run" % self.tier)
            if p["name"].startswith("qnx"): return fail("a %s run must not carry a qnx_* measurement name" % self.tier)
        stats = {k: v for k, v in raw.items() if isinstance(v, (int, float)) and not isinstance(v, bool)}
        for k, v in raw.items():
            if isinstance(v, dict) and all(isinstance(x, (int, float)) and not isinstance(x, bool) for x in v.values()): stats[k] = v
        m = {"name": p["name"], "scenario": sc_id, "raw_file": "raw/" + p["file"], "raw_sha256": ev.sha256_file(path),
             "measured_on": self.tier, "rt_claim": False, "unit": raw.get("unit", "us" if "latency_us" in raw else ""), "stats": stats}
        if isinstance(raw.get("caveat"), str): m["caveat"] = raw["caveat"]
        self.measurements.append(m)
        self.log.emit("MEASUREMENT", sc_id, st["id"], {"name": m["name"], "raw_file": m["raw_file"], "measured_on": m["measured_on"]})
        return dict(res, classification="PASS", reason="")

    # ---- expectations ----------------------------------------------------------------------------------------
    def _expect(self, cls, ex, events):
        if ex["kind"] == "events_sequence":
            it = iter(e["event_type"] for e in events); met = all(any(x == want for x in it) for want in ex["sequence"])
        else:
            rx = re.compile(ex["regex"]); met = sum(1 for n in self.cases_pass if rx.search(n)) >= ex.get("min", 1)
        if met: return "MET", False
        return ("NOT_OBSERVED", False) if cls in ex.get("optional_on", []) else ("UNMET", True)

    def _scenario(self, sc, cls, tr, target):
        v = sc["variants"][cls]; tests = []; failed = False
        self.cases_pass = []; mark = len(self.sc_events)
        self.log.emit("SCENARIO_START", sc["id"], payload={"title": sc["title"], "variant": cls})
        for st in v["steps"]:
            self.log.emit("STEP_START", sc["id"], st["id"], {"type": st["type"]})
            r = self._build(sc["id"], st, target, cls) if st["type"] == "build" else self._exec(sc["id"], st, cls, tr, target)
            r.update(name="%s/%s" % (sc["id"], st["id"]), type=st["type"]); tests.append(r)
            for a_sc, a_st, a_f in self.pending_art: self.log.emit("ARTIFACT", a_sc, a_st, {"raw_file": a_f})   # after harness events: keeps host-clock order
            self.pending_art = []
            self.log.emit("STEP_END", sc["id"], st["id"], {"classification": r["classification"], "reason": r.get("reason", "")})
            if r["classification"] == "FAIL": failed = True; break
        evs = [e for e in self.sc_events[mark:] if e["scenario"] and e["scenario"]["id"] == sc["id"]]
        limits, exps, why = [], [], []
        for ex in v.get("expect", []):
            status, bad = self._expect(cls, ex, evs); exps.append({"id": ex["id"], "status": status})
            if status == "NOT_OBSERVED": limits.append(ex["id"])
            if bad: failed = True; why.append("required expectation %s unmet" % ex["id"])
        failed_steps = [t["reason"] for t in tests if t["classification"] == "FAIL"]
        cl = "FAIL" if failed else "PASS"
        entry = {"id": sc["id"], "title": sc["title"], "variant": cls, "classification": cl, "limits": limits, "expectations": exps,
                 "reason": "; ".join(failed_steps + why)}
        self.log.emit("SCENARIO_END", sc["id"], payload={"classification": cl, "limits": limits})
        return entry, tests

    # ---- run -------------------------------------------------------------------------------------------------
    def run(self):
        os.makedirs(self.root, exist_ok=True)
        self.run_id, self.rd, g = ev.new_run_dir(self.root, self.repo, self.tname)
        target = self.targets[self.tname]; kind = target["kind"]; cls = "qnx" if kind in QNX_KINDS else "host-model"
        tr = (self.transport or SshTransport(target)) if kind in QNX_KINDS else None
        pr = probe(self.tname, target, tr)
        if pr["tier"] == TIER_QNX_TARGET:
            env = os.path.expanduser(target.get("build", {}).get("qnx_sdp_env", ""))
            if not env or not os.path.isfile(env):
                pr.update(tier=TIER_BLOCKED, reason="QNX SDP environment script not found (build.qnx_sdp_env): cannot cross-build")
        self.tier = pr["tier"]; self.binary_hashes, self.hash_match, self.measurements, self.cases_pass = {}, {}, [], []
        started = _utc()
        write_json(os.path.join(self.rd, "target", "probe.json"), pr)
        write_text(os.path.join(self.rd, "source", "git_status_short.txt"), (g["status"] or "") + "\n")
        self.log = EventLog(os.path.join(self.rd, "events", "events.jsonl"), self.run_id, self.tier)
        self.sc_events = []; self.pending_art = []
        _emit = self.log.emit
        def tracked(*a, **k): e = _emit(*a, **k); self.sc_events.append(e); return e
        self.log.emit = tracked
        self.log.emit("RUN_START", payload={"target": self.tname, "kind": kind, "seed": self.profile.get("seed"), "iterations": self.profile.get("iterations"), "command_line": self.command_line})
        self.log.emit("TARGET_PROBE", payload={k: pr.get(k) for k in ("tier", "reachable", "uname", "reason")})
        if self.tier == TIER_BLOCKED: self.log.emit("TARGET_BLOCKED", payload={"reason": pr["reason"]})
        replay = None
        if self.tier == TIER_REPLAY:
            sb = os.path.abspath(target["source_bundle"]); vr = ev.verify_report(sb)
            replay = {"source_bundle": os.path.basename(sb), "verify_status": vr["status"], "grade": vr.get("grade")}
            self.log.emit("NOTE", payload=dict(replay), component="replay:source")
        scen, tests = [], []
        for sid in self.profile["scenarios"]:
            sc = self.scenarios.get(sid)
            if sc is None: scen.append({"id": sid, "title": "?", "classification": "NOT RUN", "limits": [], "reason": "unknown scenario"}); continue
            if self.tier == TIER_BLOCKED: cl, why = "BLOCKED", pr["reason"]
            elif self.tier == TIER_REPLAY: cl, why = "NOT RUN", "replay re-reads an earlier bundle; nothing was executed"
            elif cls not in sc["variants"]: cl, why = "NOT RUN", "no %s variant defined for this scenario" % cls
            else: cl = None
            if cl:
                self.log.emit("SCENARIO_START", sid, payload={"title": sc["title"], "variant": cls, "skipped": cl}); self.log.emit("SCENARIO_END", sid, payload={"classification": cl})
                scen.append({"id": sid, "title": sc["title"], "classification": cl, "limits": [], "reason": why}); continue
            entry, tt = self._scenario(sc, cls, tr, target); scen.append(entry); tests += tt
        self.log.emit("RUN_END", payload={"scenarios": {c: sum(1 for s in scen if s["classification"] == c) for c in STATUSES}})
        self.log.close()
        qm = [m for m in self.measurements if m["measured_on"] == TIER_QNX_TARGET]
        lat = ("MEASURED on QNX target: see measurements[%s]" % ", ".join(m["name"] for m in qm)) if qm else \
              ("NOT MEASURED — %s" % ("run was %s" % self.tier if self.tier != TIER_HOST_MODEL else "host model run: no QNX target was involved"))
        sk = {TIER_HOST_MODEL: "HOST MODEL — simulation on the developer host; NOT QNX",
              TIER_QNX_TARGET: "QNX 8.0 TARGET — commands executed on a verified QNX target (uname: %s)" % pr.get("uname", ""),
              TIER_REPLAY: "REPLAY — nothing was executed; re-reads bundle %s (verify: %s)" % ((replay or {}).get("source_bundle"), (replay or {}).get("verify_status")),
              TIER_BLOCKED: "BLOCKED — nothing was executed: %s" % pr["reason"]}[self.tier]
        for t in tests: t.setdefault("reason", "")
        summ = {"schema_version": 2, "tool_version": __version__, "run_id": self.run_id, "tier": self.tier, "source_kind": sk, "synthetic": False,
                "started_utc": started, "finished_utc": _utc(), "command_line": self.command_line,
                "target": {"name": self.tname, "kind": kind, "probe": pr},
                "git": {"commit": g["commit"], "branch": g["branch"], "dirty_entries": len([l for l in (g["status"] or "").splitlines() if l.strip()])},
                "scenarios": scen, "tests": tests, "measurements": self.measurements,
                "latency": {"qnx_latency_jitter": lat, "safe_stop_to_ack": "NOT MEASURED — no shipped scenario measures it"},
                "totals": {"scenarios": {c: sum(1 for s in scen if s["classification"] == c) for c in STATUSES},
                           "tests": {c: sum(1 for t in tests if t["classification"] == c) for c in ("PASS", "FAIL")}},
                "binary_hashes": self.binary_hashes, "host_guest_hash_match": self.hash_match}
        if replay: summ["replay"] = replay
        write_json(os.path.join(self.rd, "summary.json"), summ)
        md = ["# PulseGuard RT evidence run %s" % self.run_id, "", "Tier: **%s**" % self.tier, "", sk, "", "| scenario | result | limits / reason |", "|---|---|---|"]
        for s in scen: md.append("| %s | %s | %s |" % (s["id"], s["classification"], ", ".join(s.get("limits", [])) or s.get("reason", "") or "-"))
        md += ["", "QNX latency/jitter: %s" % lat, "", "The raw files in logs/, raw/ and events/ are the evidence; this table is a summary. Re-check with `pulseguard.py verify`."]
        write_text(os.path.join(self.rd, "SUMMARY.md"), "\n".join(md) + "\n")
        ev.write_manifest(self.rd, self.run_id, self.tier)
        return self.rd, summ
