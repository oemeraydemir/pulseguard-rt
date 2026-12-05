#!/bin/sh
# QNX guest regression for tool/t_loop.c IPC lifecycle.
# Run on the guest with the two binaries (t_loop, t_loop_sender) in cwd.
# Every verdict comes from a real process exit code and a real T_LOOP RESULT line.
set -u
pass=0; fail=0
ck() { if [ "$2" = 0 ]; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1 (rc=$2)"; fail=$((fail+1)); fi; }

NAME="prt_t_loop_$$"

# 1. Bounded timeout is a FAIL, never a silent success.
out=$(./t_loop 600 1 "$NAME" 2>&1); rc=$?
echo "$out"
ck "timeout yields FAIL verdict" "$([ $rc -eq 2 ] && echo 0 || echo 1)"
echo "$out" | grep -q "T_LOOP RESULT FAIL" ; ck "timeout prints FAIL result line" "$?"

# 2. Clean start, real pulses, PASS verdict, clean detach.
NAME="prt_t_loop_$$"
./t_loop 5000 3 "$NAME" >t_loop_a.log 2>&1 &
lp=$!
sleep 1
./t_loop_sender 3 "$NAME" >t_loop_sender.log 2>&1; src=$?
wait $lp; lrc=$?
cat t_loop_a.log t_loop_sender.log
ck "sender delivered pulses" "$src"
ck "bounded listener receives all pulses" "$lrc"
grep -q "T_LOOP RESULT PASS pulses=3 expected=3" t_loop_a.log; ck "PASS result line" "$?"

# 3. Restart with the same name succeeds: no stale endpoint left behind.
NAME="prt_t_loop_$$"
./t_loop 5000 1 "$NAME" >t_loop_b.log 2>&1 &
lp=$!
sleep 1
./t_loop_sender 1 "$NAME" >/dev/null 2>&1
wait $lp; lrc=$?
cat t_loop_b.log
ck "restart after clean teardown" "$lrc"

# 4. A live listener makes a second attach fail with a diagnostic (no hang).
NAME="prt_t_loop_$$"
./t_loop 8000 1 "$NAME" >t_loop_c.log 2>&1 &
lp=$!
sleep 1
./t_loop 500 1 "$NAME" >t_loop_d.log 2>&1; crc=$?
./t_loop_sender 1 "$NAME" >/dev/null 2>&1
wait $lp; lrc=$?
cat t_loop_c.log t_loop_d.log
ck "first listener received its pulse" "$lrc"
ck "duplicate attach fails fast with rc=1" "$([ $crc -eq 1 ] && echo 0 || echo 1)"
grep -q "name_attach" t_loop_d.log; ck "duplicate attach diagnostic present" "$?"

# 5. No orphan process or endpoint remains.
sleep 1
left=$(pidin | grep -c "[t]_loop")
ck "no t_loop process remains" "$([ "$left" -eq 0 ] && echo 0 || echo 1)"

echo "T_LOOP SUITE PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
