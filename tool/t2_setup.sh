#!/bin/sh
# Task 5.6 T2 setup: replace the real cell with the hung-cell harness, so the
# bridge's bounded sender-side query timeout is exercised.
slay -f virtual_cell 2>/dev/null
slay -f telemetry_bridge 2>/dev/null
sleep 2
cd /data/home/root || exit 1
./t_hung_cell > /tmp/hung.log 2>&1 </dev/null &
sleep 1
./telemetry_bridge > /tmp/bridge3.log 2>&1 </dev/null &
sleep 3
echo "=== hung log ==="
head -5 /tmp/hung.log
echo "=== bridge3 log ==="
head -6 /tmp/bridge3.log
echo "=== procs ==="
pidin | grep -E "t_hung_cell|telemetry_bridge|virtual_cell|safe_state_manager"
echo "=== done ==="
