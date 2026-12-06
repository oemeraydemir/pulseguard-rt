#!/usr/bin/env python3
"""Compile every C file of the Codelab with warnings on, against the POSIX emulation of the QNX headers.

HOST CHECK ONLY: this proves the Codelab sources are syntactically valid and warning-free against the QNX API
declarations emulated in tool/posix_qnx_shim. It is NOT a QNX build and NOT an execution; the real build uses qcc
(codelab/scripts/build.sh) on a machine with QNX SDP 8.0.

Usage: python tool/check_codelab_builds.py        (exit 0 = all files compile with 0 warnings)
"""
import glob, os, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHIM = os.path.join(ROOT, "tool", "posix_qnx_shim")


def find_cc():
    """Same resolution order as tool/pg_master.py: PATH first, then the portable MinGW the project ships
    against.  Without this the check reports BLOCKED on a Windows host where gcc is installed outside PATH."""
    for n in ("gcc", "cc", "clang"):
        p = shutil.which(n)
        if p:
            return p
    for c in (os.path.expanduser("~/AppData/Local/pulseguard_tools/mingw64/bin/gcc.exe"),
              "C:/msys64/mingw64/bin/gcc.exe", "C:/MinGW/bin/gcc.exe"):
        if os.path.isfile(c):
            return c
    return None


def main():
    cc = find_cc()
    if not cc:
        print("BLOCKED: no host C compiler"); return 2
    files = sorted(glob.glob(os.path.join(ROOT, "codelab", "**", "*.c"), recursive=True))
    if not files:
        print("FAIL: no codelab C files found"); return 1
    bad, tmp = 0, tempfile.mkdtemp(prefix="codelab_")
    for f in files:
        rel = os.path.relpath(f, ROOT).replace(os.sep, "/")
        cmd = [cc, "-O2", "-Wall", "-Wextra", "-Wno-type-limits", "-pthread", "-I" + SHIM,
               "-I" + os.path.dirname(f), "-I" + os.path.join(ROOT, "codelab", "code"),
               "-c", f, "-o", os.path.join(tmp, os.path.basename(f) + ".o")]
        p = subprocess.run(cmd, capture_output=True, text=True)
        out = (p.stdout + p.stderr).strip()
        ok = p.returncode == 0 and "warning" not in out
        bad += 0 if ok else 1
        print("%s  %s" % ("PASS" if ok else "FAIL", rel))
        if not ok:
            print("    " + out.replace("\n", "\n    ")[:600])
    print("CODELAB_HOST_COMPILE %s (%d files, %d failing) - host emulation, not a QNX build" % ("PASS" if not bad else "FAIL", len(files), bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
