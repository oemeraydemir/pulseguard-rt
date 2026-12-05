#!/usr/bin/env bash
# build_qnx_all.sh — build ALL PulseGuard RT processes for QNX (both supported
# architectures) with the installed SDP 8.0 toolchain.
# ============================================================================
# Cross-compiles the five protective-path processes for the QNX x86_64 and
# aarch64le targets (the two self-confirmed qcc variants):
#
#     sensor_sim, rt_controller, safe_state_manager, telemetry_bridge,
#     virtual_cell
#
# Uses the compiler VARIANTS confirmed from the installed SDK (not assumed):
#     qcc -Vgcc_ntox86_64   (x86_64, default)
#     qcc -Vgcc_ntoaarch64le (aarch64le)
# Normal warning flags are -O2 -Wall -Wextra.  telemetry_bridge additionally
# links -lsocket (QNX requires it for getifaddrs/freeifaddrs/inet_ntoa).
#
# Usage:
#   ./build_qnx_all.sh                 # x86_64 + aarch64le into a fresh stamp dir
#   ARCHS="x86_64" ./build_qnx_all.sh  # only one architecture
#   STAMP=20261121T1845 ./build_qnx_all.sh   # reuse an explicit stamp
#
# Output:  build/qnx-cross/<arch>/<stamp>/<proc>   (unique stamp each run)
#           build/qnx-cross/<arch>/<stamp>/BUILD_LOG.txt
#
# Guarantees:
#   - Sources the SDP environment (QNX_BASE / QNX_HOST / QNX_TARGET).
#   - Creates and verifies a unique, clearly named output directory.
#   - Builds each translation unit and checks the compiler exit status.
#   - Verifies each binary is present and non-empty.
#   - (Best-effort) checks the ELF magic bytes are ELF64 (7f 45 4c 46 02).
#   - Exits non-zero if any binary is missing/empty or any build fails.
#
# NOTE: a successful compile/link establishes BUILD READINESS only.  It does
# NOT establish runtime behavior, timing, QNX guest execution, or safety.
# ============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_DIR="$ROOT/src"
BUILD_ROOT="$ROOT/build/qnx-cross"
# Pin the POSIX mkdir BEFORE sourcing the SDP environment. That script prepends
# QNX host tools to PATH, and its native mkdir.exe does not understand MSYS
# /c/... paths, so mkdir -p silently created nothing and the first log write
# failed on every freshly created stamp directory.
POSIX_MKDIR="$(command -v mkdir)"
POSIX_TEE="$(command -v tee)"   # the SDP also shadows tee with a native tool

# ---- process names (order is cosmetic) --------------------------------------
PROCS=(sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge)
# The guest lifecycle harness takes ALL target timestamps from the helper prt_rt_clock (CLOCK_MONOTONIC on the
# target).  If it is not built and deployed, every lifecycle observation has t_mono_ns=null.  It is therefore part of
# the build set (same flags, same output dir, same identity file); a missing helper makes the build INCOMPLETE.
ALL_BUILD=("${PROCS[@]}" prt_rt_clock)
# Process(es) that need -lsocket on QNX:
NEED_LSOCKET="telemetry_bridge virtual_cell"   # virtual_cell: optional -P vplc backend (plca_vplc.h) uses BSD sockets

ARCHS="${ARCHS:-x86_64 aarch64le}"
STAMP="${STAMP:-$(date +%Y%m%dT%H%M)}"

# ---- safety-manager feature defines (OWNER DECISION 2026-12-01) --------------
# Option A is enabled in the PRODUCTION build.  Written out long-hand because the concise ${VAR-default} form with a default
# that itself starts with "-D" is hard to read and easy to get wrong.  An EXPLICIT BUT EMPTY PRT_MANAGER_DEFS still means
# "build the conservative OFF configuration on purpose"; an UNSET variable means "the production default (ON)".
MGR_DEFS_DEFAULT="-DPRT_REASSERT_STOP_ON_REJECTED_RESET"
if [ "${PRT_MANAGER_DEFS+set}" = "set" ]; then MGR_DEFS="$PRT_MANAGER_DEFS"; else MGR_DEFS="$MGR_DEFS_DEFAULT"; fi
export MGR_DEFS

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

if command -v cygpath >/dev/null 2>&1; then
  export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"
else
  export PATH="${QNX_HOST}/usr/bin:$PATH"
fi

# ---- variant per architecture (confirmed from the SDK) ----------------------
declare -A VARIANT=(
  [x86_64]="-Vgcc_ntox86_64"
  [aarch64le]="-Vgcc_ntoaarch64le"
)

fmtSize() { stat -c%s "$1" 2>/dev/null || echo "?"; }

overall=0
for arch in $ARCHS; do
  if [ -z "${VARIANT[$arch]:-}" ]; then
    echo "error: unsupported architecture '$arch' (supported: x86_64 aarch64le)" >&2
    exit 1
  fi
  OUT="$BUILD_ROOT/$arch/$STAMP"
  LOG="$OUT/BUILD_LOG.txt"
  # On the Windows-mounted workspace a directory just made by mkdir is sometimes
  # not visible to the next native process yet. The qcc loop below already
  # retried this; the first log write needs the same treatment, otherwise the
  # script aborts before compiling anything on a freshly created stamp dir.
  log_ok=0
  for attempt in 1 2 3; do
    "$POSIX_MKDIR" -p "$OUT"
    if : > "$LOG" 2>/dev/null; then log_ok=1; break; fi
  done
  if [ "$log_ok" -ne 1 ]; then
    echo "error: could not create build log: $LOG" >&2
    exit 1
  fi
  echo "==== qnx/$arch -> $OUT ====" | "$POSIX_TEE" "$LOG"

  for p in "${ALL_BUILD[@]}"; do
    extra=()
    if [[ " $NEED_LSOCKET " == *" $p "* ]]; then extra=(-lsocket); fi
    # OWNER DECISION 2026-12-01: Option A (PRT_REASSERT_STOP_ON_REJECTED_RESET) is enabled in the PRODUCTION manager build.  The
    # default is therefore ON for the safety manager; set PRT_MANAGER_DEFS="" explicitly to produce the conservative OFF build
    # (the non-selecting configuration is still buildable and must stay working - it just is not what gets deployed).
    # Whatever is chosen is recorded in BUILD_IDENTITY.json AND embedded in the binary (safe_state_manager --build-id), so the
    # deployed artefact can be interrogated instead of the build log being trusted.
    if [ "$p" = "safe_state_manager" ]; then
      if [ -n "$MGR_DEFS" ]; then read -r -a defs <<< "$MGR_DEFS"; extra+=("${defs[@]}"); fi
    fi
    # Attempt the build. On a restricted filesystem a directory created moments
    # ago may not yet be visible to the native linker; retry once after
    # re-creating + verifying the dir (corrective, not timing-based).
    ok=0
    for attempt in 1 2; do
      if qcc -O2 -Wall -Wextra ${VARIANT[$arch]} "${extra[@]}" \
             -o "$OUT/$p" "$SRC_DIR/$p.c" >>"$LOG" 2>&1; then
        ok=1
        break
      fi
      echo "  (attempt $attempt failed for $p; re-checking dir)" | "$POSIX_TEE" -a "$LOG"
      "$POSIX_MKDIR" -p "$OUT"
      [ -d "$OUT" ] || { echo "error: output dir unavailable: $OUT" >&2; exit 1; }
    done
    if [ "$ok" -ne 1 ]; then
      echo "  FAIL $p" | "$POSIX_TEE" -a "$LOG"
      overall=1
    else
      echo "  OK   $p ($(fmtSize "$OUT/$p") bytes)" | "$POSIX_TEE" -a "$LOG"
    fi
    if [ ! -s "$OUT/$p" ]; then
      echo "  ERROR: $OUT/$p missing/empty" | "$POSIX_TEE" -a "$LOG"
      overall=1
    fi
  done

  # ELF64 magic check (best-effort; 7f 45 4c 46 02 = ELF64 little-endian)
  for p in "${ALL_BUILD[@]}"; do
    magic=$(od -An -tx1 -N5 "$OUT/$p" 2>/dev/null | tr -d ' ')
    if [ "$magic" = "7f454c4602" ]; then
      echo "  ELF64 ok $p" | "$POSIX_TEE" -a "$LOG"
    else
      echo "  WARN: $p not ELF64 (magic='$magic')" | "$POSIX_TEE" -a "$LOG"
    fi
  done

  # NOTE: `qcc --version` reports the SAME line for every -V variant (it describes the host toolchain, not the selected
  # target), so printing it as target identity was misleading.  The exact -V arguments are recorded, and PROBE_EMACH comes
  # from actually linking a trivial TU with those arguments and reading its ELF e_machine (62 = x86_64, 183 = AArch64).
  QCC_VER="$(qcc ${VARIANT[$arch]} --version 2>&1 | head -n 1 | tr '\t\r' '  ' | tr -d '"' | sed 's/\\/\\\\/g' || true)"
  PROBE_EMACH=""
  if printf 'int main(void){return 0;}' > "$OUT/.probe.c" 2>/dev/null \
     && qcc -O0 ${VARIANT[$arch]} -o "$OUT/.probe" "$OUT/.probe.c" >/dev/null 2>&1; then
    PROBE_EMACH="$(od -An -t u2 -j 18 -N 2 "$OUT/.probe" 2>/dev/null | tr -d ' \n')"
  fi
  rm -f "$OUT/.probe.c" "$OUT/.probe" 2>/dev/null || true

  # Build identity: hashes of EVERY source/header in SRC_DIR and of each produced binary, so a recorded build can
  # be matched against a source tree later.  A build is evidence for a source tree ONLY if these hashes match it.
  # This records identity; it does not prove the binaries were run or are correct.
  # GNU coreutils prefixes the WHOLE line with a backslash when the file name it is about to print contains a
  # backslash or a newline (it is signalling that the name is escaped).  pg_master.py launches this script with an
  # absolute Windows argv0 ("<home>\build_qnx_all.sh"), so "$0" IS such a name and `cut -d' ' -f1` returned
  # "\6d58...".  Emitted verbatim into "build_script_sha256" that produced the invalid JSON escape "\6", making
  # BUILD_IDENTITY.json unparseable for every consumer (found 2026-12-01 in build 20261201T1206; evidence preserved
  # in CIKAN/DEFECT_EVIDENCE_invalid_build_identity_20261201T1206.json).  A SHA-256 hex digest can never legitimately
  # start with a backslash, so stripping leading backslashes is lossless; anything that is not 64 hex digits is
  # reported as UNAVAILABLE rather than written as a fake hash.
  hash_of() {
    if command -v sha256sum >/dev/null 2>&1; then
      _h="$(sha256sum "$1" 2>/dev/null | cut -d' ' -f1 | tr -d '\\')"
      case "$_h" in
        *[!0-9a-f]*|"") echo "UNAVAILABLE" ;;
        *) [ ${#_h} -eq 64 ] && echo "$_h" || echo "UNAVAILABLE" ;;
      esac
    else
      echo "UNAVAILABLE"
    fi
  }
  ID="$OUT/BUILD_IDENTITY.json"
  {
    printf '{\n  "schema": "pulseguard.build_identity/1",\n  "arch": "%s",\n  "qcc_variant": "%s",\n  "stamp": "%s",\n' "$arch" "${VARIANT[$arch]}" "$STAMP"
    printf '  "git_commit": "%s",\n' "$(git -C "$SRC_DIR" rev-parse HEAD 2>/dev/null || echo UNAVAILABLE)"
    # Toolchain/build-parameter identity (recorded strings; NOT independently verified):
    printf '  "toolchain": {\n'
    # `qcc --version` emits a TAB, which produces an invalid JSON string (a control character) and made BUILD_IDENTITY.json
    # unparseable.  Collapse tabs/CR and escape backslashes so the identity file is valid JSON for every toolchain.
    printf '    "qcc_version_line": "%s",\n' "${QCC_VER:-UNAVAILABLE}"
    printf '    "qcc_variant_args": "%s",\n' "${VARIANT[$arch]}"
    printf '    "elftarget_probe_e_machine": "%s",\n' "${PROBE_EMACH:-UNAVAILABLE}"
    printf '    "QNX_HOST": "%s",\n    "QNX_TARGET": "%s",\n' "${QNX_HOST:-UNSET}" "${QNX_TARGET:-UNSET}"
    printf '    "compile_flags": "-O2 -Wall -Wextra %s",\n' "${VARIANT[$arch]}"
    printf '    "manager_extra_defs": "%s",\n' "$(printf '%s' "${MGR_DEFS}" | tr -d '"\\')"
    printf '    "build_host_uname": "%s",\n' "$(uname -a 2>/dev/null | tr -d '"\\' || echo UNAVAILABLE)"
    printf '    "build_script_sha256": "%s"\n  },\n' "$(hash_of "$0")"
    printf '  "sources": {'
    sep=""
    for f in "$SRC_DIR"/*.c "$SRC_DIR"/*.h; do
      [ -f "$f" ] || continue
      printf '%s\n    "%s": "%s"' "$sep" "$(basename "$f")" "$(hash_of "$f")"; sep=","
    done
    printf '\n  },\n  "binaries": {'
    sep=""
    for p in "${ALL_BUILD[@]}"; do
      [ -s "$OUT/$p" ] || continue
      printf '%s\n    "%s": "%s"' "$sep" "$p" "$(hash_of "$OUT/$p")"; sep=","
    done
    printf '\n  },\n  "all_processes_built": %s\n}\n' "$([ "$overall" -eq 0 ] && echo true || echo false)"
  } > "$ID"
  echo "  build identity: $ID" | "$POSIX_TEE" -a "$LOG"
done

if [ "$overall" -eq 0 ]; then
  echo "OK: all $ARCHS builds succeeded into $BUILD_ROOT/<arch>/$STAMP"
else
  echo "FAIL: one or more builds failed (see per-arch BUILD_LOG.txt)" >&2
  exit 1
fi
