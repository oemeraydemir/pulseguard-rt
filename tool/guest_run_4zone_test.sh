#!/bin/sh
# guest_run_4zone_test.sh — run the read-only four-zone QNX runtime harness.
#
# Expects in /data/home/root:
#   virtual_cell, t_cell_4zone_test
#
# Hermetic: kills any stale virtual_cell first, starts a fresh one, runs the
# observer harness (read-only), then cleans up.  Logs go to /tmp.
set -u
H=/data/home/root
cd "$H" || exit 1

DUR="${1:-180000}"
POLL="${2:-200}"

# kill stale cell
for p in $(pidin | grep -iE 'virtual_cell' | awk '{print $1}' | sort -u); do
    kill -9 "$p" 2>/dev/null
done
sleep 1
rm -f /tmp/4z_cell.log /tmp/4z_test.out

echo "[runner] starting virtual_cell"
./virtual_cell > /tmp/4z_cell.log 2>&1 &
CELL_PID=$!
sleep 3

echo "[runner] running t_cell_4zone_test (dur=$DUR poll=$POLL)"
./t_cell_4zone_test "$DUR" "$POLL" > /tmp/4z_test.out 2>&1
RC=$?
echo "[runner] harness exit=$RC"

kill -9 "$CELL_PID" 2>/dev/null
sleep 1

echo "[runner] ----- cell log (tail) -----"
tail -30 /tmp/4z_cell.log

echo "[runner] DONE exit=$RC"
exit $RC
