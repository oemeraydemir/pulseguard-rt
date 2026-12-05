#!/usr/bin/env bash
# build_virtual_plc_qnx.sh -- OPTIONAL qcc build of the native Virtual PLC (src/virtual_plc.c) and its wire probe (tool/t_vplc_wire_probe.c).
# EVIDENCE CLASS: build readiness only.  A successful compile/link says nothing about how it behaves on QNX.
#
# Deliberately separate from tool/build_qnx_all.sh: the Virtual PLC is a SIMULATOR add-on, not one of the five protective-path processes, so
# it is not in the S08 build set and cannot change the verdict of Components 3 or 6.
#
# Usage:  ./tool/build_virtual_plc_qnx.sh                      # x86_64 + aarch64le
#         ARCHS="x86_64" ./tool/build_virtual_plc_qnx.sh
# Output: build/qnx-cross-vplc/<arch>/<stamp>/{virtual_plc,t_vplc_wire_probe,BUILD_LOG.txt,SHA256SUMS.txt,BUILD_NOTE.txt}
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
POSIX_MKDIR="$(command -v mkdir)"
POSIX_TEE="$(command -v tee)"
ARCHS="${ARCHS:-x86_64 aarch64le}"
STAMP="${STAMP:-$(date +%Y%m%dT%H%M)}"
OUTROOT="$ROOT/build/qnx-cross-vplc"

if [ -z "${QNX_BASE:-}" ]; then
  for c in "$HOME/qnx800" "/opt/qnx/qnx800" "/opt/qnx800"; do
    if [ -f "$c/qnxsdp-env.sh" ]; then QNX_BASE="$c"; break; fi
  done
fi
if [ -z "${QNX_BASE:-}" ]; then
  echo "error: could not locate the QNX SDP. Set QNX_BASE to the SDP root (the folder holding qnxsdp-env.sh)." >&2
  exit 1
fi
if [ -z "${QNX_HOST:-}" ] || [ -z "${QNX_TARGET:-}" ]; then
  # shellcheck disable=SC1091
  . "$QNX_BASE/qnxsdp-env.sh"
fi
export QNX_HOST QNX_TARGET
if command -v cygpath >/dev/null 2>&1; then export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"; else export PATH="${QNX_HOST}/usr/bin:$PATH"; fi
if ! command -v qcc >/dev/null 2>&1; then echo "error: qcc not found after sourcing the SDP environment" >&2; exit 1; fi

declare -A VARIANT=([x86_64]="-Vgcc_ntox86_64" [aarch64le]="-Vgcc_ntoaarch64le")
overall=0
for arch in $ARCHS; do
  if [ -z "${VARIANT[$arch]:-}" ]; then echo "error: unsupported architecture '$arch' (supported: x86_64 aarch64le)" >&2; exit 1; fi
  OUT="$OUTROOT/$arch/$STAMP"
  "$POSIX_MKDIR" -p "$OUT"
  LOG="$OUT/BUILD_LOG.txt"
  : > "$LOG"
  echo "==== qnx/$arch -> $OUT ====" | "$POSIX_TEE" "$LOG"
  # -lsocket: on QNX the socket functions live in libsocket.  Strict flags on purpose: -Wall -Wextra -Werror -std=c99 -pedantic.
  for pair in "virtual_plc:src/virtual_plc.c" "t_vplc_wire_probe:tool/t_vplc_wire_probe.c"; do
    name="${pair%%:*}"; src="${pair#*:}"
    if qcc -std=c99 -pedantic -O2 -Wall -Wextra -Werror ${VARIANT[$arch]} -o "$OUT/$name" "$ROOT/$src" -lsocket >>"$LOG" 2>&1; then
      echo "  OK   $name ($(stat -c%s "$OUT/$name" 2>/dev/null || echo ?) bytes)" | "$POSIX_TEE" -a "$LOG"
    else
      echo "  FAIL $name (see $LOG)" | "$POSIX_TEE" -a "$LOG"; overall=1
    fi
    if [ ! -s "$OUT/$name" ]; then echo "  ERROR: $OUT/$name missing/empty" | "$POSIX_TEE" -a "$LOG"; overall=1; fi
    magic=$(od -An -tx1 -N5 "$OUT/$name" 2>/dev/null | tr -d ' ' || true)
    if [ "$magic" = "7f454c4602" ]; then echo "  ELF64 ok $name" | "$POSIX_TEE" -a "$LOG"; else echo "  WARN: $name is not ELF64 (magic='$magic')" | "$POSIX_TEE" -a "$LOG"; fi
  done
  ( cd "$OUT" && sha256sum virtual_plc t_vplc_wire_probe > SHA256SUMS.txt 2>/dev/null ) || echo "  WARN: sha256sum unavailable" | "$POSIX_TEE" -a "$LOG"
  {
    echo "Virtual PLC qcc build (arch $arch, stamp $STAMP)."
    echo "Established: the sources compile and link with qcc ${VARIANT[$arch]} under -std=c99 -pedantic -Wall -Wextra -Werror."
    echo "NOT established: that it runs on QNX, how it behaves there, timing, or anything physical."
    echo "Next: copy virtual_plc, t_vplc_wire_probe and tool/guest_virtual_plc_check.sh to the guest and run the script; then"
    echo "      python tool/check_vplc_guest_result.py <vplc_guest_check.json>"
  } > "$OUT/BUILD_NOTE.txt"
done
exit $overall
