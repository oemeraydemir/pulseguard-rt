/* t_rt_verify — proves PRT_RT=1 is either truly active or loudly degraded.
 * Exit 0 = consistent (active-and-verified OR reported degraded); 1 = lie detected.
 * Usage: PRT_RT=1 ./t_rt_verify          (run as root on QNX for the "active" path)
 */
#include <stdio.h>
#include "../src/prt_rt.h"
int main(void)
{
    int mask = prt_rt_setup("t_rt_verify", 40);
    int prio = 0;
    int fifo = prt_rt_verify_fifo(&prio);
    int claimed = (mask & PRT_RT_FEATURE_FIFO) != 0;
    printf("claimed FIFO=%d, read-back FIFO=%d (prio %d)\n", claimed, fifo, prio);
    if (claimed != fifo) { printf("FAIL: setup claim disagrees with OS state\n"); return 1; }
    if (getenv("PRT_RT") && getenv("PRT_RT")[0] == '1' && !claimed)
        printf("NOTE: RT was requested but is NOT active (reported above) — not a pass for RT evidence\n");
    printf("PASS: claim matches OS state\n");
    return 0;
}
