#!/bin/sh
# guest_run_task3_tests.sh — Task-3 Virtual PLC integration tests on the QNX guest.
#
# AUTHORITATIVE runner (2026-11-29).  Supersedes:
#   - the pre-2026-11-28 version of this file, which asserted the legacy SERIAL
#     9-state model (first cycle IDLE->APPROACH->...->RETURN->APPROACH in 5 s);
#   - guest_run_task3_tests_corrected.sh, whose central premise was DISPROVED on
#     the target: it asserted that RELEASE and RETURN are "NOT part of the mapped
#     wire-state space and cannot be interrupted", and therefore excluded them
#     from stop_during_every_state.  Measured on the QNX guest (2026-11-29), the
#     integrated cell emits BOTH: 6 x PLACE->RELEASE and 6 x RELEASE->RETURN in
#     a 45 s window, and stop_during_every_state(RELEASE) / (RETURN) both PASS.
#     It also asserted the ABSENCE of RELEASE/RETURN after only 15 s of run time,
#     while the first RELEASE is not reached until ~17 s — a check that could only
#     ever pass vacuously.
#
# Every timing window below is taken from a timestamped capture of the real cell
# on the QNX target (relative to cell start, PRT_CELL_PLC_PERIOD_MS = 20 ms):
#     +3 s  IDLE -> APPROACH        (spawn + belt travel)
#     +9 s  APPROACH -> GRIP        (DWS weigh/classify/route)
#    +11 s  cycle=2 label appears
#    +15 s  GRIP -> LIFT            (robot phase begins)
#    +17 s  PLACE -> RELEASE
#    +18 s  RELEASE -> RETURN
# Windows are set with margin over those measurements, not tightened to them.
#
# Assertion hygiene: `first_line` returns an EMPTY string when the pattern is
# absent, and `[ -n ]` is tested explicitly.  (The previous version ran
# `first_line ... >/dev/null`, which exits 0 on an empty write, so a MISSING
# pattern made the whole && chain pass.  That is a vacuous pass and is fixed
# here.)
#
# KNOWN, DELIBERATELY UNCOVERED DEFECT (do not mistake for a passing area):
#   If the cell's RESUME receipt-ACK is lost (virtual_cell -d R), the manager
#   rejects the RESET and stays SAFE_STATE_ACTIVE/UNKNOWN, while the cell has
#   ALREADY applied the resume in its receiver thread and resumes production.
#   Measured: 156 PLC cycle transitions after the dropped ACK, manager latched.
#   This runner does not assert that away; see
#   audit/MERGE_FOUR_SESSIONS_20261129/ for the reproduction and evidence.
#
# Expects these binaries/scripts in /data/home/root:
#   safe_state_manager, virtual_cell, t_cell_ack
set -u
cd /data/home/root || exit 1

MGR_PID=""; CELL_PID=""; HP=""
killall(){
    for p in $(pidin | grep -iE 'virtual_cell|safe_state_manager|t_cell_ack' | awk '{print $1}' | sort -u); do
        kill -9 $p 2>/dev/null
    done
    sleep 1
}
# Isolate the protective latch: a latch left by an earlier guest run must not
# pre-arm the manager and invalidate every SAFE_STOP/RESUME assertion here.
LATCH_FILE="${LATCH_FILE:-/tmp/pg_task3_latch.$$}"

cleanup(){
    [ -n "${HP}" ] && kill "${HP}" 2>/dev/null
    killall
    # Remove the stale cell log so a later scenario cannot match a token left by
    # a PREVIOUS cell that was killed before the new one existed.
    rm -f cell_t3.log
    rm -f "$LATCH_FILE"
}
trap cleanup EXIT

PASS=0; FAIL=0
ok(){ echo "PASS: $1"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $1"; FAIL=$((FAIL+1)); }

start_manager(){ cleanup; ./safe_state_manager -l "$LATCH_FILE" > mgr_t3.log 2>&1 & MGR_PID=$!; sleep 1; }
start_cell(){ ./virtual_cell > cell_t3.log 2>&1 & CELL_PID=$!; }
start_pair(){ start_manager; start_cell; sleep 1; }

# first_line <file> <literal> -> line number of first occurrence, or EMPTY.
first_line(){
    awk -v p="$2" 'index($0,p){print NR; exit}' "$1"
}
after_first(){
    awk -v a="$2" -v p="$3" 'NR>a && index($0,p){print NR; exit}' "$1"
}

# has <file> <literal> -> PASS if the literal occurs at least once.
has(){
    n=$(first_line "$1" "$2")
    if [ -n "$n" ]; then ok "present: [$2] (line $n)"; else bad "missing: [$2]"; fi
}

# has_seq <file> <literal>... -> PASS if every literal occurs, in this order.
has_seq(){
    f=$1; shift
    prev=0; all=1; last=""
    for lit in "$@"; do
        n=$(awk -v a="$prev" -v p="$lit" 'NR>a && index($0,p){print NR; exit}' "$f")
        if [ -z "$n" ]; then bad "sequence: [$lit] not found after line $prev"; all=0; break; fi
        prev=$n; last="$lit"
    done
    [ "$all" -eq 1 ] && ok "sequence ok, ending [$last] at line $prev"
}

# has_any <file> <lit1> <lit2> -> PASS if either literal occurs.
has_any(){
    a=$(first_line "$1" "$2"); b=$(first_line "$1" "$3")
    if [ -n "$a" ] || [ -n "$b" ]; then
        ok "present: [$2] or [$3]"
    else
        bad "neither [$2] nor [$3] present"
    fi
}

# absent <file> <literal> -> PASS if the literal does NOT occur.
absent(){
    if grep -q -- "$2" "$1" 2>/dev/null; then bad "unexpected: [$2] found"; else ok "absent as required: [$2]"; fi
}

line_lt(){
    a=$(first_line "$1" "$2"); b=$(first_line "$1" "$3")
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then
        ok "order: [$2] before [$3] ($a < $b)"
    else
        bad "order: [$2] before [$3] (a='$a' b='$b')"
    fi
}

# no_production_after <file> <marker>
no_production_after(){
    m=$(first_line "$1" "$2")
    if [ -z "$m" ]; then bad "no marker [$2]"; return 1; fi
    if tail -n +$((m+1)) "$1" | grep -q "PLC cycle="; then
        bad "production continued after [$2]"; return 1
    fi
    ok "production frozen after [$2] (line $m)"
}

check_harness(){
    if grep -q "SUMMARY:.*0 failed" "$2"; then
        ok "harness [$1] all assertions passed"
        return 0
    fi
    bad "harness [$1] has failures"; cat "$2"; return 1
}

# Restart proof that polls (production resumes within seconds of the ACK, not
# in the same millisecond).
wait_restart_after(){
    i=0
    while [ "$i" -lt "$3" ]; do
        l=$(after_first "$1" "$2" "PLC cycle=")
        [ -n "$l" ] && { echo "$l"; return 0; }
        sleep 1; i=$((i+1))
    done
    return 1
}

echo "===== TASK 3 — VIRTUAL PLC & ROBOTIC CELL (QNX guest, authoritative) ====="

# ------------------------------------------------------- 1. normal_cycle (25 s)
# 25 s covers the measured +18 s RELEASE->RETURN and leaves margin for a slower
# guest; it is the window that makes the RELEASE/RETURN assertions meaningful.
echo "--- [1] normal_cycle (cell alone, 25 s window) ---"
cleanup
./virtual_cell > cell_normal.log 2>&1 &
CELL_PID=$!
sleep 25
kill "${CELL_PID}" 2>/dev/null; CELL_PID=""
sleep 1

if [ -f cell_normal.log ] && grep -q "PLC cycle=" cell_normal.log; then
    ok "normal_cycle: cell produced PLC transition lines"
    # Full reachable wire-state cycle.  RELEASE/RETURN are REQUIRED: the arm
    # passes through SS_DESTINATION_VERIFY and SS_PACKAGE_COMPLETE in
    # src/sorting_pipeline.h, and cell_pipeline_plc.h maps those to
    # PLC_RELEASE / PLC_RETURN.
    has cell_normal.log "state=IDLE -> APPROACH"
    has cell_normal.log "state=APPROACH -> GRIP"
    has cell_normal.log "state=GRIP -> LIFT"
    has cell_normal.log "state=LIFT -> CARRY"
    has cell_normal.log "state=CARRY -> PLACE"
    has cell_normal.log "state=PLACE -> RELEASE"
    has cell_normal.log "state=RELEASE -> RETURN"
    # Return leg: the arm leaves RETURN and the wire state falls back to the DWS
    # hint (GRIP) or to APPROACH, depending on how far the next package is.
    has_any cell_normal.log "state=RETURN -> GRIP" "state=RETURN -> APPROACH"
    has cell_normal.log "PLC cycle=2"
    absent cell_normal.log "PLC cycle=0"
    if awk 'match($0,/cycle=[0-9]+/){v=substr($0,RSTART+6,RLENGTH-6)+0; if(!n){prev=v;n=1; if(v<1) exit 1} else {if(v<prev) exit 1; prev=v}}' cell_normal.log; then
        ok "normal_cycle: cycle labels 1-based and monotonic non-decreasing"
    else
        bad "normal_cycle: cycle labels not 1-based/monotonic"
    fi
else
    bad "normal_cycle: no PLC lines produced"
fi
cleanup

# ------------------------------------------------------- 2. stop_mid_cycle
echo "--- [2] stop_mid_cycle (PROTECT during GRIP) ---"
start_manager
./t_cell_ack stop_mid_cycle "${MGR_PID}" /data/home/root/cell_t3.log > out_stopmid.log 2>&1 &
HP=$!
sleep 1
start_cell
wait "${HP}"; HP=""
check_harness stop_mid_cycle out_stopmid.log
has cell_t3.log "SIMULATED SAFE_STOP from state=GRIP -> STOPPED"
line_lt cell_t3.log "SIMULATED motion verified zero" "sent SIMULATED ACK: state=2"
no_production_after cell_t3.log "SIMULATED SAFE_STOP from state=GRIP -> STOPPED"
has cell_t3.log "SIMULATED SAFE_STOP from state=GRIP -> STOPPED; cycle=1"
cleanup

# ------------------------------------------------------ 3. resume_after_stop
echo "--- [3] resume_after_stop (full recovery on the real cell) ---"
start_pair
./t_cell_ack resume_after_stop "${MGR_PID}" > out_resume.log 2>&1
check_harness resume_after_stop out_resume.log
has cell_t3.log "SIMULATED SAFE_STOP from state="
has cell_t3.log "sent SIMULATED ACK: state=3"
# Production must resume AFTER the RESUME receipt-ACK.
al=$(first_line cell_t3.log "sent SIMULATED ACK: state=3")
pl=$(wait_restart_after cell_t3.log "${al}" 30)
if [ -n "$al" ] && [ -n "$pl" ] && [ "$pl" -gt "$al" ]; then
    ok "resume_after_stop: production restarted (PLC cycle line @ $pl) AFTER RESUME receipt-ACK (@ $al)"
else
    bad "resume_after_stop: no production restart after RESUME receipt-ACK (al='$al' pl='$pl')"
fi
absent_ci(){ if grep -qi -- "$2" "$1" 2>/dev/null; then bad "misleading [$2] found"; else ok "absent as required: [$2]"; fi; }
absent_ci cell_t3.log "RUNNING"
# The cell's resume is applied SYNCHRONOUSLY in the receiver thread (it calls
# cell_plc_accept_resume before sending the receipt-ACK), so by the time the PLC
# loop's next scan samples `from`, the model is already un-stopped and the
# STOPPED->X edge is never observed by that loop.  The "RESUME not applied by
# PLC" line is therefore a FALSE NEGATIVE diagnostic: it reports "not applied"
# for a resume that demonstrably was applied (production restarts right after).
# It is recorded here, not asserted as success.
if [ -n "$(first_line cell_t3.log 'RESUME not applied by PLC')" ]; then
    echo "NOTE: 'RESUME not applied by PLC' diagnostic present — FALSE NEGATIVE (resume was"
    echo "      applied synchronously before the ACK; production restarts, proven above)."
fi
{
    echo "# PulseGuard RT - Task 3 Virtual PLC cell-story (live QNX guest)"
    echo "# pipelined wire sequence incl. RELEASE/RETURN, then SAFE_STOP -> zero verify"
    echo "# --- production phase ---"
    grep -- "-> " cell_normal.log | head -12
    echo "# --- SAFE_STOP interrupt -> zero-verified stop -> RESUME -> restart ---"
    grep -E "SIMULATED SAFE_STOP|SIMULATED motion verified zero|sent SIMULATED ACK|PLC cycle=" cell_t3.log | head -14
} > /tmp/task3_cell_story.log
ok "cell-story log written to /tmp/task3_cell_story.log"
cleanup

# ------------------------------------------- 4. stop_during_every_state (7 states)
# ALL SEVEN mapped wire states are covered, including RELEASE and RETURN, which
# are reachable in the integrated tree and were measured being interrupted.
echo "--- [4] stop_during_every_state (7 mapped wire states) ---"
for ST in APPROACH GRIP LIFT CARRY PLACE RELEASE RETURN; do
    start_manager
    ./t_cell_ack stop_during_every_state "${MGR_PID}" "${ST}" \
        /data/home/root/cell_t3.log > out_every_${ST}.log 2>&1 &
    HP=$!
    sleep 1
    start_cell
    wait "${HP}"; HP=""
    check_harness "stop_during_every_state($ST)" out_every_${ST}.log
    has cell_t3.log "SIMULATED SAFE_STOP from state=${ST} -> STOPPED"
    line_lt cell_t3.log "SIMULATED motion verified zero" "sent SIMULATED ACK: state=2"
    no_production_after cell_t3.log "SIMULATED SAFE_STOP from state=${ST} -> STOPPED"
    cp mgr_t3.log mgr_every_${ST}.log 2>/dev/null || true
    cp cell_t3.log cell_every_${ST}.log 2>/dev/null || true
    cleanup
done

echo "===== SUMMARY (Task 3): ${PASS} passed, ${FAIL} failed ====="
[ "${FAIL}" -eq 0 ]
