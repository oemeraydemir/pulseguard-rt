"""Compare a recorded BUILD_IDENTITY.json (written by tool/build_qnx_all.sh) with a source tree and binaries.

A cross-build is evidence for a source tree ONLY if its recorded source hashes match that tree.  This module is
read-only: it never modifies the identity file, the sources, the binaries or any historical evidence.  It reports:
  source files changed / missing / added since the build, whether every recorded binary still hashes the same, and
  which identity fields are UNAVAILABLE/UNSET (toolchain strings are recorded text, not independently verified).
It says nothing about whether the binaries ran or are correct.
"""
import hashlib, json, os


def _sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def check_build_identity(identity_path, src_dir, bin_dir=None):
    with open(identity_path, "r", encoding="utf-8") as f:
        ident = json.load(f)
    if not isinstance(ident, dict) or ident.get("schema") != "pulseguard.build_identity/1":
        raise ValueError("not a pulseguard.build_identity/1 file")
    rec = ident.get("sources") or {}
    now = {n: _sha(os.path.join(src_dir, n)) for n in sorted(os.listdir(src_dir))
           if n.endswith((".c", ".h")) and os.path.isfile(os.path.join(src_dir, n))}
    changed = sorted(n for n in rec if n in now and rec[n] != now[n] and rec[n] != "UNAVAILABLE")
    missing = sorted(n for n in rec if n not in now)
    added = sorted(n for n in now if n not in rec)
    unverifiable = sorted(n for n in rec if rec[n] == "UNAVAILABLE")
    bins = {}
    bdir = bin_dir or os.path.dirname(os.path.abspath(identity_path))
    for n, h in (ident.get("binaries") or {}).items():
        p = os.path.join(bdir, n)
        bins[n] = "MISSING" if not os.path.isfile(p) else ("MATCH" if _sha(p) == h else "DIFFERENT")
    tc = ident.get("toolchain") or {}
    unset = sorted(k for k, v in tc.items() if v in ("", "UNSET", "UNAVAILABLE"))
    source_match = not (changed or missing or added or unverifiable)
    return {"arch": ident.get("arch"), "stamp": ident.get("stamp"), "git_commit": ident.get("git_commit"),
            "all_processes_built": ident.get("all_processes_built"),
            "source_identity": "MATCH" if source_match else "MISMATCH",
            "changed": changed, "missing": missing, "added": added, "unverifiable": unverifiable,
            "binaries": bins, "toolchain_fields_unset": unset,
            "meaning": "the SOURCE hashes recorded at build time equal this tree's current sources" if source_match else
                       "the recorded build is NOT evidence for this source tree",
            "binary_to_source_proof": "NOT_ESTABLISHED",
            "not_established": "that any particular binary was built from these sources (binary hashes are recorded, not re-derived), "
                               "that the build succeeded, that the binaries were run, are correct, or are safe; toolchain strings are unverified text"}
