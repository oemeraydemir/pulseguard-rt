/*
 * t_atomic_cap.c — Task 4 STEP 2: QNX atomic-capability feasibility gate.
 * ============================================================================
 * Establishes whether process-shared C11 atomics on the QNX 8.0.0 guest are
 * usable for an SPSC shared-memory telemetry ring:
 *   1. Compiler support for <stdatomic.h> (C11 atomics).
 *   2. Lock-free status (atomic_is_lock_free) for every type proposed for
 *      shared use — if ANY is NOT lock-free, the design falls back to a
 *      hidden process-local libatomic lock, which is unacceptable here.
 *   3. Alignment of the shared atomic fields.
 *   4. Cross-process evidence: two genuinely separate processes operate on the
 *      same shared-memory atomics and observe coherent, correctly-ordered
 *      values (release/acquire publish/consume + an atomic RMW counter).
 *
 * This is a FEASIBILITY probe.  A passing stress test is execution evidence,
 * NOT a formal proof of correctness or of memory-ordering guarantees.
 *
 * BUILD (QNX host cross-compile):
 *   qcc -O2 -Wall -Wextra -o t_atomic_cap t_atomic_cap.c
 * RUN on the QNX guest (two separate processes):
 *   ./t_atomic_cap writer 200000 &
 *   sleep 1; ./t_atomic_cap reader 200000
 *   wait
 */

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sched.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <stdatomic.h>

#define CAP_SHM_NAME  "/prt_atomic_cap"
#define CAP_SHM_SIZE  8192u
#define CAP_MAGIC     0x41544F4Du   /* "ATOM" */

#define SLOTS   512u
#define RMW_N   10000u

typedef struct {
    _Atomic uint32_t magic;
    _Atomic uint32_t version;

    /* lock-free report (filled by writer/creator) */
    _Atomic uint32_t lf_magic;
    _Atomic uint32_t lf_seq;
    _Atomic uint32_t lf_done;
    _Atomic uint32_t lf_err;
    _Atomic uint32_t lf_slot;
    _Atomic uint32_t lf_counter;

    /* ordering: publish seq (release) / consume (acquire) */
    _Atomic uint32_t seq;
    _Atomic uint64_t done;
    _Atomic uint64_t errors;
    _Atomic uint64_t consumed;

    /* shared atomic RMW counter (both processes increment) */
    _Atomic uint64_t counter;

    _Atomic uint32_t slots[SLOTS];
} cap_shm_t;

static void report_cap(const cap_shm_t *p)
{
    const cap_shm_t *q = p;
    printf("[cap] C11 atomic lock-free report (1 = lock-free, 0 = uses lock):\n");
    printf("[cap]   _Atomic uint32_t magic    -> %u\n",
           (unsigned)atomic_load_explicit(&q->lf_magic, memory_order_relaxed));
    printf("[cap]   _Atomic uint32_t seq      -> %u\n",
           (unsigned)atomic_load_explicit(&q->lf_seq, memory_order_relaxed));
    printf("[cap]   _Atomic uint64_t done     -> %u\n",
           (unsigned)atomic_load_explicit(&q->lf_done, memory_order_relaxed));
    printf("[cap]   _Atomic uint64_t errors   -> %u\n",
           (unsigned)atomic_load_explicit(&q->lf_err, memory_order_relaxed));
    printf("[cap]   _Atomic uint32_t slot[0]  -> %u\n",
           (unsigned)atomic_load_explicit(&q->lf_slot, memory_order_relaxed));
    printf("[cap]   _Atomic uint64_t counter  -> %u\n",
           (unsigned)atomic_load_explicit(&q->lf_counter, memory_order_relaxed));
    printf("[cap] sizeof(cap_shm_t)=%zu alignof(cap_shm_t)=%zu\n",
           sizeof(cap_shm_t), _Alignof(cap_shm_t));
    printf("[cap] alignof(_Atomic uint32_t)=%zu alignof(_Atomic uint64_t)=%zu\n",
           _Alignof(_Atomic uint32_t), _Alignof(_Atomic uint64_t));
}

static int writer_mode(unsigned n)
{
    int fd = shm_open(CAP_SHM_NAME, O_CREAT | O_RDWR, 0644);
    if (fd == -1) {
        fprintf(stderr, "[cap-writer] shm_open FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    if (ftruncate(fd, (off_t)CAP_SHM_SIZE) == -1) {
        fprintf(stderr, "[cap-writer] ftruncate FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); shm_unlink(CAP_SHM_NAME);
        return 1;
    }
    cap_shm_t *p = mmap(NULL, CAP_SHM_SIZE, PROT_READ | PROT_WRITE,
                        MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) {
        fprintf(stderr, "[cap-writer] mmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); shm_unlink(CAP_SHM_NAME);
        return 1;
    }

    memset(p, 0, CAP_SHM_SIZE);
    atomic_store_explicit(&p->magic, CAP_MAGIC, memory_order_relaxed);
    atomic_store_explicit(&p->version, 1u, memory_order_relaxed);
    atomic_store_explicit(&p->lf_magic,
        (uint32_t)atomic_is_lock_free(&p->magic), memory_order_relaxed);
    atomic_store_explicit(&p->lf_seq,
        (uint32_t)atomic_is_lock_free(&p->seq), memory_order_relaxed);
    atomic_store_explicit(&p->lf_done,
        (uint32_t)atomic_is_lock_free(&p->done), memory_order_relaxed);
    atomic_store_explicit(&p->lf_err,
        (uint32_t)atomic_is_lock_free(&p->errors), memory_order_relaxed);
    atomic_store_explicit(&p->lf_slot,
        (uint32_t)atomic_is_lock_free(&p->slots[0]), memory_order_relaxed);
    atomic_store_explicit(&p->lf_counter,
        (uint32_t)atomic_is_lock_free(&p->counter), memory_order_relaxed);
    /* force a release so the lock-free report is visible before we start */
    atomic_store_explicit(&p->seq, 0u, memory_order_release);

    report_cap(p);

    printf("[cap-writer] publishing %u records (release-after-data) ...\n", n);
    for (unsigned v = 1; v <= n; v++) {
        atomic_store_explicit(&p->slots[v & (SLOTS - 1)], v, memory_order_relaxed);
        atomic_store_explicit(&p->seq, v, memory_order_release);
        if ((v & 63u) == 0u) sched_yield();
    }
    atomic_store_explicit(&p->done, 1ull, memory_order_release);
    printf("[cap-writer] done=1; published %u seq releases\n", n);

    /* shared RMW counter: both processes add */
    for (unsigned i = 0; i < RMW_N; i++)
        atomic_fetch_add_explicit(&p->counter, 1ull, memory_order_relaxed);
    printf("[cap-writer] added %u to shared counter\n", RMW_N);

    sleep(2); /* let reader finish */
    printf("[cap-writer] final: counter=%llu\n",
           (unsigned long long)atomic_load_explicit(&p->counter, memory_order_acquire));

    munmap(p, CAP_SHM_SIZE);
    close(fd);
    shm_unlink(CAP_SHM_NAME);
    printf("[cap-writer] cleanup: unmap/close/shm_unlink done\n");
    return 0;
}

static int reader_mode(unsigned n)
{
    int fd = shm_open(CAP_SHM_NAME, O_RDWR, 0);   /* no O_CREAT */
    if (fd == -1) {
        fprintf(stderr, "[cap-reader] shm_open(NO CREAT) FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) == -1) {
        fprintf(stderr, "[cap-reader] fstat FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); return 1;
    }
    if (st.st_size != (off_t)CAP_SHM_SIZE) {
        fprintf(stderr, "[cap-reader] FAIL: size %lld != %u\n",
                (long long)st.st_size, (unsigned)CAP_SHM_SIZE);
        close(fd); return 2;
    }
    cap_shm_t *p = mmap(NULL, CAP_SHM_SIZE, PROT_READ | PROT_WRITE,
                        MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) {
        fprintf(stderr, "[cap-reader] mmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); return 1;
    }

    /* wait for init (magic visible) with timeout */
    unsigned spins = 0;
    while (atomic_load_explicit(&p->magic, memory_order_acquire) != CAP_MAGIC) {
        if (++spins > 500000u) {
            fprintf(stderr, "[cap-reader] FAIL: init timeout (magic never appeared)\n");
            munmap(p, CAP_SHM_SIZE); close(fd); return 2;
        }
    }
    printf("[cap-reader] attached; magic present (0x%08X)\n", (unsigned)CAP_MAGIC);

    unsigned last = 0;
    unsigned long long consumed = 0;
    unsigned long long errors = 0;

    for (;;) {
        unsigned v = atomic_load_explicit(&p->seq, memory_order_acquire);
        int done = (int)atomic_load_explicit(&p->done, memory_order_acquire);
        if (v > last) {
            unsigned got = atomic_load_explicit(&p->slots[v & (SLOTS - 1)],
                                                memory_order_relaxed);
            if (got != v) {
                errors++;
                fprintf(stderr, "[cap-reader] ORDERING VIOLATION seq=%u slot=%u\n",
                        v, got);
            }
            consumed += (unsigned long long)(v - last);
            last = v;
        } else if (done && last >= n) {
            break;
        } else {
            sched_yield();
        }
    }
    /* remaining consume until done and all consumed */
    while (atomic_load_explicit(&p->done, memory_order_acquire) == 0 || last < n) {
        unsigned v = atomic_load_explicit(&p->seq, memory_order_acquire);
        if (v > last) {
            unsigned got = atomic_load_explicit(&p->slots[v & (SLOTS - 1)],
                                                memory_order_relaxed);
            if (got != v) { errors++; }
            consumed += (unsigned long long)(v - last);
            last = v;
        } else {
            sched_yield();
        }
    }

    /* shared RMW counter */
    for (unsigned i = 0; i < RMW_N; i++)
        atomic_fetch_add_explicit(&p->counter, 1ull, memory_order_relaxed);
    unsigned long long final_counter =
        (unsigned long long)atomic_load_explicit(&p->counter, memory_order_acquire);
    unsigned long long expected_counter = 2ull * RMW_N;

    printf("[cap-reader] consumed=%llu last_seq=%u errors=%llu\n",
           consumed, last, errors);
    printf("[cap-reader] shared counter=%llu (expected %llu after both add)\n",
           final_counter, expected_counter);

    int rc = 0;
    if (errors != 0) { fprintf(stderr, "[cap-reader] FAIL: ordering errors present\n"); rc = 3; }
    if (final_counter != expected_counter) {
        fprintf(stderr, "[cap-reader] FAIL: counter incoherent (%llu != %llu)\n",
                final_counter, expected_counter);
        rc = 4;
    }
    if (rc == 0)
        printf("[cap-reader] ATOMIC CAPABILITY PASS (execution evidence)\n");

    munmap(p, CAP_SHM_SIZE);
    close(fd);
    return rc;
}

static void usage(const char *prog)
{
    fprintf(stderr, "usage: %s writer [N] | %s reader [N]\n", prog, prog);
}

int main(int argc, char **argv)
{
    if (argc < 2) { usage(argv[0]); return 1; }
    unsigned n = (argc >= 3) ? (unsigned)strtoul(argv[2], NULL, 10) : 200000u;
    if (strcmp(argv[1], "writer") == 0) return writer_mode(n);
    if (strcmp(argv[1], "reader") == 0) return reader_mode(n);
    usage(argv[0]);
    return 1;
}
