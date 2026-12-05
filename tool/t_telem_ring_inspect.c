/*
 * t_telem_ring_inspect.c — Task 4 evidence: read-only snapshot of the live
 * SPSC telemetry-ring shared-memory object (/prt_telem_ring).  This is an
 * ADDITIVE observation tool; it does not modify the ring probe or any
 * production source.  Used to take counter snapshots between control actions
 * (pause/resume, consumer exit) so the evidence reports actual live values
 * rather than inferred ones.
 *
 * BUILD (QNX host cross-compile):
 *   qcc -O2 -Wall -Wextra -o t_telem_ring_inspect t_telem_ring_inspect.c
 * RUN on the QNX guest:
 *   ./t_telem_ring_inspect
 */

#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <stdatomic.h>

#define RING_SHM_NAME "/prt_telem_ring"
#define RING_MAGIC    0x52494E47u

typedef struct {
    uint64_t seq;
    uint64_t event_ts;
    uint32_t payload;
    uint32_t run_epoch;
    uint32_t check;
} ring_rec_t;

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t run_epoch;
    uint32_t cap;
    _Atomic uint32_t producer_epoch;
    _Atomic uint32_t state;
    _Atomic uint64_t produced;
    _Atomic uint64_t dropped;
    _Atomic uint64_t write_idx;
    _Atomic uint64_t read_idx;
    ring_rec_t rec[];
} ring_t;

int main(void)
{
    int fd = shm_open(RING_SHM_NAME, O_RDWR, 0);
    if (fd == -1) {
        fprintf(stderr, "[inspect] shm_open FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) == -1) {
        fprintf(stderr, "[inspect] fstat FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); return 1;
    }
    size_t size = (size_t)st.st_size;
    ring_t *r = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (r == MAP_FAILED) {
        fprintf(stderr, "[inspect] mmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); return 1;
    }
    close(fd);

    if (r->magic != RING_MAGIC) {
        fprintf(stderr, "[inspect] object absent/not initialized (magic=0x%08X)\n",
                (unsigned)r->magic);
        munmap(r, size); return 1;
    }

    printf("[inspect] magic=0x%08X ver=%u epoch=%u cap=%u "
           "state=%u producer_epoch=%u\n",
           (unsigned)r->magic, (unsigned)r->version,
           (unsigned)r->run_epoch, (unsigned)r->cap,
           (unsigned)atomic_load_explicit(&r->state, memory_order_acquire),
           (unsigned)atomic_load_explicit(&r->producer_epoch, memory_order_relaxed));
    printf("[inspect] produced=%llu dropped=%llu write_idx=%llu read_idx=%llu\n",
           (unsigned long long)atomic_load_explicit(&r->produced, memory_order_relaxed),
           (unsigned long long)atomic_load_explicit(&r->dropped, memory_order_relaxed),
           (unsigned long long)atomic_load_explicit(&r->write_idx, memory_order_acquire),
           (unsigned long long)atomic_load_explicit(&r->read_idx, memory_order_acquire));
    printf("[inspect] in_flight(write-read)=%llu\n",
           (unsigned long long)(atomic_load_explicit(&r->write_idx, memory_order_acquire)
                - atomic_load_explicit(&r->read_idx, memory_order_acquire)));

    munmap(r, size);
    return 0;
}
