#!/bin/sh
# Runs BOTH RT benchmarks on the QNX guest, detached from SSH, writing JSON +
# a DONE marker. Run with nohup on the guest so a wedged sshd does not matter.
cd /data/home/root/pgval/tool || exit 1
: > rt_default.log
./rt_bench -r 1000 -d 30 -L 4 -i 200000 -o rt_default.json > rt_default.log 2>&1
echo "default_done=$?" >> rt_default.log
: > rt_fifo.log
PRT_RT=1 PRT_RT_PRIO=56 ./rt_bench -r 1000 -d 30 -L 4 -i 200000 -o rt_fifo.json > rt_fifo.log 2>&1
echo "fifo_done=$?" >> rt_fifo.log
echo "ALL_DONE $(date)" > rt_BENCH_DONE.txt
