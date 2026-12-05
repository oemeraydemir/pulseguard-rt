/*
 * t_shm_probe.c — Task 4 STEP 0: QNX POSIX shared-memory feasibility probe.
 * ============================================================================
 * Verifies cross-process visibility of a POSIX shared-memory object between two
 * genuinely separate processes on QNX 8.0.0.  This is a FEASIBILITY probe only:
 * no telemetry ring, no producers/consumers, no production behavior is touched.
 *
 * Two modes (selected by argv[1]):
 *   writer  — create "/prt_telem_probe", ftruncate to SHM_PROBE_SIZE, mmap
 *             MAP_SHARED, write a known struct, msync, keep the mapping alive for
 *             a hold window (argv[2] seconds, default 12) so a reader can attach,
 *             then unmap / close / unlink.
 *   reader  — open the SAME name WITHOUT creating it, fstat to verify size, mmap
 *             (read-only), validate magic/version/payload, print observed values,
 *             exit nonzero on mismatch.
 *
 * Every system call has explicit error handling: errno + strerror printed.
 *
 * BUILD (QNX host cross-compile):
 *   qcc -O2 -Wall -Wextra -o t_shm_probe t_shm_probe.c -lposix4
 * RUN on the QNX guest (two separate processes):
 *   ./t_shm_probe writer 12 &
 *   sleep 1; ./t_shm_probe reader
 *   wait   # writer finishes cleanup afterwards
 */

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>

#define SHM_PROBE_NAME  "/prt_telem_probe"
#define SHM_PROBE_SIZE  4096u

#define PROBE_MAGIC    0x50524C54u   /* "PRLT" */
#define PROBE_VERSION   1u

typedef struct {
    uint32_t magic;
    uint32_t version;
    char     payload[64];
} shm_probe_t;

static const char *probe_payload = "Task4-step0-qnx-shm-probe";

/* Load the known struct into *p. */
static void probe_fill(shm_probe_t *p)
{
    memset(p, 0, sizeof *p);
    p->magic = PROBE_MAGIC;
    p->version = PROBE_VERSION;
    memcpy(p->payload, probe_payload, strlen(probe_payload) + 1);
}

static int probe_validate(const shm_probe_t *p)
{
    if (p->magic != PROBE_MAGIC) {
        fprintf(stderr, "[reader] FAIL: magic mismatch observed=0x%08X expected=0x%08X\n",
                (unsigned)p->magic, (unsigned)PROBE_MAGIC);
        return -1;
    }
    if (p->version != PROBE_VERSION) {
        fprintf(stderr, "[reader] FAIL: version mismatch observed=%u expected=%u\n",
                (unsigned)p->version, (unsigned)PROBE_VERSION);
        return -1;
    }
    if (strcmp(p->payload, probe_payload) != 0) {
        fprintf(stderr, "[reader] FAIL: payload mismatch observed=\"%s\" expected=\"%s\"\n",
                p->payload, probe_payload);
        return -1;
    }
    return 0;
}

static int writer_mode(int hold_sec)
{
    int fd = shm_open(SHM_PROBE_NAME, O_CREAT | O_RDWR, 0644);
    if (fd == -1) {
        fprintf(stderr, "[writer] shm_open(CREAT) FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    printf("[writer] shm_open('%s') fd=%d\n", SHM_PROBE_NAME, fd);

    if (ftruncate(fd, (off_t)SHM_PROBE_SIZE) == -1) {
        fprintf(stderr, "[writer] ftruncate(%d) FAILED errno=%d (%s)\n",
                fd, errno, strerror(errno));
        close(fd); shm_unlink(SHM_PROBE_NAME);
        return 1;
    }
    printf("[writer] ftruncate -> %u bytes\n", (unsigned)SHM_PROBE_SIZE);

    void *base = mmap(NULL, SHM_PROBE_SIZE, PROT_READ | PROT_WRITE,
                      MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) {
        fprintf(stderr, "[writer] mmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); shm_unlink(SHM_PROBE_NAME);
        return 1;
    }
    printf("[writer] mmap ok base=%p size=%u (MAP_SHARED RW)\n",
           base, (unsigned)SHM_PROBE_SIZE);

    shm_probe_t s;
    probe_fill(&s);

    /* Zero the region, then write the known struct at the base. */
    memset(base, 0, SHM_PROBE_SIZE);
    memcpy(base, &s, sizeof s);
    printf("[writer] wrote struct @ base: magic=0x%08X version=%u len=%zu\n",
           (unsigned)s.magic, (unsigned)s.version, sizeof s);

    int ms_rc = msync(base, SHM_PROBE_SIZE, MS_SYNC);
    int ms_errno = (ms_rc == -1) ? errno : 0;
    printf("[writer] msync(MS_SYNC) rc=%d errno=%d (%s)\n",
           ms_rc, ms_errno, ms_rc == -1 ? strerror(ms_errno) : "ok");

    printf("[writer] holding mapping for %d s; reader should attach now...\n", hold_sec);
    sleep((unsigned)hold_sec);

    if (munmap(base, SHM_PROBE_SIZE) == -1) {
        fprintf(stderr, "[writer] munmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd); shm_unlink(SHM_PROBE_NAME);
        return 1;
    }
    if (close(fd) == -1) {
        fprintf(stderr, "[writer] close FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        shm_unlink(SHM_PROBE_NAME);
        return 1;
    }
    if (shm_unlink(SHM_PROBE_NAME) == -1) {
        fprintf(stderr, "[writer] shm_unlink FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    printf("[writer] munmap/close/shm_unlink done — object removed\n");
    return 0;
}

static int reader_mode(void)
{
    int fd = shm_open(SHM_PROBE_NAME, O_RDWR, 0);   /* no O_CREAT */
    if (fd == -1) {
        fprintf(stderr, "[reader] shm_open(NO CREAT) FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    printf("[reader] shm_open('%s') fd=%d (opened existing object)\n",
           SHM_PROBE_NAME, fd);

    struct stat st;
    if (fstat(fd, &st) == -1) {
        fprintf(stderr, "[reader] fstat FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd);
        return 1;
    }
    printf("[reader] fstat: size=%lld (expected %u)\n",
           (long long)st.st_size, (unsigned)SHM_PROBE_SIZE);
    if (st.st_size != (off_t)SHM_PROBE_SIZE) {
        fprintf(stderr, "[reader] FAIL: size mismatch\n");
        close(fd);
        return 2;
    }

    void *base = mmap(NULL, SHM_PROBE_SIZE, PROT_READ, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) {
        fprintf(stderr, "[reader] mmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd);
        return 1;
    }
    printf("[reader] mmap ok base=%p size=%u (MAP_SHARED R)\n",
           base, (unsigned)SHM_PROBE_SIZE);

    shm_probe_t s;
    memcpy(&s, base, sizeof s);
    printf("[reader] observed: magic=0x%08X version=%u payload=\"%s\"\n",
           (unsigned)s.magic, (unsigned)s.version, s.payload);

    int rc = probe_validate(&s);
    if (munmap(base, SHM_PROBE_SIZE) == -1) {
        fprintf(stderr, "[reader] munmap FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        close(fd);
        return 1;
    }
    if (close(fd) == -1) {
        fprintf(stderr, "[reader] close FAILED errno=%d (%s)\n",
                errno, strerror(errno));
        return 1;
    }
    if (rc == 0)
        printf("[reader] VALIDATE PASS — values match writer\n");
    return (rc == 0) ? 0 : 3;
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "usage: %s writer [hold_sec]   — create/write/hold/unlink probe\n"
            "       %s reader              — open/validate probe\n",
            prog, prog);
}

int main(int argc, char **argv)
{
    if (argc < 2) { usage(argv[0]); return 1; }
    if (strcmp(argv[1], "writer") == 0) {
        int hold = (argc >= 3) ? atoi(argv[2]) : 12;
        if (hold < 1) hold = 1;
        return writer_mode(hold);
    }
    if (strcmp(argv[1], "reader") == 0) {
        return reader_mode();
    }
    usage(argv[0]);
    return 1;
}
