#!/bin/sh
# guest_virtual_plc_check.sh -- run ON THE QNX GUEST (plain /bin/sh): start the native Virtual PLC, run the C wire probe against it, stop it.
# EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  What the probe observes on the guest is recorded in the JSON together with uname; it shows
# protocol and fail-closed behaviour of a software PLC simulator, not a physical PLC and not real-time timing.
# Usage: ./guest_virtual_plc_check.sh [DIR]     DIR holds virtual_plc and t_vplc_wire_probe (default: current directory)
D="${1:-.}"
PORT="${PORT:-15020}"
HB=150
OUT="${OUT:-$D/vplc_guest_check.json}"
[ -x "$D/virtual_plc" ] && [ -x "$D/t_vplc_wire_probe" ] || { echo "guest_virtual_plc_check: virtual_plc and t_vplc_wire_probe must be executable in $D" >&2; exit 64; }
echo "uname: $(uname -a)"
HASHES="${HASHES:-$D/vplc_guest_hashes.txt}"
: > "$HASHES"
for f in virtual_plc t_vplc_wire_probe; do
  if command -v sha256sum >/dev/null 2>&1; then
    # hashes of the binaries exactly as they sit on the guest (compare with the build's SHA256SUMS.txt: check_vplc_guest_result.py does)
    ( cd "$D" && sha256sum "$f" ) | tee -a "$HASHES"
  elif command -v openssl >/dev/null 2>&1; then
    # QNX 8.0 guests may ship OpenSSL but not sha256sum; normalize its output to sha256sum format.
    H=$(openssl dgst -sha256 "$D/$f" | awk '{print $NF}')
    case "$H" in
      [0-9a-fA-F][0-9a-fA-F]*) [ "${#H}" -eq 64 ] || { echo "guest_virtual_plc_check: invalid SHA-256 output for $f" >&2; exit 65; } ;;
      *) echo "guest_virtual_plc_check: invalid SHA-256 output for $f" >&2; exit 65 ;;
    esac
    echo "$H  $f" | tee -a "$HASHES"
  else
    echo "guest_virtual_plc_check: no SHA-256 utility on this guest; the result will be UNBOUND to the build" >&2
    cksum "$D/$f"
  fi
done
"$D/virtual_plc" --port "$PORT" --hb-ms "$HB" >"$D/virtual_plc.out" 2>"$D/virtual_plc.err" &
SP=$!
sleep 1
"$D/t_vplc_wire_probe" --port "$PORT" --hb-ms "$HB" --json "$OUT"
RC=$?
kill -TERM "$SP" 2>/dev/null
wait "$SP" 2>/dev/null
echo "server stopped; result file: $OUT (probe exit $RC)"
exit "$RC"
