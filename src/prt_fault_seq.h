#ifndef PRT_FAULT_SEQ_H
#define PRT_FAULT_SEQ_H

/* Pure fault-sequence policy shared by the controller's local latch and the
 * manager's persistent high-water mark.  No QNX dependency: host tests compile
 * this header directly (tool/t_fault_seq_reconcile.c).
 *
 * fault_seq is the 24-bit episode id accepted by prt_fault_pack() in
 * prt_proto.h.  The manager's high-water mark is persisted with the protective
 * latch and therefore survives a manager restart; the controller's counter is
 * volatile and starts at 0 in every controller process.  Without an explicit
 * baseline adoption a restarted controller can emit seq 1 while the restarted
 * manager correctly rejects it as older than an inherited high-water seq 2:
 * safety is preserved, but the two processes never converge on one episode id.
 *
 * The policy is deliberately monotone and never wraps.  Adoption NEVER
 * decreases a local sequence: a local id that is already ahead of the manager
 * is the controller's own, still-valid episode and must not be reused. */
#include <stdint.h>

#define PRT_FAULT_SEQ_MAX UINT32_C(0x00FFFFFF)

/* Adopt `high_water` as the local baseline when it is strictly newer than the
 * current local id.  Returns 1 when the baseline changed, 0 otherwise.
 * Call this only BEFORE taking a new local latch (or when deliberately
 * rebasing a stale latch, see the controller's reconcile path). */
static inline int prt_fault_seq_adopt_baseline(uint32_t *seq, uint32_t high_water)
{
    if (!seq || high_water <= *seq) return 0;
    *seq = high_water > PRT_FAULT_SEQ_MAX ? PRT_FAULT_SEQ_MAX : high_water;
    return 1;
}

/* Allocate the next episode id.  Returns 1 on success, 0 on exhaustion; on
 * exhaustion *seq is UNCHANGED so a stale id is never re-sent as "new".  The
 * caller keeps its local protective latch and marks the episode UNREPORTED. */
static inline int prt_fault_seq_next(uint32_t *seq)
{
    if (!seq || *seq >= PRT_FAULT_SEQ_MAX) return 0;
    ++*seq;
    return 1;
}

#endif /* PRT_FAULT_SEQ_H */
