/*
 * t_telem_ring_probe.c — Task 4 STEP 3: ISOLATED SPSC telemetry-ring probe.
 * ============================================================================
 * Feasibility experiment ONLY.  Not production telemetry, not proof of fault
 * tolerance.  Verifies a fixed-capacity single-producer/single-consumer ring
 * in POSIX shared memory across two genuinely separate processes on QNX
 * 8.0.0.  Uses process-shared C11 atomics (lock-free verified in STEP 2).
 *
 * Design:
 *   - One shared-memory object per run (name /prt_telem_ring), fixed capacity
 *     (power of two), fixed-size records.
 *   - SPSC ownership: producer owns write_idx; consumer owns read_idx.  Both
 *     are monotonic uint64 counters; the ring slot is counter & (cap-1).
 *   - Memory ordering:
 *       + Producer writes a record (plain stores) then RELEASE-stores write_idx
 *         (publish).  The record is visible before the index advance.
 *       + Consumer ACQUIRE-loads write_idx before reading records.
 *       + Consumer finishes reading a record, then RELEASE-stores read_idx
 *         (so the producer may reuse the slot only after the read is done).
 *       + Producer ACQUIRE-loads read_idx when checking for free space.
 *   - Overflow: DROP NEWEST.  When the ring is full the producer does NOT
 *     overwrite unread records, does NOT touch read_idx, increments an
 *     observable dropped counter, and returns.
 *   - Explicit init protocol: an init process creates+initializes the object
 *     (magic, version, unique run_epoch, state).  Consumers wait for the ring
 *     to be initialized/ready before reading.  Producers/consumers reject an
 *     epoch that does not match the object (stale-run rejection).
 *   - Record: { seq (monotonic, never wrapped), event_ts
 *     (CLOCK_MONOTONIC ms at production), payload, run_epoch, check (integrity
 *     value) }.  Consumer-arrival time is recorded separately, not compared
 *     into the record.
 *
 * Modes:
 *   init <epoch> [cap]              create+initialize object; detach (keeps obj)
 *   producer <epoch> <attempts> [delay_us]   attach, produce, mark DONE, detach
 *   consumer <epoch> [timeout_ms]   attach, wait for ready, drain, validate
 *   cleanup                          unlink the probe object
 *
 * BUILD (QNX host cross-compile):
 *   qcc -O2 -Wall -Wextra -o t_telem_ring_probe t_telem_ring_probe.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <stdatomic.h>

#define RING_SHM_NAME "/prt_telem_ring"
#define RING_MAGIC    0x52494E47u   /* "RING" */
#define RING_VERSION   1u
#define RING_DFLT_CAP 16u
#define RING_MAX_CAP  1024u

/* ---------------------------------------------------------------- record - */
typedef struct {
    uint64_t seq;          /* monotonic production sequence (never wrapped)  */
    uint64_t event_ts;     /* CLOCK_MONOTONIC ms at production                */
    uint32_t payload;      /* producer payload (holds (uint32_t)seq in tests) */
    uint32_t run_epoch;    /* epoch of the run that produced this record      */
    uint32_t check;        /* integrity value over the above fields           */
} ring_rec_t;

static uint32_t rec_check(uint64_t seq, uint64_t ts, uint32_t epoch, uint32_t payload)
{
    uint32_t h = (uint32_t)seq;
    h ^= (uint32_t)(seq >> 32);
    h ^= (uint32_t)ts;
    h ^= (uint32_t)(ts >> 32);
    h ^= epoch;
    h ^= payload;
    h ^= h >> 16;
    return h;
}

/* ------------------------------------------------------------ shared ring - */
typedef struct {
    uint32_t magic;        /* RING_MAGIC once initialized                    */
    uint32_t version;
    uint32_t run_epoch;    /* unique epoch set by init                        */
    uint32_t cap;          /* slot count (power of two)                       */
    /* producer/consumer coordination atomics (all lock-free, see STEP 2) */
    _Atomic uint32_t producer_epoch; /* set by producer before READY          */
    _Atomic uint32_t state;          /* 0 UNINIT,1 READY,2 PRODUCER_DONE      */
    _Atomic uint64_t produced;       /* producer send-attempt count            */
    _Atomic uint64_t dropped;        /* producer dropped-newest count          */
    _Atomic uint64_t write_idx;      /* PRODUCER-owned; release publish        */
    _Atomic uint64_t read_idx;       /* CONSUMER-owned; release publish        */
    ring_rec_t rec[];                /* cap records                            */
} ring_t;

static uint64_t now_mono_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000L);
}

/* ------------------------------------------------------------- author/attacher - */
static void *attach_ring(size_t *size_out, int create, uint32_t epoch, uint32_t cap)
{
    int fd;
    if (create) {
        fd = shm_open(RING_SHM_NAME, O_CREAT | O_RDWR, 0644);
        if (fd == -1) {
            fprintf(stderr, "[ring] shm_open(CREAT) FAILED errno=%d (%s)\n",
                    errno, strerror(errno));
            return NULL;
        }
        size_t size = sizeof(ring_t) + (size_t)cap * sizeof(ring_rec_t);
        if (ftruncate(fd, (off_t)size) == -1) {
            fprintf(stderr, "[ring] ftruncate FAILED errno=%d (%s)\n",
                    errno, strerror(errno));
            close(fd); shm_unlink(RING_SHM_NAME);
            return NULL;
        }
        *size_out = size;
    } else {
        fd = shm_open(RING_SHM_NAME, O_RDWR, 0);
        if (fd == -1) {
            fprintf(stderr, "[ring] shm_open(NO CREAT) FAILED errno=%d (%s)\n",
                    errno, strerror(errno));
            return NULL;
        }
        struct stat st;
        if (fstat(fd, &st) == -1) {
            fprintf(stderr, "[ring] fstat FAILED errno=%d (%s)\n",
                    errno, strerror(errno));
            close(fd);
            return NULL;
        }
        *size_out = (size_t)st.st_size;
    }

    void *base = mmap(NULL, *size_out, PROT_READ | PROT_WRITE,
                      MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) {
        fprintf(stderr, "[ring] mmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd);
        if (create) shm_unlink(RING_SHM_NAME);
        return NULL;
    }
    close(fd);
    return base;
}

/* -------------------------------------------------------------------- init - */
static int init_mode(uint32_t epoch, uint32_t cap)
{
    size_t size = 0;
    ring_t *r = attach_ring(&size, 1, epoch, cap);
    if (!r) return 1;

    memset(r, 0, size);
    r->magic = RING_MAGIC;
    r->version = RING_VERSION;
    r->run_epoch = epoch;
    r->cap = cap;
    atomic_store_explicit(&r->state, 0u, memory_order_relaxed);

    printf("[ring-init] created '%s' size=%zu cap=%u epoch=%u\n",
           RING_SHM_NAME, size, cap, epoch);
    printf("[ring-init] initialized (magic=0x%08X ver=%u); object kept for "
           "attachers\n", (unsigned)RING_MAGIC, RING_VERSION);

    munmap(r, size);
    return 0;   /* object persists; cleanup mode unlinks */
}

/* --------------------------------------------------------------- producer - */
static int producer_mode(uint32_t epoch, unsigned attempts, unsigned delay_us)
{
    size_t size = 0;
    ring_t *r = attach_ring(&size, 0, epoch, 0);
    if (!r) return 1;

    /* stale-run rejection: object must carry this epoch */
    if (r->magic != RING_MAGIC || r->run_epoch != epoch) {
        fprintf(stderr, "[producer] STALE RUN REJECTED: object epoch=%u, "
                "expected %u\n", (unsigned)r->run_epoch, (unsigned)epoch);
        munmap(r, size);
        return 3;
    }

    atomic_store_explicit(&r->producer_epoch, epoch, memory_order_relaxed);
    atomic_store_explicit(&r->state, 1u, memory_order_release);   /* READY */

    unsigned written = 0;
    for (unsigned i = 0; i < attempts; i++) {
        uint64_t w = atomic_load_explicit(&r->write_idx, memory_order_relaxed);
        uint64_t rd = atomic_load_explicit(&r->read_idx, memory_order_acquire);

        if ((w - rd) >= r->cap) {
            /* DROP NEWEST: do not overwrite unread; don't touch read_idx */
            atomic_fetch_add_explicit(&r->dropped, 1ull, memory_order_relaxed);
        } else {
            ring_rec_t *s = &r->rec[w & (r->cap - 1u)];
            uint64_t ts = now_mono_ms();
            s->seq = w;
            s->event_ts = ts;
            s->payload = (uint32_t)w;
            s->run_epoch = epoch;
            s->check = rec_check(w, ts, epoch, (uint32_t)w);
            atomic_store_explicit(&r->write_idx, w + 1, memory_order_release);
            written++;
        }
        atomic_fetch_add_explicit(&r->produced, 1ull, memory_order_relaxed);
        if (delay_us) {
            struct timespec d = { 0, (long)delay_us * 1000L };
            nanosleep(&d, NULL);
        } else if ((i & 63u) == 0u) {
            sched_yield();
        }
    }

    uint64_t d = atomic_load_explicit(&r->dropped, memory_order_relaxed);
    uint64_t p = atomic_load_explicit(&r->produced, memory_order_relaxed);
    atomic_store_explicit(&r->state, 2u, memory_order_release);   /* DONE */

    printf("[producer] epoch=%u attempts=%u written=%u dropped=%llu produced=%llu\n",
           (unsigned)epoch, attempts, written,
           (unsigned long long)d, (unsigned long long)p);

    munmap(r, size);
    return 0;
}

/* --------------------------------------------------------------- consumer - */
static int consumer_mode(uint32_t epoch, unsigned timeout_ms)
{
    size_t size = 0;
    ring_t *r = attach_ring(&size, 0, epoch, 0);
    if (!r) return 1;

    /* stale-run rejection */
    if (r->magic != RING_MAGIC || r->run_epoch != epoch) {
        fprintf(stderr, "[consumer] STALE RUN REJECTED: object epoch=%u, "
                "expected %u\n", (unsigned)r->run_epoch, (unsigned)epoch);
        munmap(r, size);
        return 3;
    }

    /* wait for init (magic) then producer READY — never read an uninit ring.
     * The wait yields with a short sleep instead of a tight spin so a slower
     * (or same-priority) producer process is not starved on a single CPU. */
    uint64_t deadline = now_mono_ms() + timeout_ms;
    struct timespec poll = { 0, 200000L };   /* 200us sleep between polls */
    while (atomic_load_explicit(&r->state, memory_order_acquire) < 1u) {
        if (now_mono_ms() > deadline) {
            fprintf(stderr, "[consumer] FAIL: readiness timeout\n");
            munmap(r, size);
            return 4;
        }
        nanosleep(&poll, NULL);
    }

    uint64_t received = 0, errors = 0;
    uint64_t first_arrival = 0, last_arrival = 0;

    for (;;) {
        uint64_t w = atomic_load_explicit(&r->write_idx, memory_order_acquire);
        uint64_t rd = atomic_load_explicit(&r->read_idx, memory_order_relaxed);

        if (rd < w) {
            const ring_rec_t *s = &r->rec[rd & (r->cap - 1u)];

            if (s->run_epoch != epoch) { errors++; }
            if (s->seq != rd) { errors++; }
            if (s->payload != (uint32_t)rd) { errors++; }
            uint32_t chk = rec_check(s->seq, s->event_ts, s->run_epoch, s->payload);
            if (s->check != chk) { errors++; }

            uint64_t arr = now_mono_ms();
            if (received == 0) first_arrival = arr;
            last_arrival = arr;
            /* practical cross-process CLOCK_MONOTONIC comparability check:
             * arrival must never precede production time */
            if (arr < s->event_ts) { errors++; }

            received++;
            atomic_store_explicit(&r->read_idx, rd + 1, memory_order_release);
            /* reset the idle deadline whenever we make progress so a slow
             * producer that is still legitimately running never looks like a
             * hang; the timeout only fires after a sustained idle period */
            deadline = now_mono_ms() + timeout_ms;
        } else if (atomic_load_explicit(&r->state, memory_order_acquire) == 2u) {
            break;   /* producer done and everything consumed */
        } else {
            if (now_mono_ms() > deadline) {
                fprintf(stderr, "[consumer] FAIL: drain timeout (received=%llu)\n",
                        (unsigned long long)received);
                munmap(r, size);
                return 5;
            }
            nanosleep(&poll, NULL);
        }
    }

    printf("[consumer] epoch=%u received=%llu errors=%llu first_arrival=%llu "
           "last_arrival=%llu\n",
           (unsigned)epoch, (unsigned long long)received,
           (unsigned long long)errors,
           (unsigned long long)first_arrival, (unsigned long long)last_arrival);

    munmap(r, size);
    return errors == 0 ? 0 : 6;
}

/* ----------------------------------------------------------------- cleanup - */
static int cleanup_mode(void)
{
    size_t size = 0;
    ring_t *r = attach_ring(&size, 0, 0, 0);
    if (!r) {
        fprintf(stderr, "[cleanup] object absent (already unlinked)\n");
        return 1;
    }
    printf("[cleanup] found '%s' size=%zu magic=0x%08X epoch=%u cap=%u\n",
           RING_SHM_NAME, size, (unsigned)r->magic,
           (unsigned)r->run_epoch, (unsigned)r->cap);
    munmap(r, size);
    if (shm_unlink(RING_SHM_NAME) == -1) {
        fprintf(stderr, "[cleanup] shm_unlink FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    printf("[cleanup] shm_unlink ok — probe object removed\n");
    return 0;
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "usage:\n"
            "  %s init <epoch> [cap]\n"
            "  %s producer <epoch> <attempts> [delay_us]\n"
            "  %s consumer <epoch> [timeout_ms]\n"
            "  %s cleanup\n",
            prog, prog, prog, prog);
}

int main(int argc, char **argv)
{
    if (argc < 2) { usage(argv[0]); return 1; }
    if (strcmp(argv[1], "init") == 0 && argc >= 3) {
        uint32_t epoch = (uint32_t)strtoul(argv[2], NULL, 10);
        uint32_t cap = (argc >= 4) ? (uint32_t)strtoul(argv[3], NULL, 10)
                                   : RING_DFLT_CAP;
        if (cap < 2 || cap > RING_MAX_CAP || (cap & (cap - 1))) {
            fprintf(stderr, "[init] cap must be a power of two in [2,%u]\n",
                    RING_MAX_CAP);
            return 1;
        }
        return init_mode(epoch, cap);
    }
    if (strcmp(argv[1], "producer") == 0 && argc >= 4) {
        uint32_t epoch = (uint32_t)strtoul(argv[2], NULL, 10);
        unsigned attempts = (unsigned)strtoul(argv[3], NULL, 10);
        unsigned delay = (argc >= 5) ? (unsigned)strtoul(argv[4], NULL, 10) : 0;
        return producer_mode(epoch, attempts, delay);
    }
    if (strcmp(argv[1], "consumer") == 0 && argc >= 3) {
        uint32_t epoch = (uint32_t)strtoul(argv[2], NULL, 10);
        unsigned timeout = (argc >= 4) ? (unsigned)strtoul(argv[3], NULL, 10)
                                      : 30000u;
        return consumer_mode(epoch, timeout);
    }
    if (strcmp(argv[1], "cleanup") == 0) {
        return cleanup_mode();
    }
    usage(argv[0]);
    return 1;
}
