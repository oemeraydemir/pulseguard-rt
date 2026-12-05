#!/usr/bin/env bash
# build.sh — build the Codelab's three QNX processes with the installed SDP.
# ============================================================================
# Cross-compiles sensor_sim, rt_controller and safe_state_manager for the QNX
# x86_64 target using the qcc toolchain from the installed QNX SDP 8.0.
#
# Usage:
#   ./build.sh                 # default output: codelab/bin (sibling of scripts/)
#   OUT_DIR=/some/dir ./build.sh   # override the output location
#
# Guarantees:
#   - Creates and VERIFIES the output directory before invoking qcc.
#   - Builds each translation unit, checking the compiler exit status.
#   - Verifies that every expected binary exists and is NON-EMPTY.
#   - Prints the final binary paths and sizes.
#   - Exits non-zero if any binary is missing/empty — it never silently
#     reports success.
#
# Environment:
#   QNX_BASE  optional; path to the QNX SDP root (default: probes common paths).
#   QNX_HOST / QNX_TARGET  optional; if set they are used as-is.
#   OUT_DIR   optional; output directory (default: ROOT/bin, i.e. codelab/bin).
#
# Restricted-filesystem note:
#   Some host sandboxes make a newly created directory invisible to native
#   child processes (e.g. the QNX linker) within the same invocation, so the
#   very first write into a fresh directory can fail with "cannot open output
#   file ... No such file or directory".  The default output directory
#   `codelab/bin` is shipped pre-created so the default `./build.sh` runs
#   deterministically.  If you deploy to a fresh filesystem and still hit this
#   error, point OUT_DIR at an already-existing directory.
# ============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CODE_DIR="$ROOT/code"
OUT_DIR="${OUT_DIR:-$ROOT/bin}"

# ---- locate the QNX SDP -----------------------------------------------------
if [ -z "${QNX_BASE:-}" ]; then
  for c in "$HOME/qnx800" "$HOME/qnx800" \
           "/opt/qnx/qnx800" "/opt/qnx800"; do
    if [ -f "$c/qnxsdp-env.sh" ]; then QNX_BASE="$c"; break; fi
  done
fi
if [ -z "${QNX_BASE:-}" ]; then
  echo "error: could not locate QNX SDP. Set QNX_BASE to the SDP root." >&2
  exit 1
fi

# ---- set up the toolchain environment --------------------------------------
if [ -z "${QNX_HOST:-}" ] || [ -z "${QNX_TARGET:-}" ]; then
  # shellcheck disable=SC1090
  . "$QNX_BASE/qnxsdp-env.sh"
fi
export QNX_HOST QNX_TARGET QNX_CONFIGURATION QNX_CONFIGURATION_EXCLUSIVE

# Put qcc on PATH.  QNX_HOST is a Windows-form path; convert for the shell.
if command -v cygpath >/dev/null 2>&1; then
  export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"
else
  export PATH="${QNX_HOST}/usr/bin:$PATH"
fi

# ---- create and verify the output directory ---------------------------------
mkdir -p "$OUT_DIR"
if [ ! -d "$OUT_DIR" ]; then
  echo "error: output directory does not exist and could not be created: $OUT_DIR" >&2
  exit 1
fi

# ---- build -------------------------------------------------------------------
BINARIES=(sensor_sim rt_controller safe_state_manager)
for f in "${BINARIES[@]}"; do
  out="$OUT_DIR/$f"
  echo "== building $f -> $out =="
  # Attempt the build.  On a restricted filesystem the first attempt into a
  # brand-new directory can fail because that directory is not yet visible to
  # the native linker; retry once after re-creating + verifying the directory.
  # This is a corrective retry, not a timing-based workaround.
  ok=0
  for attempt in 1 2; do
    if qcc -O2 -Wall -o "$out" "$CODE_DIR/$f.c"; then
      ok=1
      break
    fi
    echo "  (attempt $attempt failed; re-checking output dir and retrying)" >&2
    mkdir -p "$OUT_DIR"
    [ -d "$OUT_DIR" ] || { echo "error: output dir unavailable: $OUT_DIR" >&2; exit 1; }
  done
  if [ "$ok" -ne 1 ]; then
    echo "error: failed to build $f" >&2
    exit 1
  fi
  if [ ! -s "$out" ]; then
    echo "error: expected binary missing or empty: $out" >&2
    exit 1
  fi
done

echo "OK: built ${#BINARIES[@]} ELF binaries for QNX x86_64:"
for f in "${BINARIES[@]}"; do
  printf "  %s  (%s bytes)\n" "$OUT_DIR/$f" "$(stat -c%s "$OUT_DIR/$f")"
done
