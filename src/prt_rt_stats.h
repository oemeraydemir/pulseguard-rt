/*
 * prt_rt_stats.h — PulseGuard RT · latency statistics and timestamp validation (component 4).  Header-only, pure C, NO clock access
 * and NO I/O, so every rule here is unit-tested on a host (tool/t_rt_stats.c).  It computes nothing about acceptance: it only turns
 * raw samples into statistics with explicit units and an explicit account of every sample that was NOT usable.
 *
 * UNITS.  Raw samples are unsigned nanoseconds (uint64_t).  Statistics are reported in microseconds (double, ns / 1000).
 *
 * MEASUREMENT BOUNDARY (rt_bench wake-up latency).  latency = T_after - T_target where T_target is the ABSOLUTE CLOCK_MONOTONIC
 * deadline passed to clock_nanosleep(TIMER_ABSTIME) and T_after is a CLOCK_MONOTONIC read taken right after it returns.  The value
 * therefore contains: timer-tick granularity, scheduler delay, and the cost of ONE clock read.  It does not contain IPC, protocol or
 * application work.  It is a property of this guest + scheduling configuration, not of the protective path as a whole.
 *
 * SAMPLE VALIDITY.  A sample is INVALID (excluded from every statistic, counted separately, never repaired) when it is the sentinel
 * PRT_LAT_INVALID, i.e. when the harness saw a failed clock read, a clock step backwards, an early wake-up (T_after < T_target), or a
 * failed clock_nanosleep.  Invalid samples are never replaced by 0, by the previous value or by a wall-clock value.
 *
 * PERCENTILES: nearest-rank, idx = ceil(p/100 * n) - 1 over the sorted VALID samples (n >= 1).  NOTE: the earlier rt_bench used
 * idx = floor(n * p) (one rank higher for p99 at n = 1000).  Older figures are not recomputed.
 */
#ifndef PRT_RT_STATS_H
#define PRT_RT_STATS_H

#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define PRT_LAT_INVALID  UINT64_MAX

typedef struct {
    uint64_t n_total;        /* samples handed in                                                    */
    uint64_t n_valid;        /* samples used for the statistics                                      */
    uint64_t n_invalid;      /* PRT_LAT_INVALID samples (excluded)                                   */
    uint64_t deadline_ns;    /* deadline used for `misses` (0 = none configured)                     */
    uint64_t misses;         /* valid samples with latency > deadline_ns (0 when deadline_ns == 0)   */
    double min_us, mean_us, p50_us, p95_us, p99_us, p999_us, max_us;
    double stddev_us;        /* population standard deviation of the valid samples                   */
    int    usable;           /* 1 only if n_valid >= 1 AND n_invalid == 0; a partly invalid run is NOT usable evidence */
} prt_lat_stats_t;

static inline int prt_lat_cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

/* Nearest-rank percentile over a SORTED array of n >= 1 values.  p in (0, 100].  Returns the value in ns. */
static inline uint64_t prt_lat_percentile_ns(const uint64_t *sorted, uint64_t n, double p)
{
    if (n == 0) return 0;
    if (p <= 0.0) return sorted[0];
    if (p >= 100.0) return sorted[n - 1];
    /* p/100*n is inexact in binary floating point (99.9/100*1000 = 999.0000000000001 would round UP one rank); the relative
     * epsilon removes that artefact without moving any genuine rank (ranks are integers, steps are >= 1/n). */
    double r = ceil((p / 100.0 * (double)n) * (1.0 - 1e-12));
    uint64_t idx = (r < 1.0) ? 0 : (uint64_t)r - 1;
    if (idx >= n) idx = n - 1;
    return sorted[idx];
}

/* Summarise v[0..n).  v is REORDERED (invalid samples are compacted out, the rest sorted).  Returns 0 and fills *out; returns -1
 * (and zeroes *out) only for a NULL argument.  With n_valid == 0 every statistic is 0 and usable == 0. */
static inline int prt_lat_summarize(uint64_t *v, uint64_t n, uint64_t deadline_ns, prt_lat_stats_t *out)
{
    if (!out) return -1;
    memset(out, 0, sizeof *out);
    if (!v && n) return -1;
    out->n_total = n;
    out->deadline_ns = deadline_ns;
    uint64_t m = 0;
    for (uint64_t i = 0; i < n; i++) { if (v[i] != PRT_LAT_INVALID) v[m++] = v[i]; }
    out->n_valid = m;
    out->n_invalid = n - m;
    if (m == 0) return 0;
    qsort(v, m, sizeof v[0], prt_lat_cmp_u64);
    double sum = 0.0;
    for (uint64_t i = 0; i < m; i++) { sum += (double)v[i]; if (deadline_ns && v[i] > deadline_ns) out->misses++; }
    const double mean = sum / (double)m;
    double acc = 0.0;
    for (uint64_t i = 0; i < m; i++) { double d = (double)v[i] - mean; acc += d * d; }
    out->min_us   = (double)v[0] / 1000.0;
    out->max_us   = (double)v[m - 1] / 1000.0;
    out->mean_us  = mean / 1000.0;
    out->p50_us   = (double)prt_lat_percentile_ns(v, m, 50.0) / 1000.0;
    out->p95_us   = (double)prt_lat_percentile_ns(v, m, 95.0) / 1000.0;
    out->p99_us   = (double)prt_lat_percentile_ns(v, m, 99.0) / 1000.0;
    out->p999_us  = (double)prt_lat_percentile_ns(v, m, 99.9) / 1000.0;
    out->stddev_us = sqrt(acc / (double)m) / 1000.0;
    out->usable = (out->n_invalid == 0);
    return 0;
}

/* ---- timestamp validation (monotonic stream) ------------------------------------------------------------------------- */
typedef enum {
    PRT_TS_OK = 0,
    PRT_TS_INVALID,          /* 0 or the sentinel: a missing / failed read                         */
    PRT_TS_BACKWARDS,        /* cur < prev: a monotonic clock must never do this                   */
    PRT_TS_DISCONTINUITY     /* cur - prev > max_step_ns: a stall/jump (VM pause, suspend, step)   */
} prt_ts_check_t;

/* prev_ns == 0 means "first sample" (only the validity of cur is checked).  max_step_ns == 0 disables the jump check. */
static inline prt_ts_check_t prt_ts_check(uint64_t prev_ns, uint64_t cur_ns, uint64_t max_step_ns)
{
    if (cur_ns == 0 || cur_ns == PRT_LAT_INVALID) return PRT_TS_INVALID;
    if (prev_ns == 0) return PRT_TS_OK;
    if (cur_ns < prev_ns) return PRT_TS_BACKWARDS;
    if (max_step_ns && (cur_ns - prev_ns) > max_step_ns) return PRT_TS_DISCONTINUITY;
    return PRT_TS_OK;
}

/* One wake-up sample from (target, after) CLOCK_MONOTONIC ns.  PRT_LAT_INVALID for a missing timestamp or an EARLY wake-up
 * (after < target) - never clamped to 0, because a clamped early wake-up would look like a perfect sample. */
static inline uint64_t prt_lat_sample_ns(uint64_t target_ns, uint64_t after_ns)
{
    if (target_ns == 0 || after_ns == 0 || target_ns == PRT_LAT_INVALID || after_ns == PRT_LAT_INVALID) return PRT_LAT_INVALID;
    if (after_ns < target_ns) return PRT_LAT_INVALID;
    return after_ns - target_ns;
}

#endif /* PRT_RT_STATS_H */
