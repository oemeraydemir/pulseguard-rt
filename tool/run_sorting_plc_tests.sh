#!/bin/bash
# run_sorting_plc_tests.sh — host wrapper: cross-build + run the sorting-cell
# model unit tests (Phase 2.0 Task 1 + Task 2) on the QNX 8.0 guest.
# Guest deployment dir: /data/home/root  (guest host: root@192.168.56.103)
set -eu
REPO="<repo>"
GUEST="root@192.168.56.103"
SSHOPTS=(-i ~/.ssh/id_ed25519 -o StrictHostKeyChecking=no -o ConnectTimeout=15)

cd "$REPO"
source $HOME/qnx800/qnxsdp-env.sh >/dev/null 2>&1

qcc -V gcc_ntox86_64 -O2 -Wall -Wextra -o tool/t_sorting_plc tool/t_sorting_plc.c

scp "${SSHOPTS[@]}" tool/t_sorting_plc "$GUEST":/data/home/root/

ssh "${SSHOPTS[@]}" "$GUEST" \
    "chmod +x /data/home/root/t_sorting_plc && /data/home/root/t_sorting_plc"
