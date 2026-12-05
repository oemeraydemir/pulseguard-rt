#!/bin/sh
# guest_run_sortflow_test.sh — run the end-to-end sorting-flow + SAFE_STOP
# freeze test on the QNX guest.
#
# Expects in /data/home/root:
#   virtual_cell, t_cell_sortflow_test
#
# Hermetic: kills any stale virtual_cell first, starts a fresh one, runs the
# harness (warmup/freeze/resume), then cleans up.  All logs go to /tmp.
set -u
H=/data/home/root
cd "$H" || exit 1

WARMUP="${1:-90000}"
FREEZE="${2:-12000}"
RESUME="${3:-40000}"

# kill stale cell
for p in $(pidin | grep -iE 'virtual_cell' | awk '{print $1}' | sort -u); do
    kill -9 "$p" 2>/dev/null
done
sleep 1
rm -f /tmp/sf_cell.log /tmp/sf_test.out

echo "[runner] starting virtual_cell"
./virtual_cell > /tmp/sf_cell.log 2>&1 &
CELL_PID=$!
sleep 3

echo "[runner] running t_cell_sortflow_test (warmup=$WARMUP freeze=$FREEZE resume=$RESUME)"
./t_cell_sortflow_test "$WARMUP" "$FREEZE" "$RESUME" > /tmp/sf_test.out 2>&1
RC=$?
echo "[runner] harness exit=$RC"

kill -9 "$CELL_PID" 2>/dev/null
sleep 1

echo "[runner] ----- cell log (tail) -----"
tail -40 /tmp/sf_cell.log

echo "[runner] DONE exit=$RC"
exit $RC
