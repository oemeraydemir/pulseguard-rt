#!/usr/bin/env bash
# run_demo.sh — build, deploy to the QNX guest and run the end-to-end demo.
# ============================================================================
# This is the host-side wrapper for the reproducible demo.  It:
#   1. Cross-compiles the three processes (via build.sh).
#   2. Transfers the binaries to the QNX guest (using ssh + cat, which is
#      more reliable than scp/sftp on this QNX target).
#   3. Writes and runs a deterministic guest-side driver script.
#   4. Prints the captured execution evidence.
#
# The guest driver exercises the full protective path:
#   normal heartbeats -> sensor dropout -> watchdog fault -> SAFE_STATE_ACTIVE
#   -> sensor resumes -> CLEAR observed (still latched) -> RESET rejected while
#   fault active -> RESET accepted after condition clears.
#
# Prereqs: QNX SDP 8.0 installed, SSH key auth to the guest (root@<guest>),
# and the guest reachable.  Configure via GUEST / SSH_KEY env vars.
#
# Environment:
#   GUEST     SSH target as root@<ip>.  If unset it is auto-discovered by
#             probing the host-only subnet for a reachable QNX guest.
#   SSH_KEY   default $HOME/.ssh/id_ed25519
#   OUT_DIR   passed through to build.sh (default codelab/bin).  Set this to
#             a writable scratch dir if the filesystem blocks writing inside
#             the project tree (e.g. OUT_DIR=/tmp/codelab_build).
# ============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/scripts"

SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSHOPTS="-i $SSH_KEY -o StrictHostKeyChecking=no"
GUEST_DIR="/data/home/root/codelab"

# ---- discover the guest address at runtime (only if not provided) -----------
if [ -z "${GUEST:-}" ]; then
  echo "GUEST not set; auto-discovering a reachable QNX guest on the host-only subnet..."
  for cand in 192.168.56.103 192.168.56.102 192.168.56.101; do
    if ssh $SSHOPTS -o ConnectTimeout=3 "root@$cand" 'true' >/dev/null 2>&1; then
      GUEST="root@$cand"
      echo "discovered guest: $GUEST"
      break
    fi
  done
  if [ -z "${GUEST:-}" ]; then
    echo "error: could not auto-discover the guest. Set GUEST=root@<ip>." >&2
    exit 1
  fi
fi
echo "using guest: $GUEST"

echo "== [1/3] building the three processes =="
"$SCRIPT_DIR/build.sh"

BIN_DIR="${OUT_DIR:-$ROOT/bin}"
if [ ! -f "$BIN_DIR/sensor_sim" ] || [ ! -f "$BIN_DIR/rt_controller" ] \
   || [ ! -f "$BIN_DIR/safe_state_manager" ]; then
  echo "error: build did not produce the three binaries in $BIN_DIR" >&2
  exit 1
fi

echo
echo "== [2/3] deploying to guest $GUEST (dir $GUEST_DIR) =="
ssh $SSHOPTS "$GUEST" "mkdir -p $GUEST_DIR"
for f in sensor_sim rt_controller safe_state_manager; do
  cat "$BIN_DIR/$f" | ssh $SSHOPTS "$GUEST" "cat > $GUEST_DIR/$f"
done
ssh $SSHOPTS "$GUEST" "chmod +x $GUEST_DIR/sensor_sim \
  $GUEST_DIR/rt_controller $GUEST_DIR/safe_state_manager"

echo
echo "== [3/3] running the demo on the guest =="

# Write the deterministic guest-side driver script.
ssh $SSHOPTS "$GUEST" "cat > $GUEST_DIR/guest_run.sh" <<'EOF'
#!/bin/sh
# guest_run.sh — runs ON the QNX guest.  Deterministic scenario.
# NOTE: the QNX shell sleeps reliably in WHOLE seconds, so all delays are
# integer seconds.  Timing is anchored to the SSH clock:
#   manager at T0; controller at T0+1; sensor at T0+2 (its own t=0).
# Sensor schedule (t relative to sensor start):
#   -f 1500 : dropout at t=1500ms  -> wall T0+3.5
#   -r 4000 : resume  at t=4000ms  -> wall T0+6.0
#   -d 6000 : end     at t=6000ms  -> wall T0+8.0
# Watchdog latches ~150ms after dropout (~T0+3.65); condition clears shortly
# after resume (~T0+6.1).
#   RESET #1 at wall T0+5  (fault still active) -> expect REJECTED
#   RESET #2 at wall T0+7  (condition clear)     -> expect ACCEPTED

cd /data/home/root/codelab || exit 1

cleanup_before_scenario() {
    slay -f sensor_sim 2>/dev/null
    slay -f rt_controller 2>/dev/null
    slay -f safe_state_manager 2>/dev/null
    sleep 1
    echo "[driver] /dev/name/local after cleanup:"
    ls -1 /dev/name/local/ 2>/dev/null || echo "  (empty)"
}

echo "========== CODELAB DEMO — missed-heartbeat fault path =========="
cleanup_before_scenario

rm -f /tmp/cl_*.log
./safe_state_manager > /tmp/cl_safe.log 2>&1 </dev/null &
SAFE_PID=$!
sleep 1
./rt_controller > /tmp/cl_ctl.log 2>&1 </dev/null &
CTL_PID=$!
sleep 1
./sensor_sim -f 1500 -r 4000 -d 6000 > /tmp/cl_sim.log 2>&1 </dev/null &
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

echo; echo "----- [sim] log -----"; cat /tmp/cl_sim.log
echo; echo "----- [ctl] log -----"; cat /tmp/cl_ctl.log
echo; echo "----- [safe] log -----"; cat /tmp/cl_safe.log
echo; echo "========== DEMO COMPLETE =========="
EOF

ssh $SSHOPTS "$GUEST" "sh $GUEST_DIR/guest_run.sh"
echo "== demo driver exit=$? =="
