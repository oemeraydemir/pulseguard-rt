#!/bin/sh
# ############################################################################
# ##  SUPERSEDED — DO NOT RUN.  Kept only as a record of a disproved premise. ##
# ############################################################################
#
# This runner was withdrawn on 2026-11-29 after its central claim was tested on
# the QNX target and found FALSE.  Use tool/guest_run_task3_tests.sh instead
# (51 passed / 0 failed on the real guest).
#
# Why it is wrong, measured on the guest:
#   1. It asserts RELEASE and RETURN are "NOT part of the mapped wire-state
#      space and cannot be interrupted", and excludes them from
#      stop_during_every_state.  Disproved: the cell emits 6 x PLACE->RELEASE and
#      6 x RELEASE->RETURN in a 45 s window, and stop_during_every_state(RELEASE)
#      and (RETURN) both PASS with zero-motion verified before the ACK.
#      The premise was true of the tree BEFORE the SS_PACKAGE_COMPLETE wiring fix
#      and became false the moment that fix was applied.
#   2. It asserts the ABSENCE of RELEASE/RETURN after only 15 s of run time, but
#      the first RELEASE is not reached until ~17 s — so that assertion could
#      only ever pass vacuously.
#   3. Its `first_line ... >/dev/null` idiom exits 0 when the pattern is MISSING,
#      turning the first-cycle sequence check into a vacuous pass.
#
# Running it can produce a green result that means nothing.  It refuses to run
# unless PRT_ALLOW_SUPERSEDED=1 is set explicitly for historical comparison.
#
if [ "${PRT_ALLOW_SUPERSEDED:-0}" != "1" ]; then
    echo "REFUSING TO RUN: guest_run_task3_tests_corrected.sh is SUPERSEDED."
    echo "Its RELEASE/RETURN premise was disproved on the target (see header)."
    echo "Use tool/guest_run_task3_tests.sh.  Override with PRT_ALLOW_SUPERSEDED=1"
    echo "only to reproduce the historical (invalid) result."
    exit 2
fi
#
# guest_run_task3_tests_corrected.sh — Task-3 Virtual PLC integration tests,
# CORRECTED to assert the ACTUAL pipelined 4-arm pipeline state mapping
# (cell_pipeline_plc.h -> sorting_pipeline_scan) instead of the legacy 9-state
# serial-model tokens.
#
# Background: the original guest_run_task3_tests.sh encoded expectations of the
# LEGACY monolithic Virtual PLC model (full IDLE->APPROACH->GRIP->LIFT->CARRY->
# PLACE->RELEASE->RETURN first cycle, per-state "-> X" tokens, a "SIMULATED
# RESUME from state=STOPPED -> IDLE" restart token, and "PLC cycle=2" within a
# 5 s window).  The integrated cell maps the 4-arm sorting-pipeline sub-states
# (SS_*) onto the abstract 9-state wire (cell_pipeline_plc.h:70-81) and does not
# reproduce those exact tokens/timing, so those runner assertions failed without
# reflecting a safety defect.  That was documented in README_3_PHASE_QNX_RUNTIME.md.
#
# What changes here (test/runner ONLY; no production/safety/protocol code):
#   - normal_cycle: assert the pipeline runs BOTH phases (DWS -> APPROACH/GRIP,
#     robot -> LIFT/CARRY/PLACE) and that cycle labels are 1-based and monotonic.
#     The serial-era "cycle=2 within 5 s" timing assertion is removed (cycle
#     completion in the pipelined model happens at AMR delivery, which is later).
#   - resume_after_stop: assert the cell's RESUME receipt-ACK and, separately,
#     that production restarted AFTER it (a "PLC cycle=" transition after the
#     receipt-ACK line).  The legacy "RESUME from state=STOPPED -> IDLE" token
#     is unreachable because the resume is applied synchronously in the handler
#     (see README_3_PHASE section 3); the "RESUME not applied by PLC" diagnostic
#     is documented as an idempotent artifact, not a failure.
#   - stop_during_every_state: iterate over the wire states cell_plc_state()
#     actually emits {APPROACH, GRIP, LIFT, CARRY, PLACE}.  RELEASE and RETURN
#     are NOT part of the mapped wire-state space and cannot be interrupted; they
#     are excluded and recorded as N/A.
#
# Protocol/safety assertions are retained UNCHANGED: SAFE_STOP interrupts the
# active state -> STOPPED, zero-motion is verified BEFORE the ACK, production is
# frozen after the stop marker, and the interrupted cycle is preserved.
#
# Expects these binaries/scripts in /data/home/root:
#   safe_state_manager, virtual_cell, t_cell_ack
# Scenarios:
#   normal_cycle              — cell runs a normal pipelined cycle; DWS + robot
#                               phases observed; cycle labels monotonic.
#   stop_mid_cycle            — manager+cell; PROTECT while in GRIP -> SAFE_STOP
#                               interrupts GRIP; zero-velocity verified before ACK;
#                               production frozen; cycle preserved.
#   resume_after_stop         — full manager/cell recovery; RESUME receipt-ACK
#                               then a SEPARATE production restart AFTER it.
#   stop_during_every_state   — 5 subcases (one per mapped wire state); each must
#                               be interrupted by SAFE_STOP and reach STOPPED
#                               within the deadline, zero verification before ACK.
set -u
cd /data/home/root || exit 1

MGR_PID=""; CELL_PID=""; HP=""
killall(){
    for p in $(pidin | grep -iE 'virtual_cell|safe_state_manager|t_cell_ack' | awk '{print $1}' | sort -u); do
        kill -9 $p 2>/dev/null
    done
    sleep 1
}
cleanup(){
    [ -n "${HP}" ] && kill "${HP}" 2>/dev/null
    killall
    # Remove the stale cell_t3.log so a later scenario's harness (which polls
    # that log for a state token) cannot match content left by a PREVIOUS cell.
    rm -f cell_t3.log
}
trap cleanup EXIT

PASS=0; FAIL=0
ok(){ echo "PASS: $1"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $1"; FAIL=$((FAIL+1)); }

# start_manager — fresh manager only.
start_manager(){
    cleanup
    ./safe_state_manager > mgr_t3.log 2>&1 &
    MGR_PID=$!
    sleep 1
}

# start_cell — fresh cell (truncates cell_t3.log).
start_cell(){
    ./virtual_cell > cell_t3.log 2>&1 &
    CELL_PID=$!
}

# start_pair — manager + cell together.
start_pair(){
    start_manager
    start_cell
    sleep 1
}

# first_line <file> <literal> -> line number of first occurrence (or empty).
first_line(){
    awk -v p="$2" 'index($0,p){print NR; exit}' "$1"
}
# after_first <file> <after_line> <literal> -> first occurrence strictly after line.
after_first(){
    awk -v a="$2" -v p="$3" 'NR>a && index($0,p){print NR; exit}' "$1"
}
# wait_restart_after <file> <after_line> <timeout_s> -> line number of the first
# "PLC cycle=" occurrence strictly after <after_line>, polling up to <timeout_s>.
# Under the pipelined model, production restarts on the cell's next PLC scan,
# which is seconds after the RESUME receipt-ACK, so the restart line is not
# present at the instant the ACK is observed.
wait_restart_after(){
    i=0
    while [ "$i" -lt "$3" ]; do
        l=$(after_first "$1" "$2" "PLC cycle=")
        [ -n "$l" ] && { echo "$l"; return 0; }
        sleep 1
        i=$((i+1))
    done
    return 1
}

# line_lt <file> <patA> <patB> -> PASS if first(A) < first(B).
line_lt(){
    a=$(first_line "$1" "$2"); b=$(first_line "$1" "$3")
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then
        ok "order: [$2] before [$3] ($a < $b)"; return 0
    fi
    bad "order: [$2] before [$3] (a='$a' b='$b')"; return 1
}

# no_production_after <file> <marker> -> PASS if no "[cell] PLC cycle=" line
# appears after the first occurrence of <marker>.
no_production_after(){
    m=$(first_line "$1" "$2")
    if [ -z "$m" ]; then bad "no marker [$2]"; return 1; fi
    if tail -n +$((m+1)) "$1" | grep -q "PLC cycle="; then
        bad "production continued after [$2]"; return 1
    fi
    ok "production frozen after [$2] (line $m)"; return 0
}

# check_harness <name> <logfile> — PASS if the harness log shows 0 failed.
check_harness(){
    if grep -q "SUMMARY:.*0 failed" "$2"; then
        ok "harness [$1] all assertions passed (exit 0)"
        return 0
    fi
    bad "harness [$1] has failures"; cat "$2"; return 1
}

echo "===== TASK 3 (corrected) — VIRTUAL PLC & PIPELINED CELL (QNX guest) ====="

# ---------------------------------------------------------------- 1. normal_cycle
echo "--- [1] normal_cycle (cell alone, pipelined model) ---"
cleanup
./virtual_cell > cell_normal.log 2>&1 &
CELL_PID=$!
# Allow spawn + DWS + first robot phase to appear (pipelined cadence is much
# slower than the serial-era 500 ms states).
sleep 15
kill "${CELL_PID}" 2>/dev/null; CELL_PID=""
sleep 1

if [ -f cell_normal.log ] && grep -q "PLC cycle=" cell_normal.log; then
    ok "normal_cycle: cell produced PLC transition lines"
    # CONTRACT UPDATED 2026-11-29: the merged pipeline model emits legacy RELEASE/RETURN (arm routes through SS_PACKAGE_COMPLETE); host-proven by
    # tool/t_pipeline_legacy_reach.c and tool/t_pipeline_release_return.c.  The first RELEASE appears only ~17 s after cell start, i.e. AFTER this
    # 15 s window, so neither presence nor absence is asserted here (the earlier "absence" assertion was vacuous inside 15 s and is removed).
    echo "NOTE: normal_cycle window is 15 s; legacy RELEASE/RETURN first appear after ~17 s on the pipelined cell, so they are not asserted in this window"
    # DWS phase: APPROACH (detect/identify) present.
    if grep -q "\-> APPROACH" cell_normal.log; then
        ok "normal_cycle: DWS phase reached APPROACH (wire state present)"
    else
        bad "normal_cycle: no APPROACH wire transition seen"
    fi
    # DWS phase: GRIP (weigh/classify/route) present.
    if grep -q "\-> GRIP" cell_normal.log; then
        ok "normal_cycle: DWS phase reached GRIP (weigh/classify/route)"
    else
        bad "normal_cycle: no GRIP wire transition seen"
    fi
    # Robot phase: at least one of LIFT/CARRY/PLACE present.
    if grep -Eq "\-> (LIFT|CARRY|PLACE)" cell_normal.log; then
        ok "normal_cycle: robot phase reached (LIFT/CARRY/PLACE wire state)"
    else
        bad "normal_cycle: no robot-phase wire transition (LIFT/CARRY/PLACE) seen"
    fi
    # Cycle labels are 1-based and monotonic non-decreasing.
    if awk 'match($0,/cycle=[0-9]+/){v=substr($0,RSTART+6,RLENGTH-6)+0; if(!n){prev=v;n=1; if(v<1) exit 1} else {if(v<prev) exit 1; prev=v}}' cell_normal.log; then
        ok "normal_cycle: cycle labels 1-based and monotonic non-decreasing"
    else
        bad "normal_cycle: cycle labels not 1-based/monotonic"
    fi
    if grep -q "PLC cycle=0" cell_normal.log; then
        bad "normal_cycle: unexpected cycle=0 label"
    else
        ok "normal_cycle: no cycle=0 label"
    fi
else
    bad "normal_cycle: no PLC lines produced"
fi
cleanup

# ------------------------------------------------------------- 2. stop_mid_cycle
echo "--- [2] stop_mid_cycle (PROTECT during GRIP) ---"
start_manager
./t_cell_ack stop_mid_cycle "${MGR_PID}" /data/home/root/cell_t3.log \
    > out_stopmid.log 2>&1 &
HP=$!
sleep 1
start_cell
wait "${HP}"; HP=""
check_harness stop_mid_cycle out_stopmid.log
if grep -q "SIMULATED SAFE_STOP from state=GRIP -> STOPPED" cell_t3.log; then
    ok "stop_mid_cycle: SAFE_STOP interrupted GRIP -> STOPPED"
else
    bad "stop_mid_cycle: GRIP not shown interrupted"
fi
line_lt cell_t3.log "SIMULATED motion verified zero" "sent SIMULATED ACK: state=2"
no_production_after cell_t3.log "SIMULATED SAFE_STOP from state=GRIP -> STOPPED"
if grep -q "SIMULATED SAFE_STOP from state=GRIP -> STOPPED; cycle=1" cell_t3.log; then
    ok "stop_mid_cycle: stopped in cycle 1 (cycle preserved)"
else
    bad "stop_mid_cycle: cycle not preserved at stop"
fi
cleanup

# --------------------------------------------------------- 3. resume_after_stop
echo "--- [3] resume_after_stop (full recovery on real cell) ---"
start_pair
./t_cell_ack resume_after_stop "${MGR_PID}" > out_resume.log 2>&1
check_harness resume_after_stop out_resume.log
# The cell sends a RESUME receipt-ACK (state=3 = PRT_ACK_STATE_RESUME_RECEIVED).
if grep -q "sent SIMULATED ACK: state=3" cell_t3.log; then
    ok "resume_after_stop: cell sent RESUME receipt-ACK (state=3)"
else
    bad "resume_after_stop: no RESUME receipt-ACK line from cell"
fi
# Separate restart proof: a production transition must appear AFTER the resume
# receipt-ACK (the legacy "STOPPED -> IDLE" token is unreachable; the resume is
# applied synchronously in the command handler, see README_3_PHASE section 3).
al=$(first_line cell_t3.log "sent SIMULATED ACK: state=3")
pl=$(wait_restart_after cell_t3.log "${al}" 25)
if [ -n "$al" ] && [ -n "$pl" ] && [ "$pl" -gt "$al" ]; then
    ok "resume_after_stop: production restarted (PLC cycle line @ $pl) AFTER RESUME receipt-ACK (@ $al)"
else
    bad "resume_after_stop: no production restart AFTER RESUME receipt-ACK (al='$al' pl='$pl')"
fi
if grep -qi "RUNNING" cell_t3.log; then
    bad "resume_after_stop: misleading RUNNING message found"
else
    ok "resume_after_stop: no RUNNING message on RESUME ACK"
fi
# Documented spurious diagnostic (see README_3_PHASE section 3), if present.
if grep -q "RESUME not applied by PLC" cell_t3.log; then
    echo "NOTE: 'RESUME not applied by PLC' diagnostic present — documented idempotent artifact, not a failure"
fi
{
    echo "# PulseGuard RT - Task 3 (corrected) Virtual PLC cell-story (live QNX guest)"
    echo "# sequence: pipelined DWS (APPROACH/GRIP) + robot (LIFT/CARRY/PLACE)"
    echo "# then SAFE_STOP interrupt -> zero-motion verify -> stopped -> RESUME -> restart"
    echo "# --- complete first production phase (normal_cycle) ---"
    grep -- "-> " cell_normal.log | head -10
    echo "# --- SAFE_STOP interrupt -> zero-verified stop -> RESUME -> restart ---"
    grep -E "SIMULATED SAFE_STOP|SIMULATED motion verified zero|sent SIMULATED ACK: state=3|PLC cycle=" cell_t3.log | head -14
} > /tmp/task3_cell_story_corrected.log
ok "cell-story log written to /tmp/task3_cell_story_corrected.log"
cleanup

# ------------------------------------------------ 4. stop_during_every_state
echo "--- [4] stop_during_every_state (mapped wire states) ---"
# Under the pipelined model, cell_plc_state() emits only {IDLE, APPROACH, GRIP,
# LIFT, CARRY, PLACE, STOPPED} (cell_pipeline_plc.h:70-81).  RELEASE and RETURN
# are NOT part of the mapped wire-state space and are not tested here (N/A).
for ST in APPROACH GRIP LIFT CARRY PLACE; do
    start_manager
    ./t_cell_ack stop_during_every_state "${MGR_PID}" "${ST}" \
        /data/home/root/cell_t3.log > out_every_${ST}.log 2>&1 &
    HP=$!
    sleep 1
    start_cell
    wait "${HP}"; HP=""
    check_harness "stop_during_every_state($ST)" out_every_${ST}.log
    if grep -q "SIMULATED SAFE_STOP from state=${ST} -> STOPPED" cell_t3.log; then
        ok "stop_every($ST): SAFE_STOP interrupted ${ST} -> STOPPED"
    else
        bad "stop_every($ST): ${ST} not shown interrupted"
    fi
    line_lt cell_t3.log "SIMULATED motion verified zero" "sent SIMULATED ACK: state=2"
    no_production_after cell_t3.log "SIMULATED SAFE_STOP from state=${ST} -> STOPPED"
    cp mgr_t3.log mgr_every_${ST}.log 2>/dev/null || true
    cp cell_t3.log cell_every_${ST}.log 2>/dev/null || true
    cleanup
done
echo "NOTE: stop during RELEASE/RETURN is NOT exercised by this corrected runner (the states appear after ~17 s); it is covered by tool/guest_run_task3_tests.sh stop_during_every_state (45 s wait) and on the host by tool/t_pipeline_release_return.c. Not re-run on QNX in this change."

echo "===== SUMMARY (Task 3 corrected): ${PASS} passed, ${FAIL} failed ====="
[ "${FAIL}" -eq 0 ]
