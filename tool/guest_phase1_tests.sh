#!/bin/sh
# guest_phase1_tests.sh — Phase 1 regression battery (runs on the QNX guest).
# =============================================================================
# Covers the new lifecycle + fault-resilience behaviors:
#   T1 lifecycle: up -> status(5) -> duplicate refusal -> down -> up(restart)
#   T2 normal operation (controller sees heartbeats, manager armed)
#   T3 recovery + second-fault protection (dropout recovery, then OOB must
#      re-activate the manager — proves the controller re-arms after recovery)
#   T4 manager-restart-during-active-fault: the restarted manager stays
#      PROTECTIVE and controller/manager converge on ONE fault sequence id
#      (no silent NORMAL, no stale PROTECT rejected forever)
# Usage: sh guest_phase1_tests.sh   (from /data/home/root)
# Prints PASS/FAIL per test.  Non-zero exit on any failure.

DIR=/data/home/root
cd "$DIR" || exit 2
PASS=0; FAIL=0
note() { printf "%-60s" "$1"; }

chk() { # chk <cond_string_result> <label>
    if [ "$1" = "1" ]; then PASS=$((PASS+1)); echo "PASS - $2";
    else FAIL=$((FAIL+1)); echo "FAIL - $2"; fi
}

# ---- helper: run a scratch base (manager/ctl/cell/bridge) for scenarios ----
scratch_up() {
    sh pulseguard_ctl.sh down >/dev/null 2>&1
    rm -f /tmp/p1_*.log
    ./safe_state_manager  > /tmp/p1_safe.log  2>&1 </dev/null &
    ./rt_controller       > /tmp/p1_ctl.log   2>&1 </dev/null &
    ./virtual_cell        > /tmp/p1_cell.log  2>&1 </dev/null &
    ./telemetry_bridge    > /tmp/p1_bridge.log 2>&1 </dev/null &
    sleep 2
}
scratch_down() {
    slay -f sensor_sim rt_controller safe_state_manager virtual_cell telemetry_bridge 2>/dev/null
    sleep 1
}
SPID() { pidin 2>/dev/null | awk "/\.\/safe_state_manager/{print \$1}" | head -1; }

# =============================================================================
note "T1 lifecycle up"
sh pulseguard_ctl.sh up >/dev/null 2>&1
up_rc=$?
up_n=$(sh pulseguard_ctl.sh status 2>/dev/null | grep -cE "pid=")
chk "$([ "$up_rc" = 0 ] && [ "$up_n" = 5 ] && echo 1 || echo 0)" "lifecycle up starts 5 processes (rc=$up_rc, n=$up_n)"

note "T1 duplicate refusal"
sh pulseguard_ctl.sh up >/dev/null 2>&1
dup_rc=$?
chk "$([ "$dup_rc" != 0 ] && echo 1 || echo 0)" "duplicate 'up' refused (rc=$dup_rc)"

note "T1 down"
sh pulseguard_ctl.sh down >/dev/null 2>&1
left=$(pidin 2>/dev/null | grep -cE "sensor_sim|rt_controller|safe_state_manager|virtual_cell|telemetry_bridge")
chk "$([ "$left" = 0 ] && echo 1 || echo 0)" "down leaves no project processes (left=$left)"

# =============================================================================
note "T2 normal operation"
scratch_up
./sensor_sim -d 10000 > /tmp/p1_sim.log 2>&1 </dev/null &
sleep 3
# The controller deliberately rate-limits "hb ok" to one line per second
# (CTL_HB_LOG_PERIOD_MS), so a 5 s window yields ~4 log lines while the real
# 50 ms heartbeat sequence is already past 40. Counting log lines here was a
# stale expectation: it measured log throttling, not heartbeat flow. Assert the
# highest observed sequence and the absence of rejects instead; the sequence is
# written by the receiver for every accepted beat in the same log line.
hb=$(grep -o "hb ok seq=[0-9]*" /tmp/p1_ctl.log | sed 's/.*seq=//' | sort -n | tail -1)
[ -n "$hb" ] || hb=0
rejected=$(grep -c "reject heartbeat" /tmp/p1_ctl.log)
armed=$(grep -c "state machine armed" /tmp/p1_safe.log)
scratch_down
chk "$([ "$hb" -ge 20 ] && [ "$rejected" = 0 ] && [ "$armed" = 1 ] && echo 1 || echo 0)" \
  "normal: heartbeat seq=$hb (>=20), rejects=$rejected, manager armed=$armed"

# =============================================================================
note "T3 recovery + second-fault (OOB) protection"
scratch_up
rm -f /tmp/p1_sim.log
./sensor_sim -f 2000 -r 6000 -o 12000 -d 20000 > /tmp/p1_sim.log 2>&1 </dev/null &
sleep 3
SP=$(SPID)
kill -USR1 "$SP" 2>/dev/null       # RESET while active -> expected rejected
sleep 4
kill -USR1 "$SP" 2>/dev/null       # RESET after dropout recovery -> accepted
sleep 3
sleep 4                            # allow OOB (t=12000) to fire + re-latch
act=$(grep -c "SAFE STATE ACTIVATED" /tmp/p1_safe.log)
oob_act=$(grep -c "OUT_OF_BOUNDS_SENSOR" /tmp/p1_safe.log)
rec_clear=$(grep -c "recovery confirmed" /tmp/p1_ctl.log)
scratch_down
chk "$([ "$act" -ge 2 ] && [ "$oob_act" -ge 1 ] && [ "$rec_clear" -ge 1 ] && echo 1 || echo 0)" \
  "second fault after recovery re-protects (activations=$act, OOB activ=$oob_act, controller re-arm=$rec_clear)"

# =============================================================================
note "T4 manager-restart during active fault re-sync"
scratch_up
./sensor_sim -f 2000 -d 15000 > /tmp/p1_sim.log 2>&1 </dev/null &
sleep 3
slay -f safe_state_manager
sleep 1
./safe_state_manager > /tmp/p1_safe2.log 2>&1 </dev/null &
sleep 3
# A restarted manager loads the persistent protective latch before it starts its
# session.  In that case it prints "PROTECTIVE STATE INHERITED ... staying in
# SAFE_STATE_ACTIVE" instead of a fresh "SAFE STATE ACTIVATED": the safety
# property (no silent NORMAL after restart) is the same, and this is the
# designed behaviour of the persistent latch, not a missing re-latch.
# Count BOTH proofs of an active protective authority; never count a mere
# "state machine armed" line, which is printed in either case.
#
# 2026-12-02 defect fix: latch inheritance ALONE is not enough.  The earlier
# run showed four PROTECT(reconcile) pulses with seq 1 rejected forever against
# an inherited high-water seq 2 — safe, but never converged.  The controller now
# adopts/rebases to the manager high-water and emits an explicit
# "manager sequence converged (SAFE_STATE_ACTIVE, fault seq=N)" when a bounded
# query confirms the SAME episode id on both sides.  T4 therefore requires:
#   protective authority present AND convergence observed AND no stale reject.
# A reconcile re-send is informational: after the fix convergence may need no
# re-send at all, so requiring rc_pushed>0 would reward the old defect.
fresh_act=$(grep -c "SAFE STATE ACTIVATED" /tmp/p1_safe2.log)
inherited=$(grep -c "PROTECTIVE STATE INHERITED.*staying in SAFE_STATE_ACTIVE" /tmp/p1_safe2.log)
safe_active=$((fresh_act + inherited))
converged=$(grep -c "manager sequence converged" /tmp/p1_ctl.log)
stale_reject=$(grep -c "REJECTED: stale PROTECT" /tmp/p1_safe2.log)
rc_pushed=$(grep -c "PROTECT(reconcile" /tmp/p1_ctl.log)
rebased=$(grep -c "fault_seq rebased" /tmp/p1_ctl.log)
scratch_down
chk "$([ "$safe_active" -ge 1 ] && [ "$converged" -ge 1 ] && [ "$stale_reject" = 0 ] && echo 1 || echo 0)" \
  "manager restart latched AND sequence converged (fresh=$fresh_act inherited=$inherited, converged=$converged, stale-reject=$stale_reject, reconcile-push=$rc_pushed, rebased=$rebased)"

# =============================================================================
echo
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
