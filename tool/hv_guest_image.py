#!/usr/bin/env python3
"""hv_guest_image.py - build a REAL QNX guest boot image (IFS) for a Hypervisor guest, from the project's own cross-build.

WHY THIS EXISTS.  Component 14's build stage needs a guest image per enabled VM (`vm.guest_image_build`, or a hash-pinned
`vm.guest_image_ref`).  Producing the guest IFS does not need qvm at all - it needs `mkifs` plus a `startup` and a
`procnto`.  So the image is built and hash-pinned here, and only the boot remains blocked.

WHAT THIS IS NOT.  Building an IFS is not booting a guest, is not isolation, is not timing evidence and is not a Hypervisor
test.  A built image only proves that the guest filesystem described below can be assembled from the SDP and the project's
own binaries.  `qvm` remains the only authority on whether a guest starts.

The recipe is expressed HERE, in code, precisely so that it is reviewable and reproducible instead of living in a shell
history.  Provenance for every element:
  * `[image=0x1400000]`, `[virtual=x86_64,multiboot]` and the `boot { }` stanza shape follow the VENDOR GUEST BSP that ships
    with QNX Hypervisor 8.0.5: $QNX_BASE/bsp/BSP_hyp-guest-x86_*/images/guest-1/qnx800-guest-1.build, whose parameters come
    from images/common-definitions.m4.
  * `startup-x86 -H -D8250..115200` is that BSP's `__STARTUP_OPTS__`, verbatim.  **-H matters**: it puts startup into
    Hypervisor GUEST mode.  This file previously used the string from
    mkqnximage/qvm/snippets/definitions.type_qvm (`startup-x86 -D8250..115200 -zz`), which is the startup line of the
    HYPERVISOR HOST image - the image that RUNS qvm - not of a guest.  Building a guest with the host's options produced a
    bootable-looking IFS that would not have come up as a guest.  `-zz` (no auto-reboot on fault) is a host-image property
    and is deliberately gone.
  * the binaries placed in /proc/boot are the five processes this project cross-compiles (component 3) plus the RT clock
    helper, i.e. exactly the set the guest is specified to run - nothing else is added.

Usage:
  python tool/hv_guest_image.py --name vm1_safety            # build to build/guest_images/<name>/ifs.bin
  python tool/hv_guest_image.py --name vm1_safety --json     # same, machine-readable result
  python tool/hv_guest_image.py --check                      # report whether this host can build a guest image at all
Exit: 0 built+verified, 1 build failed, 2 prerequisites missing (nothing attempted).
"""
import argparse, hashlib, json, os, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)

# One entry per guest.  A guest's process set is NOT a build option: it is what that guest IS.  The observer carries
# telemetry and lifecycle evidence out (read-only, forward only) and must NOT contain the protective core - putting
# safe_state_manager or virtual_cell in the observer VM would hand a non-authoritative guest the safety logic.
RECIPES = {
    "vm1_safety": {
        "procs": ["sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge"],
        "clock_helper": "prt_rt_clock",
        "role": "safety",
    },
    "vm2_observer": {
        # producer side of the read-only observation channel; no safety logic, no actuator authority
        "procs": ["telemetry_bridge"],
        "clock_helper": "prt_rt_clock",
        "role": "observer",
    },
}
SAFETY_VM = "vm1_safety"
# Compatibility aliases: several suites and callers refer to the safety recipe by these names.
PROCS = RECIPES[SAFETY_VM]["procs"]
CLOCK_HELPER = RECIPES[SAFETY_VM]["clock_helper"]
SCHEMA = "pulseguard.hv_guest_image/1"


def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


# ------------------------------------------------------------------ prerequisites
def _winpath(p):
    """mkifs on Windows wants native paths; a mixed-separator value makes its own lookups fail (same class of bug that
    used to break qcc's target config)."""
    return p.replace("/", "\\") if os.name == "nt" else p


def find_sdp(env=None):
    env = env if env is not None else os.environ
    for k in ("QNX_TARGET", "QNX_HOST"):
        v = env.get(k)
        if v and os.path.isdir(v):
            return os.path.abspath(os.path.join(v, "..", ".."))
    home = os.path.expanduser("~/qnx800")
    return home if os.path.isdir(home) else None


def detect(sdp=None):
    """Everything the build needs, or an exact list of what is missing.  No path is guessed."""
    sdp = find_sdp() if sdp is None else sdp
    miss, got = [], {}
    if not sdp or not os.path.isdir(sdp):
        return {"ok": False, "missing": ["QNX SDP (QNX_TARGET/QNX_HOST unset and ~/qnx800 absent)"], "found": got}
    hostbin = os.path.join(sdp, "host", "win64", "x86_64", "usr", "bin") if os.name == "nt" \
        else os.path.join(sdp, "host", "linux", "x86_64", "usr", "bin")
    got["sdp"], got["hostbin"] = sdp, hostbin if os.path.isdir(hostbin) else None
    if not got["hostbin"]:
        miss.append("host tool directory %s" % hostbin)
    for tool in ("mkifs", "qcc"):
        p = os.path.join(hostbin, tool + (".exe" if os.name == "nt" else ""))
        if os.path.isfile(p):
            got[tool] = p
        else:
            miss.append("%s in %s" % (tool, hostbin))
    tgt = os.path.join(sdp, "target", "qnx", "x86_64")
    got["target"] = tgt if os.path.isdir(tgt) else None
    for rel, what in (("boot/sys/startup-x86", "startup-x86 (the x86_64 boot image startup)"),
                      ("boot/sys/procnto-smp-instr", "procnto-smp-instr (the SMP microkernel)"),
                      ("usr/lib/ldqnx-64.so.2", "ldqnx-64.so.2 (the guest's dynamic loader)")):
        p = os.path.join(tgt, *rel.split("/"))
        if os.path.isfile(p):
            got[rel] = p
        else:
            miss.append("%s in the SDP target tree" % what)
    return {"ok": not miss, "missing": miss, "found": got}


# ------------------------------------------------------------------ build-file generation
def build_file_text(binaries, image_paddr="0x1400000"):
    """Render the mkifs build file.  `binaries` maps destination name -> absolute host path.

    The `-H` startup flag is not decoration: it is what selects Hypervisor guest mode.  See the module docstring.
    `image_paddr` follows the vendor guest BSP's __BOOT_ADDR__ (0x1400000); the qvm guest config's `load` directive is what
    ultimately decides where the image is placed, so this must stay consistent with it.
    """
    lines = [
        "# Generated by tool/hv_guest_image.py - do not edit; the recipe lives in that file.",
        "[image=%s]" % image_paddr,
        "[virtual=x86_64,multiboot] boot = {",
        "    startup-x86 -H -D8250..115200",
        "    PATH=/proc/boot:/bin:/usr/bin LD_LIBRARY_PATH=/proc/boot:/lib:/usr/lib",
        "    [+keeplinked uid=0 gid=0 perms=0700] LDQNX=/proc/boot/ldqnx-64.so.2 procnto-smp-instr",
        "}",
        "[+script] startup-script = {",
        '  echo "PULSEGUARD_GUEST_BOOT_MARKER"',
        "}",
    ]
    for name, path in binaries.items():
        lines.append("[perms=0755 uid=0 gid=0] %s=%s" % (name, _winpath(path)))
    return "\n".join(lines) + "\n"


def find_build(arch="x86_64"):
    """The identity-verified cross-build directory (reuses pg_master's selection so both agree on which build is current)."""
    try:
        sys.path.insert(0, HERE)
        import pg_master
        d = pg_master._deploy_build(arch)
    except Exception:                                            # noqa: BLE001 - import must never break the CLI
        d = ""
    if d and os.path.isdir(d):
        return d
    base = os.path.join(REPO, "build", "qnx-cross", arch)
    if os.path.isdir(base):
        for n in sorted(os.listdir(base), reverse=True):
            if os.path.isfile(os.path.join(base, n, "sensor_sim")):
                return os.path.join(base, n)
    return ""


def build(name, outdir=None, build_dir=None, verbose=False):
    # `--name` selects a RECIPE, not just an output directory.  Until 2026-12-03 it selected only the directory, so
    # `--name vm2_observer` wrote the SAFETY image (byte-identical to vm1, sha 869bb2a7) under the observer's name.
    # An unknown name is refused rather than silently reusing vm1's process set.
    rec = RECIPES.get(name)
    if rec is None:
        return {"schema": SCHEMA, "status": "REFUSED", "name": name,
                "missing": ["no recipe is defined for %r; known guests: %s" % (name, ", ".join(sorted(RECIPES)))],
                "meaning": "nothing was attempted: a guest's process set is part of its definition, not a build flag. "
                           "Define the recipe in RECIPES first.",
                "known_guests": sorted(RECIPES)}
    procs, clock_helper = rec["procs"], rec["clock_helper"]
    d = detect()
    if not d["ok"]:
        return {"schema": SCHEMA, "status": "BLOCKED", "name": name, "missing": d["missing"],
                "meaning": "nothing was attempted: the prerequisites above are absent"}
    bdir = build_dir or find_build()
    if not bdir:
        return {"schema": SCHEMA, "status": "BLOCKED", "name": name,
                "missing": ["no identity-verified cross-build (run tool/build_qnx_all.sh)"],
                "meaning": "nothing was attempted: there are no guest binaries to place in the image"}
    missing_bin = [p for p in procs + [clock_helper] if not os.path.isfile(os.path.join(bdir, p))]
    if missing_bin:
        return {"schema": SCHEMA, "status": "BLOCKED", "name": name, "build_dir": bdir,
                "missing": ["binaries absent from the build: " + ", ".join(missing_bin)],
                "meaning": "the guest image would be incomplete, so it is not built"}
    binaries = {p: os.path.join(bdir, p) for p in procs + [clock_helper]}
    binaries["ldqnx-64.so.2"] = d["found"]["usr/lib/ldqnx-64.so.2"]
    outdir = outdir or os.path.join(REPO, "build", "guest_images", name)
    os.makedirs(outdir, exist_ok=True)
    bf = os.path.join(outdir, "guest.build")
    with open(bf, "w", encoding="utf-8", newline="\n") as f:
        f.write(build_file_text(binaries))
    out = os.path.join(outdir, "ifs.bin")
    if os.path.exists(out):
        os.remove(out)                       # never let a stale image be mistaken for this build's output
    env = dict(os.environ)
    # QNX_HOST is the <arch> directory (THREE levels up from usr/bin/qcc), NOT the bin directory: qcc derives its
    # target config as $QNX_HOST/usr/etc/qcc, and pointing it at .../usr/bin makes it look for .../usr/bin/etc/qcc and
    # fail with "no targets defined in ...".  Same defect qnx_env() documents in pg_master.
    archdir = os.path.dirname(os.path.dirname(d["found"]["hostbin"]))
    base = os.path.abspath(d["found"]["sdp"])
    env["QNX_BASE"] = _winpath(base)
    env["QNX_HOST"] = _winpath(archdir)
    env["QNX_TARGET"] = _winpath(os.path.join(base, "target", "qnx"))
    env["QNX_CONFIGURATION"] = _winpath(os.path.expanduser("~/.qnx"))
    # mkifs links the startup ELF with qcc, so the tool directory must be on PATH; APPENDED so a PATH-provided
    # compiler cannot be shadowed by the SDP one.
    env["PATH"] = env.get("PATH", "") + os.pathsep + d["found"]["hostbin"]
    # -nn sets every file's modification time to 0.  Without it mkifs stamps inline files with the generation time and two
    # identical builds produce different bytes (verified: same size and structure, different SHA-256), which would make the
    # image impossible to hash-pin in `vm.guest_image_sha256` and turn every rebuild into a false "stale artifact" alarm.
    cmd = [d["found"]["mkifs"], "-nn", "-v", _winpath(bf), _winpath(out)]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=600, env=env)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"schema": SCHEMA, "status": "FAIL", "name": name, "reason": "mkifs did not complete: %r" % (e,)}
    tail = (r.stdout + r.stderr).strip().splitlines()[-6:]
    if r.returncode != 0 or not os.path.isfile(out) or os.path.getsize(out) == 0:
        return {"schema": SCHEMA, "status": "FAIL", "name": name, "reason": "mkifs exit %d" % r.returncode, "tail": tail}
    return {"schema": SCHEMA, "status": "PASS", "name": name, "image": out, "bytes": os.path.getsize(out),
            "sha256": sha256_file(out), "build_dir": bdir, "build_file": bf,
            "objects": sorted(binaries), "mkifs": d["found"]["mkifs"], "sdp": d["found"]["sdp"],
            "tail": tail,
            "meaning": "guest IFS built and hashed; NOT booted, NOT isolated, NOT a Hypervisor result (qvm is not installed)"}


def emit_recipe(name, outdir=None):
    """The `guest_image_build` object for hypervisor_deployment.json: {command:[...], output:path}.

    This is a BUILD RECIPE, not a safety-relevant fact: it is fully determined by this repository and the SDP (which compiler,
    which kernel, which binaries).  It is therefore supplied here rather than asked of the owner, unlike the allocation,
    licence, BSP and transport values - those describe a target that does not exist yet.
    """
    out = outdir or os.path.join(REPO, "build", "guest_images", name)
    rel = os.path.relpath(os.path.join(out, "ifs.bin"), REPO).replace(os.sep, "/")
    # "python", not sys.executable: the model is committed and must stay portable across machines (RUN_ALL.md and the
    # project's other documented commands all use `python`).  An absolute interpreter path would pin the recipe to this host.
    cmd = ["python", "tool/hv_guest_image.py", "--name", name]
    if outdir:
        cmd += ["--outdir", os.path.relpath(outdir, REPO).replace(os.sep, "/")]
    return {"command": cmd, "output": rel}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--name", default="vm1_safety"); ap.add_argument("--outdir"); ap.add_argument("--build-dir")
    ap.add_argument("--json", action="store_true"); ap.add_argument("--check", action="store_true"); ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--emit-recipe", action="store_true", help="print the guest_image_build object for the model instead of building")
    a = ap.parse_args(argv)
    if a.emit_recipe:
        print(json.dumps(emit_recipe(a.name, a.outdir), indent=1))
        return 0
    if a.check:
        d = detect()
        print(json.dumps({"ok": d["ok"], "missing": d["missing"], "found": d["found"]}, indent=1))
        return 0 if d["ok"] else 2
    r = build(a.name, a.outdir, a.build_dir, a.verbose)
    print(json.dumps(r, indent=1) if a.json else "%-7s %s %s" % (r["status"], r.get("image") or r.get("reason") or "", r.get("sha256", "")[:16]))
    return 0 if r["status"] == "PASS" else (1 if r["status"] == "FAIL" else 2)


if __name__ == "__main__":
    sys.exit(main())
