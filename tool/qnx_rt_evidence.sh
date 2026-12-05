#!/bin/sh
# DISABLED ON PURPOSE.
# A previous loaded RT benchmark (busy-loop threads) caused serious QNX guest
# instability.  This script used to run `rt_bench -L 4`; that load pattern must
# NOT be repeated.  A redesigned, safe benchmark (bounded duration, single
# vCPU-aware, watchdog-guarded, NO CPU saturation) must be designed and approved
# together with WorkBuddy before any loaded run.
#
# UPDATE 2026-11-30: a BOUNDED, watchdog-guarded duty-cycle profile now exists (rt_bench -D, hard-abort + SIGALRM watchdog,
# lowest-priority load thread) and is run ONLY by an explicit opt-in: tool/run_rt_component4.sh --with-duty-load.  This script stays
# disabled because it still encodes the saturating -L 4 pattern.
#
# The only run considered safe by default is the UNLOADED, short measurement below:
#     ./rt_bench -r 100 -d 10 -L 0 -o rt_unloaded.json
echo "qnx_rt_evidence.sh is disabled: loaded RT benchmark is not approved (see comments)."
exit 2
