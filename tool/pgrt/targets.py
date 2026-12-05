"""Targets: transports (ssh/scp to an authorised isolated QNX guest) and the honest probe that decides the run tier."""
import os, platform, shutil, subprocess
from .schema import (QNX_KINDS, TIER_HOST_MODEL, TIER_QNX_TARGET, TIER_REPLAY, TIER_BLOCKED)

class Transport:
    """Executes commands on, and copies files to/from, a target. `domain` names the clock domain of its events."""
    domain = "target"
    def run(self, cmd, timeout=60, cwd=None): raise NotImplementedError
    def put(self, local, remote): raise NotImplementedError
    def get(self, remote, local): raise NotImplementedError

class SshTransport(Transport):
    def __init__(self, target):
        c = target["connection"]; self.host, self.user = c["host"], c["user"]
        self.opts = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new"]
        for o in c.get("options", []): self.opts += ["-o", o]
        self.key = os.path.expanduser(c["key"]) if c.get("key") else None
        self.port = c.get("port")
    def _common(self, port_flag):
        a = list(self.opts)
        if self.key: a += ["-i", self.key]
        if self.port: a += [port_flag, str(self.port)]
        return a
    def _go(self, argv, timeout):
        try:
            p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
            return p.returncode, p.stdout, p.stderr
        except FileNotFoundError: return 255, "", "%s not found on this host" % argv[0]
        except subprocess.TimeoutExpired: return 124, "", "timeout after %ss" % timeout
    def run(self, cmd, timeout=60, cwd=None):
        full = ("cd %s && %s" % (cwd, cmd)) if cwd else cmd
        return self._go(["ssh"] + self._common("-p") + ["%s@%s" % (self.user, self.host), full], timeout)
    def put(self, local, remote):
        return self._go(["scp"] + self._common("-P") + [local, "%s@%s:%s" % (self.user, self.host, remote)], 120)[0]
    def get(self, remote, local):
        return self._go(["scp"] + self._common("-P") + ["%s@%s:%s" % (self.user, self.host, remote), local], 120)[0]

def probe(name, target, transport=None):
    """Decide what a run against `target` could honestly claim. Never relabels: Linux guest => BLOCKED, never QNX."""
    kind = target.get("kind")
    r = {"target": name, "kind": kind, "tier": TIER_BLOCKED, "reachable": False, "uname": "", "reason": "",
         "authorized_isolated": target.get("authorized_isolated")}
    if kind == "host-model":
        cc = target.get("build", {}).get("cc", "gcc")
        if not shutil.which(cc): r["reason"] = "no C compiler %r on PATH" % cc; return r
        if not shutil.which("bash"): r["reason"] = "bash not found on PATH (Git Bash or WSL on Windows)"; return r
        r.update(tier=TIER_HOST_MODEL, reachable=True, uname="%s %s (developer host)" % (platform.system(), platform.release()))
        return r
    if kind == "replay":
        sb = target.get("source_bundle", "")
        if sb and os.path.isdir(sb): r.update(tier=TIER_REPLAY, reachable=True, source_bundle=sb); return r
        r["reason"] = "replay source bundle not found: %r" % sb; return r
    if kind in QNX_KINDS:
        if target.get("authorized_isolated") is not True:
            r["reason"] = "target is not marked authorized_isolated=true; the tool does not connect"; return r
        if transport is None: transport = SshTransport(target)
        rc, out, err = transport.run("uname -s", timeout=20)
        if rc != 0: r["reason"] = "target unreachable or command failed (rc=%s): %s" % (rc, (err or "").strip()[:200]); return r
        r["reachable"] = True
        name_s = (out or "").strip()
        if name_s != "QNX": r["uname"] = name_s; r["reason"] = "target answered uname -s=%r: not QNX, never relabelled" % name_s; return r
        rc, out, err = transport.run("uname -a", timeout=20)
        r.update(tier=TIER_QNX_TARGET, uname=(out or "").strip() if rc == 0 else "QNX")
        return r
    r["reason"] = "unknown target kind %r" % (kind,); return r
