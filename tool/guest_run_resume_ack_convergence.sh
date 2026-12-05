#!/bin/sh
# guest_run_resume_ack_convergence.sh — runs ON the QNX guest.  RESUME-ACK convergence (Option A) against the REAL virtual_cell.
# ============================================================================
# Scenario (real cell, real manager): PROTECT -> CLEAR -> RESET with `virtual_cell -d R` (SIMULATED fault injection: the cell APPLIES the RESUME to
# its plant model and DROPS the RESUME ACK).  Two manager binaries are exercised:
#   ./safe_state_manager         DEFAULT build           -> original behaviour (manager latched, cell running: the divergence)
#   ./safe_state_manager_optA    -DPRT_REASSERT_STOP_ON_REJECTED_RESET -> exactly one reasserted SAFE_STOP
# Every verdict is judged from BOTH logs (manager side AND cell side); nothing is judged from an expectation text.
# The feature flag is evidenced from the DEPLOYED BINARY (its one-shot log string), never inferred from the source.
# NOT covered here (needs a precise timing window or a second driver): RESET-while-reasserted-STOP-pending, reasserted-STOP ACK lost, ACK abuse,
# controller/manager restart.  Those are covered ONLY by the host MOCK test (tool/t_manager_reassert.c) and are NOT real-cell evidence.
# ============================================================================
cd /data/home/root || exit 1
FAILS=0; CHECKS=0
ok()  { CHECKS=$((CHECKS + 1)); echo "  ok:   $1"; }
bad() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); echo "  FAIL: $1"; }
cnt() { n=$(grep -c "$1" "$2" 2>/dev/null || true); echo "${n:-0}"; }       # grep -c already prints 0: never `|| echo 0`
eq()  { if [ "$1" -eq "$2" ]; then ok "$3 ($1)"; else bad "$3 (got $1, want $2)"; fi; }
STRING='one-shot, attempt recorded before send'

echo "========== RESUME-ACK CONVERGENCE (real virtual_cell -d R) =========="
slay -f virtual_cell 2>/dev/null; slay -f safe_state_manager 2>/dev/null; slay -f safe_state_manager_optA 2>/dev/null; sleep 1
# Preserve the pre-test product latch, then start from a known NORMAL state.
# The original record is restored after both variants (below).
LATCH=/data/home/root/prt_protective_latch.txt
HAD_INITIAL_LATCH=0
if [ -f "$LATCH" ]; then
  cp "$LATCH" /tmp/ra_initial_latch.txt 2>/dev/null || true
  HAD_INITIAL_LATCH=1
  rm -f "$LATCH"
  echo "pre-test latch preserved to /tmp/ra_initial_latch.txt and cleared"
fi

echo "-- deployed-binary feature evidence"
eq "$(cnt "$STRING" ./safe_state_manager)"      0 "DEFAULT binary does NOT contain the Option A reassertion string"
if [ "$(cnt "$STRING" ./safe_state_manager_optA)" -ge 1 ]; then ok "Option A binary contains the reassertion string (feature compiled in)"; else bad "Option A binary lacks the reassertion string"; fi

run_variant() {   # $1 = label  $2 = manager binary  $3 = want_reassert (0|1)
  L=$1; BIN=$2; WANT=$3
  rm -f /tmp/ra_${L}_mgr.log /tmp/ra_${L}_cell.log /tmp/ra_${L}_drv.log
  echo; echo "----- variant $L ($BIN) -----"
  # Each variant must start from NORMAL.  The DEFAULT variant intentionally
  # leaves a persisted protective latch; without clearing it, the optA variant
  # starts with PROTECTIVE STATE INHERITED (activated=0, no fresh RESUME), so
  # the "fresh fault" preconditions below would be judged against the wrong
  # state.  Preserve the record before clearing it (evidence, not deletion).
  LATCH=/data/home/root/prt_protective_latch.txt
  if [ -f "$LATCH" ]; then
    cp "$LATCH" /tmp/ra_${L}_latch_before.txt 2>/dev/null || true
    rm -f "$LATCH"
    echo "  latch: preserved to /tmp/ra_${L}_latch_before.txt and cleared for a fresh-fault variant"
  else
    echo "  latch: none present at variant start (fresh)"
  fi
  ./$BIN > /tmp/ra_${L}_mgr.log 2>&1 </dev/null &
  MGR_PID=$!
  sleep 1
  PRT_SESSION_ID=ra_$L ./virtual_cell -d R > /tmp/ra_${L}_cell.log 2>&1 </dev/null &
  CELL_PID=$!
  sleep 2
  ./t_state_machine "$MGR_PID" 2 > /tmp/ra_${L}_drv.log 2>&1          # case 2: PROTECT, matching CLEAR, RESET
  sleep 4                                                             # > RESUME-ACK deadline, + time for a (wrongly) repeated reassertion
  S1_STOP=$(cnt 'SIMULATED SAFE_STOP from state' /tmp/ra_${L}_cell.log)
  S1_REA=$(cnt 'REASSERT SAFE_STOP' /tmp/ra_${L}_mgr.log)
  sleep 4                                                             # second observation point: counts must NOT have moved (bounded, no retry)
  M=/tmp/ra_${L}_mgr.log; C=/tmp/ra_${L}_cell.log
  N_REJ=$(cnt 'RESET REJECTED: RESUME ACK timeout' $M)
  N_REA=$(cnt 'REASSERT SAFE_STOP' $M)
  N_FIN=$(cnt 'RESET ACCEPTED FINAL' $M)
  N_BLK=$(cnt 'RESET BLOCKED' $M)
  N_ACT=$(cnt 'SAFE STATE ACTIVATED' $M)
  C_STOP=$(cnt 'SIMULATED SAFE_STOP from state' $C)
  C_RES=$(( $(cnt 'SIMULATED RESUME from state' $C) + $(cnt 'RESUME already applied before this scan' $C) ))
  C_DROP=$(cnt 'dropping ACK for' $C)
  echo "  manager: activated=$N_ACT reset_rejected_timeout=$N_REJ reassert=$N_REA reset_blocked=$N_BLK reset_accepted_final=$N_FIN"
  echo "  cell:    safe_stop_applied=$C_STOP resume_applied=$C_RES ack_dropped=$C_DROP"
  eq "$N_ACT" 1 "[$L] manager: one SAFE STATE episode (latched)"
  eq "$C_RES" 1 "[$L] cell: the RESUME WAS applied to the plant model (the divergence precondition)"
  eq "$C_DROP" 1 "[$L] cell: exactly one ACK dropped by fault injection (-d R)"
  eq "$N_REJ" 1 "[$L] manager: RESET rejected on RESUME-ACK timeout"
  eq "$N_FIN" 0 "[$L] manager: no RESET ACCEPTED FINAL (no fabricated ACK, never back to NORMAL)"
  eq "$N_BLK" 0 "[$L] manager: no RESET BLOCKED (no second RESET was issued in this scenario)"
  if [ "$WANT" -eq 1 ]; then
    eq "$N_REA" 1 "[$L] manager: exactly ONE reassertion"
    eq "$C_STOP" 2 "[$L] cell: SAFE_STOP applied twice (initial + one reasserted): the plant is stopped again"
  else
    eq "$N_REA" 0 "[$L] manager: no reassertion (feature off)"
    eq "$C_STOP" 1 "[$L] cell: SAFE_STOP applied once; plant left RUNNING while the manager is latched (the original divergence)"
  fi
  eq "$S1_REA" "$N_REA" "[$L] bounded: reassertion count unchanged between the two observation points"
  eq "$S1_STOP" "$C_STOP" "[$L] bounded: cell SAFE_STOP count unchanged between the two observation points"
  slay -f virtual_cell 2>/dev/null; slay -f $BIN 2>/dev/null; sleep 1
}
run_variant default safe_state_manager 0
run_variant optA    safe_state_manager_optA 1

# Restore the pre-test product latch exactly as it was (the variants' own
# latch records remain under /tmp/ra_*_latch_before.txt for inspection).
if [ "$HAD_INITIAL_LATCH" = 1 ] && [ -f /tmp/ra_initial_latch.txt ]; then
  cp /tmp/ra_initial_latch.txt "$LATCH"
  echo "pre-test latch restored from /tmp/ra_initial_latch.txt"
else
  rm -f "$LATCH"
  echo "no pre-test latch existed; left none behind"
fi

LEFT=$(pidin ar 2>/dev/null | grep -c 'safe_state_manager\|virtual_cell' || true)
eq "${LEFT:-0}" 0 "no leftover manager/cell processes"
echo; echo "CONVERGENCE_CHECKS=$CHECKS CONVERGENCE_FAIL=$FAILS"
echo "========== RESUME-ACK CONVERGENCE COMPLETE =========="
[ "$FAILS" -eq 0 ] || exit 1
