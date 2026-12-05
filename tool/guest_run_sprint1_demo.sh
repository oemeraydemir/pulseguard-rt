#!/bin/sh
# guest_run_sprint1_demo.sh  —  runs ON the QNX guest.
# ============================================================================
# Sprint 1 demo orchestration (deterministic).  NOTE: the QNX shell sleeps
# reliably in WHOLE seconds, so all delays below are integer seconds.
#
#   Scenario 1 : sensor dropout fault (missed heartbeats) -> safe state
#                -> sensor resumes -> still latched -> RESET rejected while
#                fault active, then RESET accepted after condition clears.
#   Scenario 2 : out-of-bounds sensor value fault -> safe state -> resume.
#
# Explicit RESET is delivered as SIGUSR1 to safe_state_manager (an existing
# QNX command-line mechanism).  Timing is anchored to the SSH clock:
#   manager at T0; controller at T0+1; sensor at T0+2 (its own t=0).
#
# Scenario 1 sensor schedule (t relative to sensor start):
#   -f 1500 : dropout at t=1500ms  -> wall T0+3.5
#   -r 4000 : resume  at t=4000ms  -> wall T0+6.0
#   -d 6000 : end     at t=6000ms  -> wall T0+8.0
# Watchdog latches ~150ms after dropout (~T0+3.65); condition clears shortly
# after resume (~T0+6.1).
#   RESET #1 sent at wall T0+5  (fault still active) -> expect REJECTED
#   RESET #2 sent at wall T0+7  (condition clear)     -> expect ACCEPTED

cd /data/home/root || exit 1

# hermetic cleanup: make sure no stale PulseGuard processes or named channels
# survive from a previous run (a stray safe_state_manager/controller would
# otherwise receive/emit pulses that pollute this run's logs).
cleanup_before_scenario() {
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    sleep 1
    echo "[driver] /dev/name/local after cleanup:"
    ls -1 /dev/name/local/ 2>/dev/null || echo "  (empty)"
}

echo "========== SPRINT 1 DEMO — Scenario 1 (missed-heartbeat fault) =========="
cleanup_before_scenario

rm -f /tmp/s1_*.log
./safe_state_manager > /tmp/s1_safe.log 2>&1 </dev/null &
SAFE_PID=$!
sleep 1
./rt_controller > /tmp/s1_ctl.log 2>&1 </dev/null &
CTL_PID=$!
sleep 1
./sensor_sim -f 1500 -r 4000 -d 6000 > /tmp/s1_sim.log 2>&1 </dev/null &
SIM_PID=$!
echo "[driver] processes started: safe=$SAFE_PID ctl=$CTL_PID sim=$SIM_PID"

sleep 3      # wall T0+5 -> fault active (latched ~T0+3.65, resume at T0+6)
echo "[driver] sending RESET #1 (fault active) -> expect REJECTED"
kill -USR1 "$SAFE_PID"

sleep 2      # wall T0+7 -> sensor resumed (T0+6), condition cleared
echo "[driver] sending RESET #2 (condition clear) -> expect ACCEPTED"
kill -USR1 "$SAFE_PID"

sleep 1      # wall T0+8 -> sensor natural end; clean up
slay -f sensor_sim 2>/dev/null
slay -f rt_controller 2>/dev/null
slay -f safe_state_manager 2>/dev/null

echo; echo "----- [sim] log -----"; cat /tmp/s1_sim.log
echo; echo "----- [ctl] log -----"; cat /tmp/s1_ctl.log
echo; echo "----- [safe] log -----"; cat /tmp/s1_safe.log

echo
echo "========== SPRINT 1 DEMO — Scenario 2 (out-of-bounds fault) =========="
cleanup_before_scenario

rm -f /tmp/s2_*.log
./safe_state_manager > /tmp/s2_safe.log 2>&1 </dev/null &
SAFE_PID=$!
sleep 1
./rt_controller > /tmp/s2_ctl.log 2>&1 </dev/null &
CTL_PID=$!
sleep 1
# sensor: normal until t=1200ms, then OOB value until t=3500ms, then resume, stop at 5000ms
./sensor_sim -o 1200 -r 3500 -d 5000 > /tmp/s2_sim.log 2>&1 </dev/null &
SIM_PID=$!
echo "[driver] processes started: safe=$SAFE_PID ctl=$CTL_PID sim=$SIM_PID"
sleep 5      # let OOB fault activate, then sensor resume + clear
slay -f sensor_sim 2>/dev/null
slay -f rt_controller 2>/dev/null
slay -f safe_state_manager 2>/dev/null
echo; echo "----- [sim] log -----"; cat /tmp/s2_sim.log
echo; echo "----- [ctl] log -----"; cat /tmp/s2_ctl.log
echo; echo "----- [safe] log -----"; cat /tmp/s2_safe.log

echo
echo "========== SPRINT 1.5 DEMO — Scenario 3 (manager UNAVAILABLE) =========="
cleanup_before_scenario

rm -f /tmp/s3_*.log
# NOTE: safe_state_manager is deliberately NOT started in this scenario.
./rt_controller > /tmp/s3_ctl.log 2>&1 </dev/null &
CTL_PID=$!
sleep 1
./sensor_sim -f 1000 -r 3000 -d 4000 > /tmp/s3_sim.log 2>&1 </dev/null &
SIM_PID=$!
echo "[driver] started ctl=$CTL_PID sim=$SIM_PID (safe_state_manager intentionally absent)"
sleep 4    # enough for dropout fault -> notify failure -> local latch; then recovery
slay -f sensor_sim 2>/dev/null
slay -f rt_controller 2>/dev/null
echo; echo "----- [sim] log -----"; cat /tmp/s3_sim.log
echo; echo "----- [ctl] log -----"; cat /tmp/s3_ctl.log
echo
echo "(safe_state_manager was NOT started in Scenario 3, so no [safe] log exists."
echo " The goal: prove the controller detects the fault, fails its notify, latches"
echo " independently, and does NOT return to normal after the sensor recovers.)"
echo "========== DEMO COMPLETE =========="
