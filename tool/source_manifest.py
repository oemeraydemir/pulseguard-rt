#!/usr/bin/env python3
"""Source manifest: bind evidence to the exact source tree it was produced from.

Why this exists
  An evidence run records a git commit when it can.  The development tree is often NOT a git
  checkout (the public repository is made by a copy step), so `git.commit` is empty and a reviewer
  cannot tell which sources a result belongs to.  This tool hashes every source file (path +
  SHA-256) and derives one tree hash from the sorted list.  The same tree hashes to the same value
  in the development tree and in the public repository, so a reviewer can verify the match.

What it covers (and does not)
  Covered   src/, tool/, config/, godot/ (scripts, scenes, project), codelab/, .github/, and the
            top-level README/LICENSE/CODELAB files - text sources only.
  Excluded  build output, binaries, evidence, CIKAN, caches, .git, .godot, files > 2 MB.
  The tree hash says "these sources"; it does not say the sources are correct.

Usage
  python tool/source_manifest.py                      print the tree hash of this repository
  python tool/source_manifest.py --write FILE         write the full manifest (JSON)
  python tool/source_manifest.py --verify FILE        compare this tree with a manifest; exit 1 on mismatch
  python tool/source_manifest.py --compare DIR_A DIR_B   compare two trees (e.g. dev tree vs public copy)
"""
import argparse, hashlib, json, os, subprocess, sys

SCHEMA = "pg-source-manifest-1"
INCLUDE_DIRS = ("src", "tool", "config", "godot", "codelab", ".github")
INCLUDE_TOP = ("README.md", "LICENSE", "CODELAB.md", "requirements-sim.txt", ".gitignore")
EXT = {".c", ".h", ".py", ".sh", ".gd", ".tscn", ".tres", ".godot", ".json", ".md", ".yml", ".yaml",
       ".txt", ".cfg", ".html", ".svg", ".shim", ".cmake", ".mk", ""}
SKIP_DIRS = {"__pycache__", ".git", ".godot", "node_modules", "host_shim_build"}
MAX_BYTES = 2 * 1024 * 1024


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _norm(path):
    """Hash text files with LF line endings so a CRLF working tree and an LF checkout agree."""
    with open(path, "rb") as f:
        data = f.read()
    if b"\0" in data[:4096]:
        return hashlib.sha256(data).hexdigest()
    return hashlib.sha256(data.replace(b"\r\n", b"\n")).hexdigest()


def collect(root):
    files = {}
    for top in INCLUDE_TOP:
        p = os.path.join(root, top)
        if os.path.isfile(p):
            files[top] = _norm(p)
    for d in INCLUDE_DIRS:
        base = os.path.join(root, d)
        for dp, dn, fn in os.walk(base):
            dn[:] = sorted(x for x in dn if x not in SKIP_DIRS)
            for name in sorted(fn):
                full = os.path.join(dp, name)
                rel = os.path.relpath(full, root).replace(os.sep, "/")
                if os.path.splitext(name)[1].lower() not in EXT:
                    continue
                if name.endswith((".exe", ".o", ".so", ".import", ".uid")):
                    continue
                try:
                    if os.path.getsize(full) > MAX_BYTES:
                        continue
                except OSError:
                    continue
                files[rel] = _norm(full)
    return files


def tree_hash(files):
    h = hashlib.sha256()
    for rel in sorted(files):
        h.update(("%s\0%s\n" % (rel, files[rel])).encode("utf-8"))
    return h.hexdigest()


def git_info(root):
    def g(*c):
        try:
            p = subprocess.run(["git"] + list(c), cwd=root, capture_output=True, text=True, timeout=30)
            return p.stdout.strip() if p.returncode == 0 else ""
        except (OSError, subprocess.SubprocessError):
            return ""
    return {"commit": g("rev-parse", "HEAD"), "branch": g("branch", "--show-current")}


def compute(root):
    files = collect(root)
    return {"schema": SCHEMA, "file_count": len(files), "tree_sha256": tree_hash(files), "files": files,
            "line_endings": "text files hashed with CRLF normalised to LF",
            "git": git_info(root)}


def identity(root):
    """Small record for embedding in an evidence summary (no per-file list)."""
    m = compute(root)
    return {"schema": SCHEMA, "tree_sha256": m["tree_sha256"], "file_count": m["file_count"], "git": m["git"]}


def diff(a, b):
    fa, fb = a["files"], b["files"]
    return {"only_in_a": sorted(set(fa) - set(fb)), "only_in_b": sorted(set(fb) - set(fa)),
            "changed": sorted(k for k in set(fa) & set(fb) if fa[k] != fb[k])}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument("--write")
    ap.add_argument("--verify")
    ap.add_argument("--compare", nargs=2, metavar=("DIR_A", "DIR_B"))
    a = ap.parse_args(argv)
    if a.compare:
        ma, mb = compute(a.compare[0]), compute(a.compare[1])
        d = diff(ma, mb)
        same = ma["tree_sha256"] == mb["tree_sha256"]
        print("A %s  files=%d  tree=%s" % (a.compare[0], ma["file_count"], ma["tree_sha256"]))
        print("B %s  files=%d  tree=%s" % (a.compare[1], mb["file_count"], mb["tree_sha256"]))
        print("SOURCE_TREES_MATCH" if same else "SOURCE_TREES_DIFFER %s" % json.dumps({k: v[:10] for k, v in d.items()}))
        return 0 if same else 1
    m = compute(a.root)
    if a.verify:
        with open(a.verify, encoding="utf-8") as f:
            want = json.load(f)
        d = diff(want, m)
        ok = want.get("tree_sha256") == m["tree_sha256"]
        print("recorded tree=%s\ncurrent  tree=%s" % (want.get("tree_sha256"), m["tree_sha256"]))
        print("SOURCE_BOUND" if ok else "SOURCE_MISMATCH %s" % json.dumps({k: v[:10] for k, v in d.items()}))
        return 0 if ok else 1
    if a.write:
        os.makedirs(os.path.dirname(os.path.abspath(a.write)), exist_ok=True)
        with open(a.write, "w", encoding="utf-8", newline="\n") as f:
            json.dump(m, f, indent=1, sort_keys=True)
            f.write("\n")
        print("wrote %s  files=%d  tree=%s" % (a.write, m["file_count"], m["tree_sha256"]))
        return 0
    print("tree_sha256=%s files=%d commit=%s" % (m["tree_sha256"], m["file_count"], m["git"]["commit"] or "(not a git checkout)"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
