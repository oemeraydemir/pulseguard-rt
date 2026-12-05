#!/bin/sh
# guest_run_task2_tests.sh — run Task-2 integration tests on the QNX guest.
# Expects the following binaries/scripts in /data/home/root:
#   safe_state_manager, virtual_cell, t_cell_ack
# Emits the harness PASS/FAIL lines, manager logs, and a final summary.
set -u
cd /data/home/root || exit 1

MGR_PID=""
CELL_PID=""
cleanup(){
    [ -n "${MGR_PID}" ] && kill "${MGR_PID}" 2>/dev/null
    [ -n "${CELL_PID}" ] && kill "${CELL_PID}" 2>/dev/null
    sleep 1
}
trap cleanup EXIT

echo "===== TASK 2 INTEGRATION TESTS (QNX guest) ====="
TOTAL=0; OK=0

run_one(){
    name="$1"; log="$2"; shift 2
    "$@" > "$log" 2>&1
    rc=$?
    echo "--- [scenario:$name] harness exit=$rc ---"
    cat "$log"
    return $rc
}

# --- happy: real cell (normal mode) ---
cleanup
./safe_state_manager > mgr_happy.log 2>&1 & MGR_PID=$!
sleep 1
./virtual_cell > cell_happy.log 2>&1 & CELL_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one happy out_happy.log ./t_cell_ack happy "${MGR_PID}"; then OK=$((OK+1)); fi
cleanup

# --- resume_timeout: cell with -d R (drops RESUME ACKs) ---
cleanup
./safe_state_manager > mgr_rt.log 2>&1 & MGR_PID=$!
sleep 1
./virtual_cell -d R > cell_rt.log 2>&1 & CELL_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one resume_timeout out_rt.log ./t_cell_ack resume_timeout "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:resume_timeout] manager 'RESET REJECTED: RESUME ACK timeout' occurrences ---"
grep -c "RESET REJECTED: RESUME ACK timeout" mgr_rt.log || true
cleanup

# --- actuator: harness itself occupies prt_cell (no real cell) ---
cleanup
./safe_state_manager > mgr_act.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one actuator out_act.log ./t_cell_ack actuator "${MGR_PID}"; then OK=$((OK+1)); fi
cleanup

# --- absent: no virtual_cell running -> SAFE_STOP and RESUME both UNKNOWN ---
cleanup
./safe_state_manager > mgr_absent.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one absent out_absent.log ./t_cell_ack absent "${MGR_PID}"; then OK=$((OK+1)); fi
cleanup

# --- failed_preserves_unknown: stop confirmed, then cell disappears; a failed
#     subsequent RESUME must yield UNKNOWN and NOT preserve SAFE_STOPPED ---
cleanup
./safe_state_manager > mgr_fpu.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one failed_preserves_unknown out_fpu.log ./t_cell_ack failed_preserves_unknown "${MGR_PID}"; then OK=$((OK+1)); fi
cleanup

# --- recovery_blocked_until_cell_returns: no cell -> RESET rejected, latch
#     preserved; after a mock cell appears, a second RESET succeeds ---
cleanup
./safe_state_manager > mgr_recovery.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one recovery_blocked_until_cell_returns out_recovery.log \
   ./t_cell_ack recovery_blocked_until_cell_returns "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:recovery] manager log: 'RESET REJECTED: RESUME delivery failed' occurrences ---"
grep -c "RESET REJECTED: RESUME delivery failed" mgr_recovery.log || true
cleanup

# --- resume_ack_happy: harness as cell; RESUME_ACK within deadline -> NORMAL ---
cleanup
./safe_state_manager > mgr_rah.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one resume_ack_happy out_rah.log ./t_cell_ack resume_ack_happy "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:resume_ack_happy] manager 'RESET ACCEPTED FINAL' occurrences ---"
grep -c "RESET ACCEPTED FINAL" mgr_rah.log || true
cleanup

# --- resume_ack_timeout: harness as cell; RESUME sent, no ACK -> timeout ---
cleanup
./safe_state_manager > mgr_rat.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one resume_ack_timeout out_rat.log ./t_cell_ack resume_ack_timeout "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:resume_ack_timeout] manager 'RESET REJECTED: RESUME ACK timeout' occurrences ---"
grep -c "RESET REJECTED: RESUME ACK timeout" mgr_rat.log || true
cleanup

# --- resume_ack_wrong_seq: harness as cell; ACK with stale seq rejected ---
cleanup
./safe_state_manager > mgr_raw.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one resume_ack_wrong_seq out_raw.log ./t_cell_ack resume_ack_wrong_seq "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:resume_ack_wrong_seq] manager 'superseded/stale' occurrences ---"
grep -c "superseded/stale" mgr_raw.log || true
cleanup

# --- resume_ack_late: harness as cell; ACK after deadline rejected ---
cleanup
./safe_state_manager > mgr_ral.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one resume_ack_late out_ral.log ./t_cell_ack resume_ack_late "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:resume_ack_late] manager log 'no pending command' occurrences ---"
grep -c "no pending command" mgr_ral.log || true
cleanup

# --- protect_during_pending_reset: new PROTECT cancels pending RESET ---
cleanup
./safe_state_manager > mgr_pdp.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one protect_during_pending_reset out_pdp.log \
   ./t_cell_ack protect_during_pending_reset "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:protect_during_pending_reset] manager 'RESET pending CANCELLED' occurrences ---"
grep -c "RESET pending CANCELLED" mgr_pdp.log || true
cleanup

# --- duplicate_reset_during_pending: second RESET while pending ignored ---
cleanup
./safe_state_manager > mgr_drd.log 2>&1 & MGR_PID=$!
sleep 1
TOTAL=$((TOTAL+1))
if run_one duplicate_reset_during_pending out_drd.log \
   ./t_cell_ack duplicate_reset_during_pending "${MGR_PID}"; then OK=$((OK+1)); fi
echo "--- [scenario:duplicate_reset_during_pending] manager 'RESET IGNORED' occurrences ---"
grep -c "RESET IGNORED" mgr_drd.log || true
cleanup

MGR_PID=""; CELL_PID=""

echo "===== SUMMARY: ${OK}/${TOTAL} scenarios passed ====="
[ "${OK}" -eq "${TOTAL}" ]
