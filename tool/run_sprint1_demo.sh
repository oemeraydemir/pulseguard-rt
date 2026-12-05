#!/usr/bin/env bash
# run_sprint1_demo.sh  —  host-side wrapper (Windows Git Bash / Linux).
# ============================================================================
# Sprint 1 demo:
#   1. Cross-compile the three processes with the QNX qcc toolchain.
#   2. Transfer the binaries + the guest runner to the QNX guest.
#   3. Run the guest runner (deterministic fault injection + RESET demo).
#   4. Print the captured execution evidence.
#
# Prereqs: QNX SDP 8.0 installed, QNX_CONFIGURATION set, SSH key auth to guest.
# Adjust QNX_* and GUEST below for your environment.

set -u

# ---- configuration -------------------------------------------------------------
QNX_BASE="${QNX_BASE:-$HOME/qnx800}"
QNX_HOST="${QNX_BASE}/host/win64/x86_64"
QNX_TARGET="${QNX_BASE}/target/qnx"
QNX_CONFIGURATION="${QNX_CONFIGURATION:-$HOME/.qnx}"
GUEST="${GUEST:-root@192.168.56.103}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export QNX_HOST QNX_TARGET QNX_CONFIGURATION
# The shell PATH must be Unix-style, even though QNX_HOST is Windows-form
# (which is what qcc itself expects).  Convert with cygpath when available.
if command -v cygpath >/dev/null 2>&1; then
  export PATH="$(cygpath -u "${QNX_HOST}/usr/bin"):$PATH"
else
  export PATH="${QNX_HOST}/usr/bin:$PATH"
fi
SSHOPTS="-i $SSH_KEY -o StrictHostKeyChecking=no"

echo "== resolving the verified build (no src/ fallback) =="
. "$ROOT/tool/deploy_env.sh"
echo "OK: deploying build $DEPLOY_STAMP."

echo "== deploying to guest $GUEST =="
scp $SSHOPTS "$DEPLOY_BIN/sensor_sim" "$DEPLOY_BIN/rt_controller" \
    "$DEPLOY_BIN/safe_state_manager" \
    "$ROOT/tool/guest_run_sprint1_demo.sh" \
    "${GUEST}:/data/home/root/" || { echo "SCP FAILED"; exit 1; }
ssh $SSHOPTS "$GUEST" "chmod +x /data/home/root/sensor_sim /data/home/root/rt_controller /data/home/root/safe_state_manager /data/home/root/guest_run_sprint1_demo.sh" || exit 1

echo "== running demo on guest =="
ssh $SSHOPTS "$GUEST" "sh /data/home/root/guest_run_sprint1_demo.sh"
echo "== demo driver exit=$? =="
