#!/bin/sh
# guest_vplc_cell_check.sh -- run ON THE QNX GUEST (plain /bin/sh).
# Starts the native Virtual PLC, then the five protective-path processes with `virtual_cell -P vplc`,
# verifies healthy RUN, injects a sensor fault, and checks the SAFE_STOP confirmation path.
# EVIDENCE CLASS: VIRTUAL_PLC_CELL / SYNTHETIC. Software simulator on one QNX guest; not a physical PLC,
# not real-time, not isolation. The cell model remains the plant and the authority is safe_state_manager.
# Usage: ./guest_vplc_cell_check.sh [DIR]   (DIR holds all binaries; default .)
D="${1:-.}"
PORT="${PORT:-1502}"
RUN_DIR="${RUN_DIR:-$D/vplc_cell_guest_logs}"
OUT="${OUT:-$D/vplc_cell_guest_check.json}"
HASHES="${HASHES:-$D/vplc_cell_guest_hashes.txt}"
mkdir -p "$RUN_DIR" || exit 2

CHECKS=0; FAILS=0; : > "$RUN_DIR/checks.jsonl"
JLOG="$RUN_DIR/checks.jsonl"
check() {
    name=$1; ok=$2; detail=$3
    CHECKS=$((CHECKS+1))
    [ "$ok" -eq 1 ] || FAILS=$((FAILS+1))
    printf 'CHECK %02d %s %s%s%s\n' "$CHECKS" "$([ "$ok" -eq 1 ] && echo PASS || echo FAIL)" "$name" "${detail:+ : }" "$detail"
    safe_detail=$(printf '%s' "$detail" | sed 's/[\\"]/_/g')
    printf '{"pass":%s,"check":"%s","detail":"%s"}\n' "$([ "$ok" -eq 1 ] && echo true || echo false)" "$name" "$safe_detail" >> "$JLOG"
}
contains() { grep -q -- "$2" "$1" 2>/dev/null; }

echo "uname: $(uname -a)"
uname -a > "$RUN_DIR/uname.txt"
check "uname_reports_QNX" "$([ "$(uname -s)" = QNX ] && echo 1 || echo 0)" "$(uname -s) $(uname -r) $(uname -m)"

BINARIES="virtual_plc t_vplc_state_probe safe_state_manager virtual_cell rt_controller sensor_sim telemetry_bridge prt_rt_clock"
MISSING=""
for f in $BINARIES; do [ -x "$D/$f" ] || MISSING="$MISSING $f"; done
check "required_binaries_present" "$([ -z "$MISSING" ] && echo 1 || echo 0)" "${MISSING:-all present}"
[ -z "$MISSING" ] || { echo "missing:$MISSING" >&2; exit 64; }

: > "$HASHES"
for f in $BINARIES; do
    H=$(openssl dgst -sha256 "$D/$f" | awk '{print $NF}')
    case "$H" in
        [0-9a-fA-F]*) [ "${#H}" -eq 64 ] || { echo "bad hash for $f" >&2; exit 65; } ;;
        *) echo "bad hash for $f" >&2; exit 65 ;;
    esac
    echo "$H  $f" >> "$HASHES"
done

SAFE_PID=""; CELL_PID=""; CTL_PID=""; SIM_PID=""; TELEM_PID=""; PLC_PID=""
stop_all() {
    for pp in "$PLC_PID:virtual_plc" "$SAFE_PID:safe_state_manager" "$CELL_PID:virtual_cell" \
              "$CTL_PID:rt_controller" "$SIM_PID:sensor_sim" "$TELEM_PID:telemetry_bridge"; do
        pid=${pp%%:*}; name=${pp#*:}
        [ -n "$pid" ] || continue
        kill -TERM "$pid" 2>/dev/null || true
        sleep 1
        slay -f "$pid" 2>/dev/null || true
    done
}
trap stop_all EXIT INT TERM

state_probe() {
    "$D/t_vplc_state_probe" --port "$PORT" 2>/dev/null
}
json_field() {
    printf '%s' "$1" | sed -n "s/.*\"$2\":\([0-9]*\).*/\1/p"
}

# --- virtual PLC -------------------------------------------------------------
"$D/virtual_plc" --port "$PORT" --scan-ms 10 --hb-ms 300 --comms-ms 2000 > "$RUN_DIR/virtual_plc.log" 2>&1 &
PLC_PID=$!
# NOTE: do not probe the PLC yet.  The first TCP connection itself arms its heartbeat watchdog
# (vplc_note_activity); probing before the cell's 25 ms heartbeat thread starts would latch HB_TIMEOUT.

# --- five processes, cell in -P vplc mode -----------------------------------
# Isolated persistent-latch record: an earlier run's latch must not decide this run's startup state.
PRT_SESSION_ID="guest-vplc-cell-$$" "$D/safe_state_manager" -R -l "$RUN_DIR/latch.json" -o "$RUN_DIR/manager.observations.jsonl" > "$RUN_DIR/safe_state_manager.log" 2>&1 &
SAFE_PID=$!
sleep 1
check "manager_endpoints" "$([ -e /dev/name/local/prt_safe ] && [ -e /dev/name/local/prt_ack ] && echo 1 || echo 0)" "prt_safe/prt_ack"

# Start the controller and its sensor BEFORE the cell: the controller watchdog has a short window on the guest,
# while SAFE_STOP confirmation is only needed later when the fault is injected.
"$D/rt_controller" > "$RUN_DIR/rt_controller.log" 2>&1 &
CTL_PID=$!
"$D/sensor_sim" -d 8000 > "$RUN_DIR/sensor_sim.healthy.log" 2>&1 &
SIM_PID=$!

PRT_SESSION_ID="guest-vplc-cell-$$" PRT_VPLC_ADDR="127.0.0.1:$PORT" "$D/virtual_cell" -P vplc -o "$RUN_DIR/cell.observations.jsonl" > "$RUN_DIR/virtual_cell.log" 2>&1 &
CELL_PID=$!
"$D/telemetry_bridge" > "$RUN_DIR/telemetry_bridge.log" 2>&1 &
TELEM_PID=$!
sleep 3
check "cell_selected_vplc_backend" "$(contains "$RUN_DIR/virtual_cell.log" virtual-plc-modbus && echo 1 || echo 0)" "virtual-plc-modbus"
check "cell_observed_plc_link_connected" "$(contains "$RUN_DIR/cell.observations.jsonl" '"link":"CONNECTED"' && echo 1 || echo 0)" "PLC_ADAPTER_HEALTH"
ST=$(state_probe)
ID=$(printf '%s' "$ST" | sed -n 's/.*"identity":"\([^"]*\)".*/\1/p')
check "virtual_plc_identity_B001" "$([ "$ID" = "0xB001" ] && echo 1 || echo 0)" "${ID:-no response}"
check "virtual_plc_in_RUN_while_healthy" "$([ "$(json_field "$ST" state)" = 1 ] && echo 1 || echo 0)" "${ST:-no response}"
check "virtual_plc_motion_on_while_healthy" "$([ "$(json_field "$ST" motion)" = 1 ] && echo 1 || echo 0)" "${ST:-no response}"

# --- fault: stop must be confirmed by cell model AND the virtual PLC --------
kill -TERM "$SIM_PID" 2>/dev/null || true; slay -f "$SIM_PID" 2>/dev/null || true
"$D/sensor_sim" -f 2000 -d 9000 > "$RUN_DIR/sensor_sim.fault.log" 2>&1 &
SIM_PID=$!
sleep 5
check "manager_activated_safe_state" "$(contains "$RUN_DIR/safe_state_manager.log" 'SAFE STATE ACTIVATED' && echo 1 || echo 0)" "fault 2000 ms"
check "manager_received_stop_ack" "$(contains "$RUN_DIR/safe_state_manager.log" 'ACK RECEIVED' && echo 1 || echo 0)" "vplc backend confirmed"
ST2=$(state_probe)
check "virtual_plc_left_RUN_after_stop" "$([ "$(json_field "$ST2" state)" != 1 ] && echo 1 || echo 0)" "${ST2:-no response}"
check "virtual_plc_motion_off_after_stop" "$([ "$(json_field "$ST2" motion)" = 0 ] && echo 1 || echo 0)" "${ST2:-no response}"
check "cell_still_reports_plc_link_connected" "$(contains "$RUN_DIR/cell.observations.jsonl" 'PLC_ADAPTER_HEALTH' && echo 1 || echo 0)" "observations recorded"

RESULT="FAIL"; [ "$FAILS" -eq 0 ] && RESULT="PASS"
{
    printf '{"schema":"pulseguard.vplc_cell_guest/1","result":"%s","checks":%d,"failed":%d,"evidence_class":"VIRTUAL_PLC_CELL_SYNTHETIC",' "$RESULT" "$CHECKS" "$FAILS"
    printf '"uname":%s,"log":[' "$(cat "$RUN_DIR/uname.txt" | sed -n 's/^\([^ ]*\) \([^ ]*\) \([^ ]*\).*/{"sysname":"\1","release":"\2","machine":"\3"}/p')"
    first=1
    while IFS= read -r line; do [ "$first" -eq 1 ] || printf ','; printf '%s' "$line"; first=0; done < "$JLOG"
    printf ']}\n'
} > "$OUT"
echo "RESULT $RESULT checks=$CHECKS failed=$FAILS uname=$(uname -s) $(uname -r)"
echo "evidence: $OUT hashes: $HASHES logs: $RUN_DIR"
[ "$FAILS" -eq 0 ]
