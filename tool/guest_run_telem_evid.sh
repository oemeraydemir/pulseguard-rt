#!/bin/sh
# guest_run_telem_evid.sh - Task 4 evidence-completion runner (additive).
# Runs ONLY the gap-closing tests:
#   T2' : REAL consumer pause/resume via SIGSTOP/SIGCONT (separate processes)
#   T3' : consumer clean exit (SIGTERM) while producer continues
#   T4' : focused wrap-around proof (mid-run inspect, write_idx >> cap)
#   T6' : epoch restart clarity (restart on same object is NOT TESTED; we
#          demonstrate wrong-epoch rejection only, and flag restart as not
#          tested)
# Produces plain evidence lines for owner review.  Runs on the QNX guest.
#
# Usage:  /tmp/guest_run_telem_evid.sh

PROBE=/tmp/t_telem_ring_probe
INSP=/tmp/t_telem_ring_inspect
PASS=0; FAIL=0; BLOCK=0

ok()   { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
blk()  { BLOCK=$((BLOCK+1)); echo "  [BLOCKED] $1"; }

clean() { $PROBE cleanup >/dev/null 2>&1; }

echo "=== Task 4 evidence-completion suite ==="
echo "guest: $(uname -a)"

# ================================================================ T2'
echo; echo "--- T2': REAL consumer pause/resume (SIGSTOP/SIGCONT) ---"
clean
$PROBE init 401 8 > /tmp/e2_init.log 2>&1; rc=$?
[ $rc -eq 0 ] && ok "init cap=8 epoch=401" || bad "init rc=$rc"

# producer runs ~2s (4000 attempts @ 500us)
$PROBE producer 401 4000 500 > /tmp/e2_p.log 2>&1 &
PPID=$!
sleep 0.1
$PROBE consumer 401 30000 > /tmp/e2_c.log 2>&1 &
CPID=$!

# confirm consumer has STARTED processing before pausing
sleep 0.4
$INSP > /tmp/e2_insp1.log 2>&1
rd1=$(awk '/read_idx=/{print $0}' /tmp/e2_insp1.log)
echo "    [pre-pause inspect] $rd1"
echo "$rd1" | grep -q "read_idx=[1-9]" \
  && ok "consumer confirmed STARTED processing (read_idx>0)" \
  || bad "consumer did not start (read_idx=0): $rd1"

# PAUSE consumer via signal
kill -STOP $CPID 2>/dev/null; krc=$?
[ $krc -eq 0 ] && ok "SIGSTOP delivered to consumer pid=$CPID" || bad "kill -STOP rc=$krc"
sleep 0.25
$INSP > /tmp/e2_insp2.log 2>&1
rd2=$(awk '/read_idx=/{print $0}' /tmp/e2_insp2.log)
echo "    [during-pause inspect] $rd2"
echo "$rd2" | grep -q "read_idx=$" && echo "  (read_idx frozen during pause)"

# RESUME consumer
kill -CONT $CPID 2>/dev/null; krc=$?
[ $krc -eq 0 ] && ok "SIGCONT delivered to consumer pid=$CPID" || bad "kill -CONT rc=$krc"

# let consumer finish draining; wait for both
wait $CPID 2>/dev/null; crc=$?
wait $PPID 2>/dev/null; prc=$?
[ $prc -eq 0 ] && ok "producer exited 0" || bad "producer rc=$prc"
[ $crc -eq 0 ] && ok "consumer exited 0 after resume+drain" || bad "consumer rc=$crc: $(cat /tmp/e2_c.log)"

echo "    producer: $(cat /tmp/e2_p.log)"
echo "    consumer: $(cat /tmp/e2_c.log)"

# accounting: produced == received + dropped + pending(0 at end)
att=$(awk '/attempts=/{for(i=1;i<=NF;i++)if($i~/^attempts=/){split($i,a,"=");print a[2]}}' /tmp/e2_p.log)
drp=$(awk '/dropped=/{for(i=1;i<=NF;i++)if($i~/^dropped=/){split($i,a,"=");print a[2]}}' /tmp/e2_p.log)
recv=$(awk '/received=/{for(i=1;i<=NF;i++)if($i~/^received=/){split($i,a,"=");print a[2]}}' /tmp/e2_c.log)
echo "    accounting: attempted=$att processed=$recv dropped=$drp pending=0"
if [ -n "$att" ] && [ -n "$recv" ] && [ -n "$drp" ]; then
    [ $((att)) -eq $((recv + drp)) ] \
      && ok "EXACT accounting: attempted == processed + dropped + pending(0)" \
      || bad "accounting mismatch: $att != $((recv+drp))"
else
    bad "could not parse accounting counters"
fi
grep -q "errors=0" /tmp/e2_c.log \
  && ok "retained-record integrity after resume" || bad "errors after resume"

# ================================================================ T3'
echo; echo "--- T3': consumer clean exit (SIGTERM) while producer continues ---"
clean
$PROBE init 402 8 > /dev/null 2>&1
$PROBE producer 402 20000 250 > /tmp/e3_p.log 2>&1 &
PPID=$!
sleep 0.1
$PROBE consumer 402 30000 > /tmp/e3_c.log 2>&1 &
CPID=$!

sleep 0.5
$INSP > /tmp/e3_insp1.log 2>&1
echo "    [pre-kill inspect] $(cat /tmp/e3_insp1.log | grep read_idx)"

# confirm consumer processed
rd1=$(awk '/read_idx=/{for(i=1;i<=NF;i++)if($i~/^read_idx=/){split($i,a,"=");print a[2]}}' /tmp/e3_insp1.log)
[ -n "$rd1" ] && [ $rd1 -gt 0 ] 2>/dev/null \
  && ok "consumer confirmed processing (read_idx=$rd1)" \
  || bad "consumer read_idx not >0: $rd1"

# terminate consumer cleanly
kill -TERM $CPID 2>/dev/null; krc=$?
wait $CPID 2>/dev/null; crc=$?
[ $krc -eq 0 ] && ok "SIGTERM delivered; consumer terminated (wait rc=$crc)" \
                || bad "kill -TERM rc=$krc"

# keep producer running, let ring fill + drop
sleep 0.5
$INSP > /tmp/e3_insp2.log 2>&1
echo "    [mid-run after kill inspect] $(cat /tmp/e3_insp2.log | grep -E 'produced|dropped|write_idx|read_idx')"

wait $PPID 2>/dev/null; prc=$?
[ $prc -eq 0 ] && ok "producer continued and exited cleanly after consumer death" \
                || bad "producer rc=$prc: $(cat /tmp/e3_p.log)"

echo "    producer: $(cat /tmp/e3_p.log)"
$INSP > /tmp/e3_insp3.log 2>&1
echo "    [final inspect] $(cat /tmp/e3_insp3.log | grep -E 'produced|dropped|write_idx|read_idx')"

# accounting after consumer death: produced == write_idx + dropped
att=$(awk '/attempts=/{for(i=1;i<=NF;i++)if($i~/^attempts=/){split($i,a,"=");print a[2]}}' /tmp/e3_p.log)
drp=$(awk '/dropped=/{for(i=1;i<=NF;i++)if($i~/^dropped=/){split($i,a,"=");print a[2]}}' /tmp/e3_p.log)
wri=$(awk '/write_idx=/{for(i=1;i<=NF;i++)if($i~/^write_idx=/){split($i,a,"=");print a[2]}}' /tmp/e3_insp3.log)
echo "    accounting: produced(attempted)=$att write_idx=$wri dropped=$drp"
if [ -n "$att" ] && [ -n "$wri" ] && [ -n "$drp" ]; then
    [ $((att)) -eq $((wri + drp)) ] \
      && ok "EXACT accounting after consumer exit: attempted == written + dropped" \
      || bad "accounting mismatch: $att != $((wri+drp))"
    [ $((wri)) -gt 0 ] && ok "DROP NEWEST accounted (written=$wri dropped=$drp)" \
                        || bad "write_idx not >0"
else
    bad "could not parse counters"
fi

# ================================================================ T4'
echo; echo "--- T4': focused wrap-around proof (write_idx >> cap while running) ---"
clean
$PROBE init 403 8 > /dev/null 2>&1
# producer with a small delay stays alive while the consumer reads, so the
# write index grows far past cap while both processes are live (observable
# wrap-around rather than a fill-then-stop run).
$PROBE producer 403 20000 100 > /tmp/e4_p.log 2>&1 &
PPID=$!
sleep 0.1
$PROBE consumer 403 30000 > /tmp/e4_c.log 2>&1 &
CPID=$!
sleep 0.5
$INSP > /tmp/e4_insp1.log 2>&1
echo "    [mid-run inspect] $(cat /tmp/e4_insp1.log | grep -E 'cap|write_idx|read_idx|in_flight')"
cap=$(awk '/cap=/{for(i=1;i<=NF;i++)if($i~/^cap=/){split($i,a,"=");print a[2]}}' /tmp/e4_insp1.log)
wri=$(awk '/write_idx=/{for(i=1;i<=NF;i++)if($i~/^write_idx=/){split($i,a,"=");print a[2]}}' /tmp/e4_insp1.log)
if [ -n "$cap" ] && [ -n "$wri" ]; then
    if [ $wri -gt $((cap * 2)) ] 2>/dev/null; then
        wraps=$((wri / cap))
        ok "WRAP-AROUND proven: write_idx=$wri >> cap=$cap (~$wraps wraps mid-run)"
    else
        bad "write_idx=$wri not clearly beyond cap=$cap"
    fi
else
    bad "could not parse cap/write_idx"
fi

wait $CPID 2>/dev/null; crc=$?
wait $PPID 2>/dev/null; prc=$?
[ $prc -eq 0 ] && ok "producer exited 0" || bad "producer rc=$prc"
[ $crc -eq 0 ] && ok "consumer exited 0" || bad "consumer rc=$crc: $(cat /tmp/e4_c.log)"
echo "    producer: $(cat /tmp/e4_p.log)"
echo "    consumer: $(cat /tmp/e4_c.log)"
grep -q "errors=0" /tmp/e4_c.log && ok "full wrap-around: seq/payload/integrity 0 errors" \
                                || bad "wrap errors present"

# ================================================================ T6'
echo; echo "--- T6': epoch restart clarity ---"
clean
# demonstrate wrong-epoch rejection (restart on same object is NOT TESTED)
$PROBE init 500 8 > /dev/null 2>&1
$PROBE producer 501 5 > /tmp/e6_p.log 2>&1; prc=$?
[ $prc -eq 3 ] && ok "wrong-epoch producer rejected (rc=3)" || bad "producer rc=$prc"
grep -q "STALE RUN REJECTED" /tmp/e6_p.log && ok "producer stale message" || bad "producer msg"
$PROBE consumer 501 30000 > /tmp/e6_c.log 2>&1; crc=$?
[ $crc -eq 3 ] && ok "wrong-epoch consumer rejected (rc=3)" || bad "consumer rc=$crc"
grep -q "STALE RUN REJECTED" /tmp/e6_c.log && ok "consumer stale message" || bad "consumer msg"
echo "  NOTE: producer restart on the SAME shared-memory object (same epoch,"
echo "        unread records from previous run present) is NOT TESTED by this"
echo "        probe.  Wrong-epoch rejection does NOT prove restart safety."

# ================================================================ cleanup
echo; echo "--- final cleanup ---"
clean > /tmp/ecl.log 2>&1; rc=$?
[ $rc -eq 0 ] && ok "cleanup ok" || { grep -q "absent" /tmp/ecl.log && ok "cleanup: object already absent"; }
$INSP > /tmp/einsp.log 2>&1; irc=$?
[ $irc -ne 0 ] && ok "inspect confirms object absent (rc=$irc)" || bad "object still present"

echo; echo "=== SUITE SUMMARY ==="
echo "PASS=$PASS FAIL=$FAIL BLOCKED=$BLOCK"
