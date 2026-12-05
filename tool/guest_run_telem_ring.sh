#!/bin/sh
# guest_run_telem_ring.sh - Task 4 STEP 3/4 guest-side runner for the SPSC
# telemetry-ring probe (t_telem_ring_probe).  Runs the isolated feasibility
# scenarios and prints a classified evidence summary.  Intended to run on the
# QNX 8.0.0 guest (POSIX sh).  Never modifies production sources or docs.
#
# Usage:  /tmp/guest_run_telem_ring.sh
PROBE=/tmp/t_telem_ring_probe
PASS=0; FAIL=0; BLOCK=0

ok()   { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
blk()  { BLOCK=$((BLOCK+1)); echo "  [BLOCKED] $1"; }

echo "=== Task 4 SPSC telemetry-ring feasibility: guest suite ==="
echo "guest: $(uname -a)"

# ---------------------------------------------------------------- T1
echo; echo "--- T1: creator/attacher startup + init/readiness handshake (sequential) ---"
$PROBE cleanup >/dev/null 2>&1
$PROBE init 101 16 > /tmp/t1_init.log 2>&1; rc=$?
[ $rc -eq 0 ] && ok "init (creator) exit 0" || bad "init rc=$rc"
grep -q "magic=0x52494E47 ver=1" /tmp/t1_init.log \
  && ok "init wrote magic/version" || bad "init magic missing"

$PROBE producer 101 1000 > /tmp/t1_prod.log 2>&1; rc=$?
[ $rc -eq 0 ] && ok "producer (attacher) exit 0" || bad "producer rc=$rc"
grep -q "written=16 dropped=984" /tmp/t1_prod.log \
  && ok "producer fill->drop accounting ok (hard=16 dropped=984)" \
  || bad "producer accounting: $(head -1 /tmp/t1_prod.log)"

$PROBE consumer 101 30000 > /tmp/t1_cons.log 2>&1; rc=$?
[ $rc -eq 0 ] && ok "consumer exit 0 (drain)" || bad "consumer rc=$rc"
grep -q "received=16 errors=0" /tmp/t1_cons.log \
  && ok "consumer delivery+integrity (16/16, 0 errors)" \
  || bad "consumer result: $(head -1 /tmp/t1_cons.log)"

# ---------------------------------------------------------------- T2
echo; echo "--- T2: concurrent producer/consumer, repeated wrap-around ---"
$PROBE cleanup >/dev/null 2>&1
N2=4000
$PROBE init 102 8 > /tmp/t2_init.log 2>&1
$PROBE producer 102 $N2 50 > /tmp/t2_prod.log 2>&1 &
P=$!
$PROBE consumer 102 30000 > /tmp/t2_cons.log 2>&1; crc=$?
wait $P; prc=$?
[ $prc -eq 0 ] && ok "producer exit 0" || bad "producer rc=$prc"
[ $crc -eq 0 ] && ok "consumer exit 0 (concurrent wrap-around)" \
                || bad "consumer rc=$crc: $(cat /tmp/t2_cons.log)"
recv=$(awk '/received=/{print $0}' /tmp/t2_cons.log)
echo "    producer: $(cat /tmp/t2_prod.log)"
echo "    consumer: $recv"
echo "$recv" | grep -q "errors=0" && ok "no ordering/integrity errors under concurrency" \
                                        || bad "concurrency errors present"

# ---------------------------------------------------------------- T3
echo; echo "--- T3: full-ring DROP NEWEST + exact dropped accounting (no consumer) ---"
$PROBE cleanup >/dev/null 2>&1
$PROBE init 103 8 > /dev/null 2>&1
$PROBE producer 103 100 > /tmp/t3_prod.log 2>&1; prc=$?
[ $prc -eq 0 ] && ok "producer exit 0" || bad "producer rc=$prc"
grep -q "written=8 dropped=92" /tmp/t3_prod.log \
  && ok "DROP NEWEST exact accounting (written=8 dropped=92)" \
  || bad "drop accounting: $(cat /tmp/t3_prod.log)"
$PROBE consumer 103 30000 > /tmp/t3_cons.log 2>&1; crc=$?
[ $crc -eq 0 ] && ok "consumer drains 8 after drops" || bad "consumer rc=$crc"
grep -q "received=8 errors=0" /tmp/t3_cons.log \
  && ok "post-drop delivery integrity" || bad "post-drop: $(cat /tmp/t3_cons.log)"

# ---------------------------------------------------------------- T4
echo; echo "--- T4: consumer pauses while producer continues (drops, no corruption) ---"
$PROBE cleanup >/dev/null 2>&1
$PROBE init 104 8 > /dev/null 2>&1
$PROBE producer 104 80 10000 > /tmp/t4_prod.log 2>&1 &
P=$!
sleep 1
$PROBE consumer 104 30000 > /tmp/t4_cons.log 2>&1; crc=$?
wait $P; prc=$?
[ $prc -eq 0 ] && ok "producer exit 0 (wrote during consumer pause)" || bad "producer rc=$prc"
[ $crc -eq 0 ] && ok "consumer exit 0 (attached mid-run)" || bad "consumer rc=$crc: $(cat /tmp/t4_cons.log)"
echo "    producer: $(cat /tmp/t4_prod.log)"
echo "    consumer: $(cat /tmp/t4_cons.log)"
grep -q "errors=0" /tmp/t4_cons.log \
  && ok "no corruption after producer-pause drop burst" || bad "corruption after pause"

# ---------------------------------------------------------------- T5
echo; echo "--- T5: producer-exit detection (consumer outlives producer, exits cleanly) ---"
$PROBE cleanup >/dev/null 2>&1
$PROBE init 105 8 > /dev/null 2>&1
$PROBE producer 105 200 1000 > /dev/null 2>&1 &
P=$!
$PROBE consumer 105 30000 > /tmp/t5_cons.log 2>&1; crc=$?
wait $P; prc=$?
[ $prc -eq 0 ] && ok "producer exit 0" || bad "producer rc=$prc"
[ $crc -eq 0 ] && ok "consumer detected producer-DONE and exited 0" \
                || bad "consumer rc=$crc: $(cat /tmp/t5_cons.log)"

# ---------------------------------------------------------------- T6
echo; echo "--- T6: unique run-epoch / stale-run rejection ---"
$PROBE cleanup >/dev/null 2>&1
$PROBE init 200 8 > /dev/null 2>&1
$PROBE producer 201 5 > /tmp/t6_p.log 2>&1; prc=$?
[ $prc -eq 3 ] && ok "producer stale-run rejected (rc=3)" || bad "producer rc=$prc"
grep -q "STALE RUN REJECTED" /tmp/t6_p.log && ok "producer stale message" || bad "producer msg"
$PROBE consumer 201 30000 > /tmp/t6_c.log 2>&1; crc=$?
[ $crc -eq 3 ] && ok "consumer stale-run rejected (rc=3)" || bad "consumer rc=$crc"
grep -q "STALE RUN REJECTED" /tmp/t6_c.log && ok "consumer stale message" || bad "consumer msg"
# correct epoch still works on same object: valid producer sets READY, then
# a matching-epoch consumer drains it (readiness was never armed by the stale
# runs, so a consumer alone would correctly time out waiting for READY)
$PROBE producer 200 50 > /tmp/t6_prod.log 2>&1; prc=$?
[ $prc -eq 0 ] && ok "valid producer (epoch 200) accepted" || bad "producer rc=$prc"
$PROBE consumer 200 30000 > /tmp/t6_ok.log 2>&1; crc=$?
[ $crc -eq 0 ] && ok "correct-epoch consumer drains same object" \
                || bad "correct-epoch rc=$crc: $(cat /tmp/t6_ok.log)"

# ---------------------------------------------------------------- T7
echo; echo "--- T7: cleanup removes only the probe object ---"
$PROBE cleanup > /tmp/t7_cl.log 2>&1; rc=$?
[ $rc -eq 0 ] && ok "cleanup shm_unlink ok" || bad "cleanup rc=$rc"
grep -q "shm_unlink ok" /tmp/t7_cl.log && ok "cleanup confirmed removed" || bad "cleanup msg"
$PROBE cleanup > /tmp/t7_cl2.log 2>&1; rc=$?
[ $rc -ne 0 ] && ok "second cleanup reports object absent (rc=$rc)" \
                || bad "second cleanup rc=$rc (should be absent)"

echo; echo "=== SUITE SUMMARY ==="
echo "PASS=$PASS FAIL=$FAIL BLOCKED=$BLOCK"
