#!/bin/sh
# run_host_stack.sh — build and start the HOST live SIMULATION stack (tool/host_live_stack.c), optionally with the Godot cockpit.
# HOST SIMULATION ONLY: real sorting_pipeline model + real bridge JSON; no QNX, no safe_state_manager, no physical equipment.
# usage:  tool/run_host_stack.sh                      # stack only, 127.0.0.1:7777, until Ctrl-C
#         GODOT=/path/to/godot tool/run_host_stack.sh # also open the cockpit (needs a display), auto-connected to the stack
# env:    PORT (7777)  BIND (127.0.0.1)  RUN_SECONDS (0 = until stopped)  OUT (/tmp/prt_host_stack)  CC (gcc)
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OUT:-/tmp/prt_host_stack}; PORT=${PORT:-7777}; BIND=${BIND:-127.0.0.1}; RUN_SECONDS=${RUN_SECONDS:-0}; CC=${CC:-gcc}
mkdir -p "$OUT"
"$CC" -O2 -Wall -Wextra -Wno-type-limits -pthread -I"$ROOT/tool/host_shim_bridge" -I"$ROOT/src" -Dmain=bridge_main \
      -o "$OUT/host_live_stack" "$ROOT/tool/host_live_stack.c"
echo "[run_host_stack] built $OUT/host_live_stack ; starting on $BIND:$PORT (HOST SIMULATION)"
"$OUT/host_live_stack" "$PORT" "$BIND" "$RUN_SECONDS" &
STACK=$!
trap 'kill $STACK 2>/dev/null || true' INT TERM EXIT
sleep 1
if [ -n "${GODOT:-}" ]; then
    COCKPIT_AUTOCONNECT=1 COCKPIT_HOST="$BIND" COCKPIT_PORT="$PORT" "$GODOT" --path "$ROOT/godot"
else
    echo "[run_host_stack] stack running (pid $STACK). Cockpit:  COCKPIT_AUTOCONNECT=1 COCKPIT_HOST=$BIND COCKPIT_PORT=$PORT godot --path godot"
    wait $STACK
fi
