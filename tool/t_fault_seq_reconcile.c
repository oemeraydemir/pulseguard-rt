/*
 * t_fault_seq_reconcile.c — host unit test of the pure sequence policy that
 * fixes the 2026-12-02 manager-restart reconcile defect.
 *
 * This is NOT a QNX runtime test.  It proves the monotone/no-wrap/adopt rules
 * used by src/rt_controller.c; the real restart scenario is asserted by
 * tool/guest_phase1_tests.sh T4 on the target.
 */
#include <stdio.h>
#include <stdint.h>
#include "prt_fault_seq.h"

static int pass = 0, fail = 0;

static void check(int cond, const char *label)
{
    if (cond) { pass++; }
    else { fail++; printf("FAIL: %s\n", label); }
}

int main(void)
{
    uint32_t s;

    /* Fresh install: no record, manager high-water 0 -> first fault is seq 1. */
    s = 0;
    check(prt_fault_seq_adopt_baseline(&s, 0) == 0 && s == 0, "high-water 0 is not a baseline");
    check(prt_fault_seq_next(&s) == 1 && s == 1, "first fault allocates seq 1");

    /* Inherited latch seq 2: a controller starting afterwards MUST begin at
     * 3, otherwise its PROTECT seq 1 would be stale against high-water 2. */
    s = 0;
    check(prt_fault_seq_adopt_baseline(&s, 2) == 1 && s == 2, "adopt inherited high-water 2");
    check(prt_fault_seq_next(&s) == 1 && s == 3, "new episode is strictly newer than 2");

    /* A local id that is already ahead is never pulled backwards. */
    s = 5;
    check(prt_fault_seq_adopt_baseline(&s, 2) == 0 && s == 5, "never decrease local seq");
    check(prt_fault_seq_next(&s) == 1 && s == 6, "advance from local higher seq");

    /* Rebase of a stale latched episode: 1 -> high-water 2 -> fresh 3. */
    s = 1;
    check(prt_fault_seq_adopt_baseline(&s, 2) == 1 && s == 2, "stale 1 rebases to 2");
    check(prt_fault_seq_next(&s) == 1 && s == 3, "rebased episode gets fresh 3");

    /* Re-adopting the same high-water after rebasing is a no-op. */
    check(prt_fault_seq_adopt_baseline(&s, 2) == 0 && s == 3, "no re-adopt below local seq");

    /* Exhaustion: no wrap, no stale reuse, local counter unchanged. */
    s = PRT_FAULT_SEQ_MAX - 1u;
    check(prt_fault_seq_adopt_baseline(&s, PRT_FAULT_SEQ_MAX) == 1 && s == PRT_FAULT_SEQ_MAX,
          "clamp high-water to 24-bit maximum");
    check(prt_fault_seq_next(&s) == 0 && s == PRT_FAULT_SEQ_MAX, "exhausted seq does not wrap");
    s = PRT_FAULT_SEQ_MAX;
    check(prt_fault_seq_next(&s) == 0 && s == PRT_FAULT_SEQ_MAX, "maximum seq stays unchanged");

    /* Every allocated id remains inside the prt_fault_pack() 24-bit field. */
    s = 0;
    for (int i = 0; i < 1000; i++) {
        check(prt_fault_seq_next(&s) == 1 && s <= PRT_FAULT_SEQ_MAX, "bounded allocation");
        if (fail) break;
    }

    printf("SUMMARY: %d passed, %d failed\n", pass, fail);
    return fail == 0 ? 0 : 1;
}
