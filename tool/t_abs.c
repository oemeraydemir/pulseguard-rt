#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <stdint.h>

static void ts_add_ms(struct timespec *t, long ms)
{
    t->tv_nsec += ms * 1000000L;
    while (t->tv_nsec >= 1000000000L) { t->tv_nsec -= 1000000000L; t->tv_sec++; }
}
static int64_t diff_ms(const struct timespec *a, const struct timespec *b)
{
    return ((int64_t)a->tv_sec - b->tv_sec) * 1000LL
         + ((int64_t)a->tv_nsec - b->tv_nsec) / 1000000L;
}
int main(void)
{
    struct timespec now, target, t0, t1;
    for (int i = 0; i < 6; i++) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (i == 0) target = now;
        target = now;
        ts_add_ms(&target, 300);
        t0 = now;
        int r = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
        clock_gettime(CLOCK_MONOTONIC, &t1);
        printf("iter %d: ret=%d slept_ms=%lld\n", i, r,
               (long long)diff_ms(&t1, &t0));
    }
    return 0;
}
