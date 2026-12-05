/* Bounded IPC lifecycle probe for the `prt_test` pulse endpoint.
 *
 * The previous version blocked forever in MsgReceive and had no verdict: a hang
 * could not be distinguished from a healthy listener, and a stale endpoint left
 * by a previous hung instance made every later run fail at name_attach.
 *
 * This version has:
 *   - a per-receive TimerTimeout (a timeout is a FAIL verdict, never a PASS);
 *   - an explicit T_LOOP RESULT line and distinct exit codes;
 *   - name_detach on every path after a successful attach;
 *   - an errno-bearing diagnostic when the name is already held.
 *
 * usage: t_loop [timeout_ms=5000] [pulses_expected=40] [name=prt_test]
 * exit:  0 = all pulses received (PASS), 2 = timeout/short (FAIL), 1 = attach error.
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);

    long tmo_ms = argc > 1 ? atol(argv[1]) : 5000;
    int want = argc > 2 ? atoi(argv[2]) : 40;
    const char *name = argc > 3 ? argv[3] : "prt_test";

    if (tmo_ms <= 0 || want <= 0) {
        fprintf(stderr, "T_LOOP RESULT FAIL invalid arguments timeout_ms=%ld pulses=%d\n", tmo_ms, want);
        return 2;
    }

    errno = 0;
    name_attach_t *a = name_attach(NULL, name, 0);
    if (!a) {
        int e = errno;
        fprintf(stderr, "name_attach(%s) failed: errno=%d (%s). "
                        "A previous t_loop or another process may still hold the endpoint; check `pidin`.\n",
                name, e, strerror(e));
        printf("T_LOOP RESULT FAIL attach\n");
        return 1;
    }
    printf("attached chid=%d name=%s\n", a->chid, name);

    struct _pulse p;
    int got = 0;
    struct timespec start = {0, 0};
    int have_start = 0;

    for (int i = 0; i < want; i++) {
        uint64_t ntime = (uint64_t)tmo_ms * 1000000ULL;
        TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_RECEIVE, NULL, &ntime, NULL);
        int rc = MsgReceive(a->chid, &p, sizeof(p), NULL);
        /* Disarm any timeout left armed when a message arrived without blocking. */
        TimerTimeout(CLOCK_MONOTONIC, 0, NULL, NULL, NULL);

        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (!have_start && rc == 0) { start = now; have_start = 1; }
        long el = have_start
                ? (long)((now.tv_sec - start.tv_sec) * 1000L
                         + (now.tv_nsec - start.tv_nsec) / 1000000L)
                : 0;

        if (rc == 0) {
            got++;
            printf("got pulse code=%d val=%d at %ld ms\n", p.code, p.value.sival_int, el);
        } else {
            printf("MsgReceive rc=%d errno=%d (timeout %ld ms) after %d pulses\n",
                   rc, errno, tmo_ms, got);
            break;
        }
    }

    int d = name_detach(a, 0);
    if (d != 0) fprintf(stderr, "name_detach failed: errno=%d (%s)\n", errno, strerror(errno));

    int pass = (got == want && d == 0);
    printf("T_LOOP RESULT %s pulses=%d expected=%d detach=%d\n",
           pass ? "PASS" : "FAIL", got, want, d);
    return pass ? 0 : 2;
}
