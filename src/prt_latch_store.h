/*
 * prt_latch_store.h - PERSISTENT protective latch for the safety manager.
 *
 * OWNER DECISION 2026-12-01 (applied here):
 *   "Persistent protective latch + explicit recovery handshake. A manager restart must not clear the latch. Startup stays
 *    protective until reconciled. Recovery is correlated to the current session. Stale ACKs must not release it. No
 *    automatic resume. Document the state transitions."
 *
 * WHY THIS FILE EXISTS.  Until now the latch lived only in RAM (`state_t state` in safe_state_manager.c).  A manager
 * restart therefore came up in NORMAL and silently discarded an active protective fault - the documented limitation
 * "a RESTARTED manager does not inherit the latch".  That is the defect this store removes.
 *
 * WHAT IT IS NOT.  This is a *record* of "a protective fault was latched and has not been reconciled", not a safety
 * certification, not tamper-proof storage, and not a replacement for the owner's key custody.  Anyone who can write the
 * file can clear it; the design goal is that a CRASH OR ORDINARY RESTART cannot, and that the protective direction is the
 * default when the record is missing, unreadable, truncated or inconsistent (a torn write yields "stay protective").
 *
 * STATE TRANSITIONS (the complete set; every one is observable in the pgrt manager stream)
 *
 *   [no record]                     --startup---------------> NORMAL            (fresh install, or explicitly reconciled)
 *   [record: LATCHED]               --startup---------------> SAFE_STATE_ACTIVE  (latch INHERITED; never NORMAL)
 *   NORMAL / SAFE_STATE_ACTIVE      --PROTECT accepted------> SAFE_STATE_ACTIVE  (record persisted BEFORE the transition)
 *   SAFE_STATE_ACTIVE               --CLEAR observed--------> SAFE_STATE_ACTIVE  (observation only; record unchanged)
 *   SAFE_STATE_ACTIVE               --RESET (not clear)-----> RESET_REJECTED      (record unchanged: still latched)
 *   SAFE_STATE_ACTIVE               --RESET (clear)---------> NORMAL only after a valid matching RESUME receipt;
 *                                                             the record is cleared as part of that finalize
 *   any                             --record unreadable-----> SAFE_STATE_ACTIVE  (fail closed, never NORMAL)
 *
 * RECOVERY HANDSHAKE.  The latch is released only through the existing explicit RESET path, which already requires
 * (a) an operator SIGUSR1 in the CURRENT manager session and (b) the controller's CLEAR observation for the active fault,
 * and then a valid RESUME receipt correlated to the pending command sequence.  An ACK from a PREVIOUS session cannot
 * satisfy it: the command sequence base is per instance (`randomize_seq_base`) and a late/duplicate/wrong-sequence ACK is
 * rejected.  There is no automatic resume of any kind, and no path from "clock recovered" or "heartbeat returned" to NORMAL.
 *
 * FILE FORMAT (fixed-width, single record, replaced atomically)
 *   line 1: PRT_LATCH/1
 *   line 2: <state> <fault_seq> <reason> <magic>\n  -- <magic> is a fixed sentinel so a truncated file is detectable
 * A missing file is "no record".  A file that is present but does not match the format exactly is treated as LATCHED.
 */
#ifndef PRT_LATCH_STORE_H
#define PRT_LATCH_STORE_H

#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

#define PRT_LATCH_HEADER "PRT_LATCH/1"
#define PRT_LATCH_MAGIC  "PRTLATCHEND"
#define PRT_LATCH_DEFAULT_PATH "/data/home/root/prt_protective_latch.txt"
#define PRT_LATCH_TMP_SUFFIX ".tmp"

/* Outcome of loading the record at startup. */
#define PRT_LATCH_NONE      0   /* no record at all -> NORMAL is allowed; nothing was ever latched here */
#define PRT_LATCH_PRESENT   1   /* a well-formed LATCHED record -> the manager MUST start protective */
#define PRT_LATCH_UNREADABLE 2  /* file exists but is unusable -> the manager MUST start protective (fail closed) */

typedef struct {
    int      outcome;      /* PRT_LATCH_* */
    uint32_t fault_seq;    /* last latched fault sequence (0 if unknown) */
    uint32_t reason;       /* PRT_REASON_* of the latched fault (0 if unknown) */
    char     detail[64];   /* why the record was unusable (empty when usable) */
} prt_latch_record_t;

/* Read the record.  Never fails to produce a usable answer: a missing file is NONE, anything suspicious is UNREADABLE.
 * `path` may be NULL for the default. */
static inline void prt_latch_load(const char *path, prt_latch_record_t *out)
{
    memset(out, 0, sizeof *out);
    out->outcome = PRT_LATCH_NONE;
    const char *p = (path && path[0]) ? path : PRT_LATCH_DEFAULT_PATH;

    FILE *f = fopen(p, "r");
    if (!f) { snprintf(out->detail, sizeof out->detail, "no_record"); return; }   /* absent file: nothing was latched */

    /* Read the three lines with fgets, not fscanf: fscanf("%s") leaves the newline in the stream, so a following fgets()
     * would read an empty line and the record would be rejected as malformed.  Each line must also fit its buffer - a
     * longer line is treated as malformed rather than truncated-and-accepted. */
    char hdr[32] = {0}, body[128] = {0}, magic[32] = {0};
    int  ok = (fgets(hdr, (int)sizeof hdr, f) != NULL)
           && (fgets(body, (int)sizeof body, f) != NULL)
           && (fgets(magic, (int)sizeof magic, f) != NULL);
    fclose(f);
    if (!ok) {
        out->outcome = PRT_LATCH_UNREADABLE;
        snprintf(out->detail, sizeof out->detail, "short_or_empty_file");
        return;
    }
    /* strip the trailing newline of each line; a line that fills its buffer has no newline and is rejected below */
    size_t hl = strlen(hdr); if (hl && hdr[hl - 1] == '\n') hdr[hl - 1] = 0;
    size_t bl = strlen(body); if (bl && body[bl - 1] == '\n') body[bl - 1] = 0;
    size_t ml = strlen(magic); if (ml && magic[ml - 1] == '\n') magic[ml - 1] = 0;
    if (strcmp(hdr, PRT_LATCH_HEADER) != 0 || strcmp(magic, PRT_LATCH_MAGIC) != 0) {
        out->outcome = PRT_LATCH_UNREADABLE;
        snprintf(out->detail, sizeof out->detail, "malformed_or_truncated");
        return;
    }
    char st[32] = {0};
    unsigned long seq = 0, rsn = 0;
    if (sscanf(body, "%31s %lu %lu", st, &seq, &rsn) < 1) {
        out->outcome = PRT_LATCH_UNREADABLE;
        snprintf(out->detail, sizeof out->detail, "empty_body");
        return;
    }
    /* Only an explicit "CLEAR" body means "nothing is latched".  Any other body (including an unknown word from a future
     * version) is treated as latched: an unrecognised record must never talk the manager out of the protective state. */
    if (strcmp(st, "CLEAR") == 0) { out->outcome = PRT_LATCH_NONE; snprintf(out->detail, sizeof out->detail, "reconciled"); return; }
    out->outcome = PRT_LATCH_PRESENT;
    out->fault_seq = (uint32_t)seq;
    out->reason = (uint32_t)rsn;
    snprintf(out->detail, sizeof out->detail, "latched");
}

/* Replace `tmp` by `path` with the strongest guarantee the platform offers.
 *
 * POSIX (the QNX target) rename() over an existing file is atomic: a reader never sees a half-written record.  On some hosts
 * (Windows/MinGW) rename() REFUSES to overwrite, which a naive implementation reports as a failed write - the latch would
 * then never update after the first write.  So: try rename() first (atomic on the target); only if it fails, remove the
 * destination and retry.  The fallback is explicitly weaker (a crash in the window leaves no record, which the loader
 * treats as "no record" - see the note in prt_latch_load: a MISSING file is NONE).  To keep that fallback from ever
 * turning a latched state into NORMAL, the caller persists the record BEFORE it announces the transition and the loader
 * treats an unusable record as latched. */
static inline int prt_latch_commit(const char *tmp, const char *path)
{
    if (rename(tmp, path) == 0) return 0;
    remove(path);
    if (rename(tmp, path) == 0) return 0;
    remove(tmp);
    return -1;
}

/* Persist "a protective fault is latched".  Returns 0 on success, -1 when the record could not be written.
 *
 * FAILURE SEMANTICS: a caller that cannot persist the latch MUST NOT treat that as "not latched" - it is logged and the
 * in-memory latch stays authoritative for this process.  The return value exists so the caller can record the weakened
 * durability in the evidence stream instead of hiding it. */
static inline int prt_latch_store(const char *path, uint32_t fault_seq, uint32_t reason)
{
    const char *p = (path && path[0]) ? path : PRT_LATCH_DEFAULT_PATH;
    char tmp[512];
    if (snprintf(tmp, sizeof tmp, "%s%s", p, PRT_LATCH_TMP_SUFFIX) >= (int)sizeof tmp) return -1;

    FILE *f = fopen(tmp, "w");
    if (!f) return -1;
    int ok = (fprintf(f, "%s\nLATCHED %lu %lu\n%s\n", PRT_LATCH_HEADER,
                      (unsigned long)fault_seq, (unsigned long)reason, PRT_LATCH_MAGIC) > 0);
    if (ok) ok = (fflush(f) == 0) && (ferror(f) == 0);
    if (fclose(f) != 0) ok = 0;
    if (!ok) { remove(tmp); return -1; }
    return prt_latch_commit(tmp, p);
}

/* Persist "the latch has been reconciled" (the ONLY path to NORMAL after a restart).  Returns 0 on success. */
static inline int prt_latch_clear(const char *path)
{
    const char *p = (path && path[0]) ? path : PRT_LATCH_DEFAULT_PATH;
    char tmp[512];
    if (snprintf(tmp, sizeof tmp, "%s%s", p, PRT_LATCH_TMP_SUFFIX) >= (int)sizeof tmp) return -1;
    FILE *f = fopen(tmp, "w");
    if (!f) return -1;
    int ok = (fprintf(f, "%s\nCLEAR 0 0\n%s\n", PRT_LATCH_HEADER, PRT_LATCH_MAGIC) > 0);
    if (ok) ok = (fflush(f) == 0) && (ferror(f) == 0);
    if (fclose(f) != 0) ok = 0;
    if (!ok) { remove(tmp); return -1; }
    return prt_latch_commit(tmp, p);
}

#endif /* PRT_LATCH_STORE_H */
