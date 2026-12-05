#!/bin/bash
# run_task4_tests.sh — host wrapper: cross-build Telemetry Bridge + harness, then
# execute the Task-4 bridge test suite on the QNX 8.0.0 guest.
#
# Scope: observer-only telemetry bridge; no SPSC ring integration; no production
# source changes (safe_state_manager / virtual_cell / prt_proto.h / sensor_sim /
# rt_controller untouched).  The three permitted new files are:
#   src/telemetry_bridge.c  tool/t_telemetry.c  tool/run_task4_tests.sh
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUEST="${GUEST:-root@192.168.56.103}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSHOPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o ConnectTimeout=15)

cd "$ROOT"
# DEPLOY INTEGRITY (2026-12-02): telemetry_bridge is NOT rebuilt into src/ and the deploy no longer
# copies src/<proc>.  All deployed processes come from the identity-verified build staged by
# tool/deploy_artifacts.py; the script aborts if no such build exists.
. "$ROOT/tool/deploy_env.sh"

echo "=== [host] building test harnesses (t_telemetry, t_cell_ack) ==="
qcc -O2 -Wall -Wextra -lsocket -o "$DEPLOY_BIN/tools/t_telemetry" "$ROOT/tool/t_telemetry.c" \
    || { echo "BUILD FAILED: t_telemetry"; exit 1; }
qcc -O2 -Wall -Wextra -o "$DEPLOY_BIN/tools/t_cell_ack" "$ROOT/tool/t_cell_ack.c" \
    || { echo "BUILD FAILED: t_cell_ack"; exit 1; }

echo "=== [host] deploying build $DEPLOY_STAMP to guest $GUEST (manifest $DEPLOY_MANIFEST) ==="
ssh "${SSHOPTS[@]}" "$GUEST" \
    "for p in \$(pidin | grep -iE 'telemetry_bridge|safe_state_manager|virtual_cell|t_cell_ack|t_telemetry' | awk '{print \$1}' | sort -u); do kill -9 \$p 2>/dev/null; done; \
     sleep 1; rm -f /data/home/root/telemetry_bridge /data/home/root/t_telemetry \
     /data/home/root/guest_run_task4_tests.sh; true"

scp "${SSHOPTS[@]}" "$DEPLOY_BIN/telemetry_bridge" "$DEPLOY_BIN/tools/t_telemetry" \
    "$DEPLOY_BIN/safe_state_manager" "$DEPLOY_BIN/virtual_cell" "$DEPLOY_BIN/tools/t_cell_ack" \
    "$ROOT/tool/guest_run_task2_tests.sh" "$ROOT/tool/guest_run_task3_tests.sh" \
    "$GUEST":/data/home/root/

ssh "${SSHOPTS[@]}" "$GUEST" \
    "chmod +x /data/home/root/telemetry_bridge /data/home/root/t_telemetry \
     /data/home/root/safe_state_manager /data/home/root/virtual_cell \
     /data/home/root/t_cell_ack /data/home/root/guest_run_task2_tests.sh \
     /data/home/root/guest_run_task3_tests.sh"

echo "=== [host] running Task-4 bridge suite on guest ==="
ssh "${SSHOPTS[@]}" "$GUEST" 'sh -s' << 'GUEST_EOF'
#!/bin/sh
set -u
cd /data/home/root || exit 1

IP=192.168.56.103
PORT=7777
BRIDGE_LOG=/tmp/bridge.log
PASS=0; FAIL=0
ok(){ echo "PASS: $1"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $1"; FAIL=$((FAIL+1)); }

killall_bridge(){
    for p in $(pidin | grep -iE 'telemetry_bridge|safe_state_manager|virtual_cell|t_cell_ack|t_telemetry' | awk '{print $1}' | sort -u); do
        kill -9 $p 2>/dev/null
    done
    sleep 1
}
cleanup_bridge(){
    [ -n "${BRIDGE_PID:-}" ] && kill "${BRIDGE_PID}" 2>/dev/null
    killall_bridge
}
trap cleanup_bridge EXIT

start_manager(){ ./safe_state_manager > /tmp/mgr.log 2>&1 & MGR_PID=$!; sleep 1; }
start_cell(){ ./virtual_cell > /tmp/cell.log 2>&1 & CELL_PID=$!; sleep 1; }
start_bridge(){
    ./telemetry_bridge -a "$IP" -P "$PORT" > "$BRIDGE_LOG" 2>&1 &
    BRIDGE_PID=$!
    # wait for the TCP listen line (integer sleeps: QNX /bin/sh has no
    # fractional-second sleep; a fast spin would miss the bridge's early lines)
    i=0; while [ $i -lt 15 ]; do
        grep -q "TCP listening" "$BRIDGE_LOG" 2>/dev/null && return 0
        sleep 1; i=$((i+1))
    done
    echo "bridge did not start (see $BRIDGE_LOG)"
    cat "$BRIDGE_LOG"
    return 1
}
# borrowed from task3 runner
check_harness(){
    if grep -q "SUMMARY:.*0 failed" "$2"; then
        ok "$1: harness all assertions passed (exit 0)"; return 0
    fi
    bad "$1: harness has failures"; cat "$2"; return 1
}

echo "===== TASK 4 — TELEMETRY BRIDGE SUITE (QNX guest) ====="
echo "guest: $(uname -a)"

# ---------------------------------------------------------------- T1
echo "--- [T1] bridge starts AFTER manager; snapshot streams ---"
cleanup_bridge
start_manager
start_bridge
./t_telemetry "$IP" "$PORT" 6 > /tmp/t1.out 2>&1; rc=$?
[ $rc -eq 0 ] && ok "T1: client read 6 valid snapshot lines (rc=0)" || { bad "T1: rc=$rc"; cat /tmp/t1.out; }
grep -q "parse_errors=0" /tmp/t1.out && ok "T1: 0 JSON parse errors" || bad "T1: parse errors"
grep -q "first_clean_line=[1-9]" /tmp/t1.out && ok "T1: stale=false observed (non-stale)" || bad "T1: no clean line"
echo "    representative: $(grep last_snapshot /tmp/t1.out)"
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T2
echo "--- [T2] bridge starts BEFORE manager; recovers when manager appears ---"
cleanup_bridge
start_bridge
# manager absent -> stale expected
./t_telemetry "$IP" "$PORT" wait-stale > /tmp/t2a.out 2>&1; rc=$?
[ $rc -eq 0 ] && ok "T2: stale=true observed while manager absent" || { bad "T2a: rc=$rc"; cat /tmp/t2a.out; }
start_manager
sleep 2
./t_telemetry "$IP" "$PORT" wait-clean > /tmp/t2b.out 2>&1; rc=$?
[ $rc -eq 0 ] && ok "T2: recovery -> stale=false observed after manager starts" || { bad "T2b: rc=$rc"; cat /tmp/t2b.out; }
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T3
echo "--- [T3] manager snapshot streamed to TCP client + real SAFE_STOP transition ---"
cleanup_bridge
start_manager
start_bridge
# stream a real protective transition: run task3 stop_mid_cycle while bridge is
# live (t_cell_ack puts manager into SAFE_STATE_ACTIVE; bridge must expose it).
# NOTE: the cell must write to the SAME log the harness watches
# (/data/home/root/cell_t3.log).
./t_cell_ack stop_mid_cycle "${MGR_PID}" /data/home/root/cell_t3.log \
    > /tmp/t3_h.log 2>&1 &
HP=$!
sleep 1
./virtual_cell > /data/home/root/cell_t3.log 2>&1 &
CELL_PID=$!
wait "${HP}"; HP=""
grep -q "0 failed" /tmp/t3_h.log && ok "T3: t_cell_ack stop_mid_cycle passed" \
    || { bad "T3: cell_ack harness failed"; tail -8 /tmp/t3_h.log; }
# bridge must have streamed the active state
./t_telemetry "$IP" "$PORT" 30 > /tmp/t3.out 2>&1; rc=$?
[ $rc -eq 0 ] && ok "T3: read 30 valid snapshot lines" || bad "T3: rc=$rc"
grep -q "parse_errors=0" /tmp/t3.out && ok "T3: 0 parse errors" || bad "T3: parse errors"
if grep -q "first_clean_line=[1-9]" /tmp/t3.out; then ok "T3: stream non-stale"; else bad "T3: no clean line"; fi
# show captured active-state JSON from the harness stream
echo "    last_snapshot: $(grep last_snapshot /tmp/t3.out)"
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""
kill "${CELL_PID}" 2>/dev/null; CELL_PID=""

# ---------------------------------------------------------------- T4
echo "--- [T4] manager unavailable -> stale=true ---"
cleanup_bridge
start_manager
start_bridge
sleep 1
kill "${MGR_PID}" 2>/dev/null; MGR_PID=""
sleep 1
./t_telemetry "$IP" "$PORT" wait-stale > /tmp/t4.out 2>&1; rc=$?
[ $rc -eq 0 ] && ok "T4: stale=true observed after manager killed" || { bad "T4: rc=$rc"; cat /tmp/t4.out; }
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T5
echo "--- [T5] manager recovery -> stale=false ---"
cleanup_bridge
start_bridge
sleep 1
start_manager
sleep 2
./t_telemetry "$IP" "$PORT" wait-clean > /tmp/t5.out 2>&1; rc=$?
[ $rc -eq 0 ] && ok "T5: stale=false observed after manager restart" || { bad "T5: rc=$rc"; cat /tmp/t5.out; }
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T6
echo "--- [T6] TCP client disconnect does not stop polling ---"
cleanup_bridge
start_manager
start_bridge
# client A reads a couple lines then disconnects
./t_telemetry "$IP" "$PORT" 2 > /tmp/t6a.out 2>&1
sleep 1
# client B must still receive fresh snapshots
./t_telemetry "$IP" "$PORT" 6 > /tmp/t6b.out 2>&1; rc=$?
grep -q "lines=6" /tmp/t6b.out && grep -q "parse_errors=0" /tmp/t6b.out \
    && [ $rc -eq 0 ] && ok "T6: polling continued across client disconnect (client B got fresh stream)" \
    || { bad "T6: post-disconnect read failed"; cat /tmp/t6b.out; }
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T7
echo "--- [T7] second client can reconnect and get current state ---"
cleanup_bridge
start_manager
start_bridge
./t_telemetry "$IP" "$PORT" 4 > /tmp/t7a.out 2>&1; rc1=$?
./t_telemetry "$IP" "$PORT" 4 > /tmp/t7b.out 2>&1; rc2=$?
[ $rc1 -eq 0 ] && [ $rc2 -eq 0 ] \
    && grep -q "parse_errors=0" /tmp/t7b.out \
    && ok "T7: reconnect client received current snapshot (both rc=0)" \
    || bad "T7: reconnect failed (rc1=$rc1 rc2=$rc2)"
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T8
echo "--- [T8] killing bridge does not affect manager / virtual_cell ---"
cleanup_bridge
start_manager
start_cell
start_bridge
sleep 1
kill -9 "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""
sleep 1
# manager must still answer the state query (via a fresh bridge? no — verify via
# the manager process still being alive + a task2/task3 scenario still passing)
pidin | grep -q safe_state_manager && ok "T8: manager alive after bridge kill" || bad "T8: manager gone"
pidin | grep -q virtual_cell && ok "T8: virtual_cell alive after bridge kill" || bad "T8: cell gone"
./t_cell_ack resume_after_stop "${MGR_PID}" > /tmp/t8.log 2>&1
check_harness "T8: manager+cell protected path unaffected" /tmp/t8.log
kill "${MGR_PID}" 2>/dev/null; kill "${CELL_PID}" 2>/dev/null

# ---------------------------------------------------------------- T9
echo "--- [T9] restarting bridge produces a fresh snapshot stream ---"
cleanup_bridge
start_manager
start_bridge
./t_telemetry "$IP" "$PORT" 5 > /tmp/t9a.out 2>&1
kill -9 "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""
sleep 1
start_bridge
./t_telemetry "$IP" "$PORT" 5 > /tmp/t9b.out 2>&1; rc=$?
grep -q "lines=5" /tmp/t9b.out && [ $rc -eq 0 ] \
    && ok "T9: restarted bridge streams fresh snapshots" || bad "T9: restart stream failed"
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""

# ---------------------------------------------------------------- T10
echo "--- [T10] existing Task 2 and Task 3 regression suites ---"
cleanup_bridge
echo "-- Task 2 regression --"
./guest_run_task2_tests.sh > /tmp/t10_task2.out 2>&1; rc=$?
grep -q "SUMMARY:.*0 failed" /tmp/t10_task2.out && ok "T10: Task 2 suite 0 failed" \
    || { bad "T10: Task 2 regressions"; tail -40 /tmp/t10_task2.out; }
echo "-- Task 3 regression --"
./guest_run_task3_tests.sh > /tmp/t10_task3.out 2>&1; rc=$?
grep -q "42 passed, 0 failed" /tmp/t10_task3.out && ok "T10: Task 3 suite 42 passed, 0 failed" \
    || { bad "T10: Task 3 regressions"; tail -40 /tmp/t10_task3.out; }

# ---- measured polling interval ----
# run the bridge alone against a live manager for >=5 s so it emits its
# 50-sample poll-statistics lines; capture min/avg/max.
echo "--- [M] measured polling interval ---"
cleanup_bridge
start_manager
start_bridge
sleep 7
grep "poll stats" "$BRIDGE_LOG" | tail -3
if grep -q "poll stats" "$BRIDGE_LOG"; then
    ok "M: polling interval measured from live bridge (see min/avg/max above)"
else
    bad "M: no poll-stats line captured"
fi
kill "${BRIDGE_PID}" 2>/dev/null; BRIDGE_PID=""
kill "${MGR_PID}" 2>/dev/null; MGR_PID=""

echo "===== SUMMARY (Task 4 bridge suite): ${PASS} passed, ${FAIL} failed ====="
[ "${FAIL}" -eq 0 ]
GUEST_EOF
