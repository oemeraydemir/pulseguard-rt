#!/usr/bin/env python3
"""Deployment artifact selection for the five QNX processes — FAIL CLOSED.

Why this module exists
----------------------
`src/safe_state_manager` (and the other four names) can exist as a prebuilt QNX ELF inside the
*source* directory, because several legacy wrappers ran `qcc -o src/<proc> src/<proc>.c`.  Deploying
that file means deploying whatever was last built there — no stamp, no identity, no hash — which is
how a stale protective authority could reach the target.

This module never looks at `src/<proc>`.  It selects a build directory that is *provably* the build
of the current source tree:

  1. `build/qnx-cross/<arch>/<stamp>/BUILD_IDENTITY.json` must exist, parse, declare the right
     schema/arch, and set `all_processes_built: true`;
  2. every one of the five binaries must exist, be a 64-bit x86-64 ELF, and its SHA-256 must equal
     the hash recorded in the identity file;
  3. every `*.c` / `*.h` in `src/` must be listed in `identity["sources"]` with the hash the file has
     *now* — a build made from older sources, or a build that predates a new source file, fails here.

Only a directory that passes all three is selected.  If none passes, the command exits non-zero and
writes no manifest: deployment must fail, not fall back.

Scope: host-side artifact selection only.  It proves *which bytes would be deployed* and that they
match a recorded build of this tree.  It proves nothing about the target.
"""
import argparse
import glob
import hashlib
import json
import os
import re
import shutil
import sys

SCHEMA_IDENTITY = "pulseguard.build_identity/1"
SCHEMA_MANIFEST = "pulseguard.deploy_manifest/1"
PROCS = ["sensor_sim", "rt_controller", "safe_state_manager", "virtual_cell", "telemetry_bridge"]
E_MACHINE = {"x86_64": 62, "aarch64le": 183}

EXIT_OK = 0
EXIT_NO_VALID_BUILD = 2
EXIT_USAGE = 3


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def elf_e_machine(path):
    """e_machine of a 64-bit little-endian ELF, or None.  Raises OSError if unreadable."""
    with open(path, "rb") as f:
        head = f.read(20)
    if len(head) < 20 or head[:4] != b"\x7fELF" or head[4] != 2:
        return None
    return head[18] | (head[19] << 8)


def src_inputs(src_dir):
    """The build's input set: every *.c/*.h in src/.  Deliberately NOT 'every file': the prebuilt
    ELFs that legacy wrappers leave in src/ have no extension and must never enter the comparison."""
    if not os.path.isdir(src_dir):
        return {}
    return {n: sha256_file(os.path.join(src_dir, n))
            for n in sorted(os.listdir(src_dir)) if n.endswith((".c", ".h"))}


def verify_build(build_dir, src_dir, arch="x86_64"):
    """Return (ok, reasons, info).  `reasons` is a list of human-readable rejections."""
    reasons = []
    info = {"build_dir": build_dir, "arch": arch}
    ident_path = os.path.join(build_dir, "BUILD_IDENTITY.json")
    if not os.path.isfile(ident_path):
        return False, ["no BUILD_IDENTITY.json: the directory is not a recorded build"], info
    try:
        with open(ident_path, encoding="utf-8") as f:
            ident = json.load(f)
    except (OSError, ValueError) as e:
        return False, ["BUILD_IDENTITY.json unreadable or invalid JSON: %s" % e], info
    info["identity_path"] = ident_path
    info["identity_sha256"] = sha256_file(ident_path)
    info["stamp"] = ident.get("stamp")
    if ident.get("schema") != SCHEMA_IDENTITY:
        reasons.append("identity schema is %r, expected %r" % (ident.get("schema"), SCHEMA_IDENTITY))
    if ident.get("arch") != arch:
        reasons.append("identity arch is %r, expected %r" % (ident.get("arch"), arch))
    if ident.get("all_processes_built") is not True:
        reasons.append("identity does not declare all_processes_built=true (incomplete build)")

    bins = ident.get("binaries") or {}
    files = {}
    for p in PROCS:
        path = os.path.join(build_dir, p)
        if not os.path.isfile(path) or os.path.getsize(path) == 0:
            reasons.append("binary %s missing or empty in the build dir" % p)
            continue
        em = elf_e_machine(path)
        if em != E_MACHINE.get(arch):
            reasons.append("binary %s is not a %s ELF (e_machine=%r)" % (p, arch, em))
            continue
        digest = sha256_file(path)
        if bins.get(p) != digest:
            reasons.append("binary %s hash %s does not match BUILD_IDENTITY (%s)" % (p, digest[:12], str(bins.get(p))[:12]))
            continue
        files[p] = {"path": path, "sha256": digest, "bytes": os.path.getsize(path), "e_machine": em,
                    "identity_match": True}

    # Source identity: the build must have been made from exactly the sources that exist now.
    declared = ident.get("sources") or {}
    current = src_inputs(src_dir)
    missing = sorted(set(current) - set(declared))
    extra = sorted(set(declared) - set(current))
    if missing:
        reasons.append("source file(s) not covered by this build: %s (build predates them)" % ", ".join(missing))
    if extra:
        reasons.append("identity lists source file(s) that no longer exist: %s" % ", ".join(extra))
    drift = sorted(n for n in set(current) & set(declared) if current[n] != declared[n])
    if drift:
        reasons.append("source drift since this build: %s" % ", ".join(drift))
    info["sources_checked"] = len(current)
    info["sources_match"] = not (missing or extra or drift)
    info["binaries"] = files
    return (not reasons), reasons, info


def _stamp_key(build_dir):
    """Newest first by stamp when it looks like `YYYYMMDDTHHMM`, otherwise by mtime.  Never
    lexicographic over mixed names: 'LIVE_FIX_20261128' sorts after every '2026...' stamp, and a
    `ls -1dt` tie-break on mtime alone picks whichever directory was touched last."""
    stamp = os.path.basename(build_dir)
    if re.match(r"^\d{8}T\d{4,6}", stamp):
        return (1, stamp)
    return (0, "")


def candidates(root, arch):
    base = os.path.join(root, "build", "qnx-cross", arch)
    dirs = [d for d in glob.glob(os.path.join(base, "*")) if os.path.isdir(d)]
    # primary key: timestamp-looking stamp (descending); secondary: mtime (descending)
    dirs.sort(key=lambda d: (_stamp_key(d), os.path.getmtime(d)), reverse=True)
    return dirs


def select(root, arch="x86_64", build_dir=None):
    """Select a verified build dir.  Returns a dict; `ok` False means deployment must stop."""
    src_dir = os.path.join(root, "src")
    rejected = []
    if build_dir:
        ok, reasons, info = verify_build(build_dir, src_dir, arch)
        info["selection_rule"] = "explicit --build-dir, verified"
        if not ok:
            rejected.append({"build_dir": build_dir, "reasons": reasons})
            return {"ok": False, "arch": arch, "selected": None, "rejected": rejected}
        info["ok"] = True
        return {"ok": True, "arch": arch, "selected": info, "rejected": rejected}

    dirs = candidates(root, arch)
    for i, d in enumerate(dirs):
        ok, reasons, info = verify_build(d, src_dir, arch)
        if ok:
            info["selection_rule"] = ("newest build under build/qnx-cross/%s whose BUILD_IDENTITY.json "
                                      "matches the current src/ tree and whose binaries hash-verify" % arch)
            info["candidates_total"] = len(dirs)
            info["candidates_examined"] = i + 1
            info["candidates_not_examined"] = len(dirs) - i - 1
            return {"ok": True, "arch": arch, "selected": info, "rejected": rejected}
        rejected.append({"build_dir": d, "reasons": reasons})
    return {"ok": False, "arch": arch, "selected": None, "rejected": rejected}


def stale_src_artifact(root):
    """Recorded for the manifest: the legacy in-tree ELF, and the fact that it was NOT used."""
    path = os.path.join(root, "src", "safe_state_manager")
    if not os.path.isfile(path):
        return {"path": "src/safe_state_manager", "present": False, "used": False}
    return {"path": "src/safe_state_manager", "present": True, "used": False,
            "sha256": sha256_file(path), "note": "prebuilt ELF in the source tree; never a deploy candidate"}


def build_manifest(root, result, staging_dir=None):
    sel = result["selected"]
    m = {
        "schema": SCHEMA_MANIFEST,
        "created_utc": __import__("datetime").datetime.now(__import__("datetime").timezone.utc)
                       .isoformat(timespec="seconds"),
        "root": os.path.abspath(root),
        "arch": result["arch"],
        "selection_rule": sel["selection_rule"],
        "build_dir": os.path.abspath(sel["build_dir"]),
        "stamp": sel.get("stamp"),
        "identity_path": os.path.abspath(sel["identity_path"]),
        "identity_sha256": sel["identity_sha256"],
        "sources_verified": {"count": sel["sources_checked"], "all_match": sel["sources_match"]},
        "binaries": {p: {"path": os.path.abspath(b["path"]), "sha256": b["sha256"], "bytes": b["bytes"],
                         "e_machine": b["e_machine"], "identity_match": b["identity_match"]}
                     for p, b in sel["binaries"].items()},
        "stale_src_artifact": stale_src_artifact(root),
        "candidates_rejected": result["rejected"],
        "scope": "host-side artifact selection only; says nothing about the target",
    }
    if staging_dir:
        m["staging_dir"] = os.path.abspath(staging_dir)
    return m


def stage(root, result, staging_dir):
    """Copy the verified binaries into a staging dir and re-hash the copies.  A copy that does not
    hash-match the manifest aborts — staging must not be able to launder a different file."""
    os.makedirs(staging_dir, exist_ok=True)
    manifest = build_manifest(root, result, staging_dir)
    for p, b in manifest["binaries"].items():
        dst = os.path.join(staging_dir, p)
        shutil.copy2(b["path"], dst)
        got = sha256_file(dst)
        if got != b["sha256"]:
            raise SystemExit("staged copy of %s does not hash-match the build identity (%s != %s)"
                             % (p, got[:12], b["sha256"][:12]))
        manifest["binaries"][p]["staged_path"] = os.path.abspath(dst)
        manifest["binaries"][p]["staged_sha256"] = got
    mpath = os.path.join(staging_dir, "DEPLOY_MANIFEST.json")
    with open(mpath, "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=1)
    return manifest, mpath


def _print_rejections(result):
    print("NO VALID BUILD — deployment must stop (no fallback to src/):", file=sys.stderr)
    if not result["rejected"]:
        print("  no build directories found under build/qnx-cross/%s/" % result["arch"], file=sys.stderr)
    for r in result["rejected"]:
        print("  - %s" % r["build_dir"], file=sys.stderr)
        for reason in r["reasons"]:
            print("      %s" % reason, file=sys.stderr)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Select the verified QNX deploy artifact set (fail closed).")
    ap.add_argument("action", choices=["select"], help="select: verify and report the build to deploy")
    ap.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "..")))
    ap.add_argument("--arch", default="x86_64", choices=sorted(E_MACHINE))
    ap.add_argument("--build-dir", default=None, help="explicit build dir; still fully verified")
    ap.add_argument("--manifest", default=None, help="write the deploy manifest JSON here")
    ap.add_argument("--stage", default=None, help="copy the verified binaries here and re-hash them")
    ap.add_argument("--print-path", action="store_true", help="print only the selected build dir")
    a = ap.parse_args(argv)

    result = select(a.root, a.arch, a.build_dir)
    if not result["ok"]:
        _print_rejections(result)
        return EXIT_NO_VALID_BUILD
    sel = result["selected"]
    manifest = None
    if a.stage:
        manifest, mpath = stage(a.root, result, a.stage)
        print("staged -> %s (manifest %s)" % (a.stage, mpath))
    if a.manifest:
        if manifest is None:
            manifest = build_manifest(a.root, result)
        with open(a.manifest, "w", encoding="utf-8") as f:
            json.dump(manifest, f, indent=1)
    if a.print_path:
        print(os.path.abspath(sel["build_dir"]))
    else:
        print("selected build: %s (stamp %s)" % (sel["build_dir"], sel.get("stamp")))
        print("identity: %s  sha256=%s" % (sel["identity_path"], sel["identity_sha256"][:16]))
        print("sources verified: %d (all match: %s)" % (sel["sources_checked"], sel["sources_match"]))
        for p, b in sel["binaries"].items():
            print("  %-20s %s  %6d B  e_machine=%d" % (p, b["sha256"][:16], b["bytes"], b["e_machine"]))
        if result["rejected"]:
            print("rejected older/incompatible builds: %d" % len(result["rejected"]))
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main())
