#!/bin/sh
# guest_test_state_machine.sh — runs ON the QNX guest.
# ============================================================================
# Sprint 1.5.1/1.5.2: deterministic CLEAR-invalidation / RESET-freshness
# ordering tests against a live safe_state_manager.  Each case runs against a
# FRESH manager instance.  The driver (t_state_machine) injects PROTECT /
# CLEAR pulses (with fault sequence numbers) and SIGUSR1 RESETs; we then grep
# the manager log for the verdict lines.  Cases 7-9 (1.5.2) verify the
# persistent high-water mark survives RESET.
# ============================================================================

# Run from the directory the caller deployed into.  A hard-coded `cd /data/home/root`
# silently DISCARDED the caller's working directory: tool/pg_master.py deploys the freshly
# cross-built binaries into <deploy>/sm and then runs `cd <deploy>/sm && sh <this script>`,
# so the hard-coded cd made the battery execute whatever stale copies happened to sit in
# /data/home/root.  That produced a non-deterministic case-1 result (the stale manager's
# persistent high-water mark leaked into the fresh-instance cases) while the product logic
# itself was correct: the same battery passes 9/9 when it runs against the deployed binaries.
# Do not cd at all; stay in the caller's directory.  SM_RUN_DIR is only an explicit override.
if [ -n "${SM_RUN_DIR:-}" ]; then cd "$SM_RUN_DIR" || exit 1; fi
echo "========== SPRINT 1.5.2 — STATE MACHINE ORDERING TESTS =========="
echo "[harness] working dir: $(pwd)"
SM_PASS=0
SM_FAIL=0

slay -f safe_state_manager 2>/dev/null
sleep 1

# ---------------------------------------------------------------------------
# LATCH ISOLATION (fixed 2026-12-02).
#
# The header above says every case runs against a FRESH manager instance.  A
# manager is only fresh for the state machine's own variables: the high-water
# mark is deliberately PERSISTENT and is restored from
# /data/home/root/prt_protective_latch.txt on start-up.  Without this block the
# latch written by case 1 (fault_seq=2) is inherited by case 2, whose scripted
# PROTECT uses the same seq=2; the manager correctly classifies it as a
# DUPLICATE and rejects it, so case 2 reported a false FAIL.  It also made the
# battery depend on whatever the target happened to be running beforehand.
#
# The product behaviour is right; the harness must remove the leftover record so
# each case starts from NORMAL.  Nothing is deleted permanently: the original
# record is saved and restored afterwards, so this preserves product state.
# ---------------------------------------------------------------------------
LATCH=/data/home/root/prt_protective_latch.txt
HAD_LATCH=0
if [ -f "$LATCH" ]; then
  cp "$LATCH" /tmp/sm_initial_latch.txt 2>/dev/null && HAD_LATCH=1
fi
rm -f "$LATCH"

# ---------------------------------------------------------------------------
# STOP ANY INSTANCE THE PREVIOUS STAGE LEFT RUNNING.
#
# Inside tool/pg_master.py this battery runs right after S12 (sustained run), which
# deliberately leaves the five processes up.  The battery starts its OWN manager and
# cell per case, so a surviving instance from the previous stage competes for the same
# service name and for the ACK channel: the fresh manager's RESUME went to the stale
# cell, so case 1 reported resume_acks=1/0 (expected 0) and the stage FAILED.  The very
# same battery passed 9/9 five times in a row when run by hand on an idle guest, which
# is what made this look like a product defect instead of test contamination.
#
# Only THIS project's process names are stopped, exactly as pg_master.py's own deploy
# path already does before re-deploying.  Nothing is killed that this battery did not
# start or inherit from this product.
slay -f safe_state_manager >/dev/null 2>&1
slay -f virtual_cell >/dev/null 2>&1
echo "[harness] stopped any instance left by an earlier stage"
sleep 1

for tc in 1 2 3 4 5 6 7 8 9; do
  rm -f /tmp/sm_mgr$tc.log /tmp/sm_t$tc.log
  ./safe_state_manager > /tmp/sm_mgr$tc.log 2>&1 </dev/null &
  MGR_PID=$!
  sleep 1
  # RESUME_ACK peer: the manager completes RESET only when an actuator ACKs
  # the RESUME.  Without this peer every ACCEPTED verdict degrades to
  # "RESUME delivery failed" and the test reports a false MISMATCH.
  # Started BEFORE the driver, as in production.
  PRT_SESSION_ID=sm$tc ./virtual_cell > /tmp/sm_cell$tc.log 2>&1 </dev/null &
  sleep 2
  echo; echo "----- case $tc -----"
  ./t_state_machine "$MGR_PID" "$tc" > /tmp/sm_t$tc.log 2>&1
  cat /tmp/sm_t$tc.log
  sleep 1
  echo "[driver] manager state-machine lines:"
  grep -E 'SAFE STATE ACTIVATED|CLEAR observed|CLEAR ignored|RESET requested|RESET ACCEPTED|RESET REJECTED|duplicate activation|REJECTED: stale PROTECT' /tmp/sm_mgr$tc.log
  echo "[driver] expected verdict for case $tc:"
  case "$tc" in
    1) echo "  REJECTED (CLEAR A invalidated by PROTECT B)" ;;
    2) echo "  ACCEPTED (CLEAR B matches active fault)" ;;
    3) echo "  REJECTED (stale CLEAR A must not authorize)" ;;
    4) echo "  REJECTED (orphan CLEAR must not authorize)" ;;
    5) echo "  REJECTED (stale PROTECT seq 12 must not replace active 13)" ;;
    6) echo "  ACCEPTED (duplicate PROTECT ignored; CLEAR 13 matches)" ;;
    7) echo "  REJECTED (post-RESET stale PROTECT 12 rejected; high-water 13 persists)" ;;
    8) echo "  REJECTED (post-RESET duplicate PROTECT 13 rejected; high-water 13 persists)" ;;
    9) echo "  ACCEPTED (post-RESET PROTECT 14 accepted; fresh clear authorizes RESET)" ;;
  esac
  # SELF-JUDGING, evidence-based.
  # Previously this runner only PRINTED the expectation, so a genuine
  # divergence still looked like a passing run.
  #
  # The manager expresses a refused RESET in two different ways, and BOTH are
  # correct:
  #   * while latched with an unmatched/stale condition -> "RESET REJECTED"
  #   * while NOT latched (nothing to resume)          -> "already NORMAL,
  #                                                       nothing to clear"
  # The second form is why a naive grep for "RESET REJECTED" mis-scored cases
  # 7 and 8.  The property that actually matters is:
  #   (a) a stale/duplicate PROTECT never re-latches, and
  #   (b) the number of authorised RESUMEs equals the number of genuinely
  #       cleared faults.
  # NOTE: `grep -c` already prints "0" and exits 1 when there is no match, so
  # an `|| echo 0` fallback would append a SECOND zero ("0\n0") and every
  # comparison would fail.  `|| true` keeps the count as the only output.
  N_ACC=$(grep -c 'RESET ACCEPTED FINAL' /tmp/sm_mgr$tc.log 2>/dev/null || true)
  NOOP=$(grep -c 'already NORMAL, nothing to clear' /tmp/sm_mgr$tc.log 2>/dev/null || true)
  N_ACC=${N_ACC:-0}
  NOOP=${NOOP:-0}
  case "$tc" in
    2|6)   want_acc=1; want_noop=0 ;;
    7|8)   want_acc=1; want_noop=1 ;;   # first RESET authorised, second is a no-op
    9)     want_acc=2; want_noop=0 ;;
    *)     want_acc=0; want_noop=0 ;;
  esac
  # Cases 7/8 must additionally show the stale/duplicate PROTECT being refused.
  extra_ok=1
  case "$tc" in
    7) grep -q 'REJECTED: stale PROTECT' /tmp/sm_mgr$tc.log || extra_ok=0 ;;
    8) grep -q 'duplicate PROTECT ignored' /tmp/sm_mgr$tc.log || extra_ok=0 ;;
  esac
  if [ "$N_ACC" -eq "$want_acc" ] && [ "$NOOP" -eq "$want_noop" ] && [ "$extra_ok" -eq 1 ]; then
    echo "RESULT PASS case $tc: resume_acks=$N_ACC/$want_acc reset_noops=$NOOP/$want_noop refusal_logged=$extra_ok"
    SM_PASS=$((SM_PASS + 1))
  else
    echo "RESULT FAIL case $tc: resume_acks=$N_ACC/$want_acc reset_noops=$NOOP/$want_noop refusal_logged=$extra_ok"
    SM_FAIL=$((SM_FAIL + 1))
  fi
  # TEARDOWN MUST WAIT FOR THE PROCESSES TO ACTUALLY EXIT.
  #
  # `slay` only SENDS the signal; it returns while the previous case's manager and cell are still shutting down.  The next
  # iteration starts its own manager ~1 s later, so for a moment two managers and two cells exist and they share the same
  # service name and ACK channel: the incoming manager's RESUME could be answered by the OUTGOING cell.  That is what made
  # this battery fail on a DIFFERENT case each run (case 1 once, then cases 2 and 5) while passing 9/9 when run by hand -
  # a race, not product behaviour.  Wait (bounded) until no instance of either name remains before the next case starts.
  slay -f virtual_cell 2>/dev/null; slay -f safe_state_manager 2>/dev/null
  _w=0
  while [ $_w -lt 20 ]; do
    if ! pidin 2>/dev/null | grep -qE 'safe_state_manager|virtual_cell'; then break; fi
    sleep 0.2 2>/dev/null || sleep 1
    _w=$((_w + 1))
  done
  if [ $_w -ge 20 ]; then
    echo "[harness] WARNING: case $tc teardown did not converge in 4 s; forcing"
    slay -f -9 safe_state_manager 2>/dev/null; slay -f -9 virtual_cell 2>/dev/null
    sleep 1
  fi
done

# Restore the product's pre-test latch record so the battery leaves the target
# exactly as it found it (see LATCH ISOLATION above).
if [ "$HAD_LATCH" = "1" ] && [ -f /tmp/sm_initial_latch.txt ]; then
  cp /tmp/sm_initial_latch.txt "$LATCH" 2>/dev/null && echo "[harness] pre-test latch restored to $LATCH"
else
  rm -f "$LATCH" 2>/dev/null
  echo "[harness] no pre-test latch existed; left the target without a latch record"
fi

echo
echo "SM_TOTAL=$((SM_PASS + SM_FAIL)) SM_PASS=$SM_PASS SM_FAIL=$SM_FAIL"
echo "========== STATE MACHINE TESTS COMPLETE =========="
[ "${SM_FAIL:-0}" -eq 0 ] || exit 1
