/*
 * prt_proto.h — PulseGuard RT Codelab: shared protocol for the independent
 * protective path of three QNX processes.
 *
 *   sensor_sim --heartbeat pulses--> rt_controller --PROTECT/CLEAR pulses-->
 *                                                safe_state_manager
 *
 * This is a STANDALONE educational adaptation of the production protocol
 * (src/prt_proto.h).  It intentionally includes ONLY the pieces this Codelab
 * exercises: heartbeat encoding, protective-fault encoding, channel names,
 * and timing defaults.  The production actuator command/ACK handshake and the
 * telemetry/query structures are deliberately OMITTED — see codelab/README.md
 * for the complete list of simplifications.
 *
 * All cross-process communication uses NON-BLOCKING PULSES on named channels.
 * A pulse carries a code + a 32-bit value; we pack the heartbeat triple
 * (sequence, status, sensor value) and the fault record (sequence, reason)
 * into that 32-bit value as documented below.  The monotonic arrival
 * timestamp is captured by the receiver at delivery time
 * (CLOCK_MONOTONIC) — standard watchdog practice, avoids clock skew.
 */

#ifndef PRT_PROTO_H
#define PRT_PROTO_H

#include <stdint.h>
#include <sys/neutrino.h>

/* --------------------------------------------------------------------------
 * Named-channel attach points (under /dev/name/local/)
 * ------------------------------------------------------------------------ */
#define PRT_CTL_NAME   "prt_ctl"    /* rt_controller's channel          */
#define PRT_SAFE_NAME  "prt_safe"   /* safe_state_manager's channel      */

/* --------------------------------------------------------------------------
 * Application pulse codes (above _PULSE_CODE_MINAVAIL, below MAXAVAIL).
 * The kernel delivers _PULSE_CODE_DISCONNECT into the same buffer; each
 * receiver must handle it (ConnectDetach) — same as the production code.
 * ------------------------------------------------------------------------ */
#define PRT_PULSE_HEARTBEAT (_PULSE_CODE_MINAVAIL + 10) /* sensor -> ctl  */
#define PRT_PULSE_PROTECT   (_PULSE_CODE_MINAVAIL + 11) /* ctl -> safe     */
#define PRT_PULSE_CLEAR     (_PULSE_CODE_MINAVAIL + 12) /* ctl -> safe     */

/* --------------------------------------------------------------------------
 * Heartbeat value encoding (single 32-bit pulse value):
 *   bits  0..14 : sequence number (15-bit field, monotonic increasing)
 *   bits 15..18 : status flags (4-bit field; bit 0 = SAMPLE_VALID)
 *   bits 19..26 : sensor reading (uint8; 0xFF = OOB sentinel)
 *   bits 27..31 : reserved (must be 0)
 * ------------------------------------------------------------------------ */
#define PRT_STATUS_VALID     0x01u
#define PRT_HB_SEQ_MASK      UINT32_C(0x00007FFF)
#define PRT_HB_STATUS_MASK   UINT32_C(0x0000000F)
#define PRT_HB_VAL_MASK      UINT32_C(0x000000FF)
#define PRT_HB_SEQ_SHIFT     0
#define PRT_HB_STATUS_SHIFT  15
#define PRT_HB_VAL_SHIFT     19

/* Sensor validity bounds (simulated).  Readings are "good" for 0..200. */
#define PRT_SENSOR_VALUE_MAX  200u
#define PRT_SENSOR_OOB        0xFFu    /* out-of-bounds sentinel value */

/* Protective-fault reason codes (carried in the PROTECT pulse's value). */
#define PRT_REASON_MISSED_HB 1u        /* watchdog: missed heartbeats  */
#define PRT_REASON_OOB        2u        /* out-of-bounds sensor value    */

/* Default timing / watchdog parameters (overridable per process). */
#define PRT_DEFAULT_PERIOD_MS   100
#define PRT_DEFAULT_WATCHDOG_MISS 3     /* consecutive missed beats */

/* --------------------------------------------------------------------------
 * Helpers
 * ------------------------------------------------------------------------ */

/* Validate a heartbeat triple BEFORE packing. */
static inline int prt_hb_valid(uint16_t seq, uint8_t status, uint8_t val)
{
    return (seq <= 0x7FFF) && ((status & 0xF0) == 0) && (val <= 0xFF);
}

/* Pack seq + status + sensor value into a 32-bit pulse value.  Caller MUST
 * have validated via prt_hb_valid() (masks are defensive placement only). */
static inline uint32_t prt_hb_pack(uint16_t seq, uint8_t status, uint8_t val)
{
    return (((uint32_t)val    & PRT_HB_VAL_MASK)    << PRT_HB_VAL_SHIFT)
         | (((uint32_t)status & PRT_HB_STATUS_MASK) << PRT_HB_STATUS_SHIFT)
         | (((uint32_t)seq    & PRT_HB_SEQ_MASK)    << PRT_HB_SEQ_SHIFT);
}

/* Unpack a 32-bit pulse value back into seq / status / sensor value. */
static inline void prt_hb_unpack(uint32_t v, uint16_t *seq,
                                 uint8_t *status, uint8_t *val)
{
    *seq    = (uint16_t)((v >> PRT_HB_SEQ_SHIFT)    & PRT_HB_SEQ_MASK);
    *status = (uint8_t) ((v >> PRT_HB_STATUS_SHIFT) & PRT_HB_STATUS_MASK);
    *val    = (uint8_t) ((v >> PRT_HB_VAL_SHIFT)    & PRT_HB_VAL_MASK);
}

/* --------------------------------------------------------------------------
 * Protective-fault pulse value encoding (PROTECT / CLEAR pulses):
 *   reason:     bits 24..31  (1 = missed heartbeat, 2 = out-of-bounds)
 *   fault_seq:  bits 0..23   (24-bit field, max 0x00FFFFFF)
 * A CLEAR is a valid observation ONLY when its fault sequence matches the
 * currently active fault's sequence (freshness guard).
 * ------------------------------------------------------------------------ */
#define PRT_FAULT_REASON_SHIFT   24
#define PRT_FAULT_SEQ_MASK       UINT32_C(0x00FFFFFF)
#define PRT_FAULT_PACK_INVALID   UINT32_C(0)   /* 0 is never valid (reason>=1) */

static inline uint32_t prt_fault_pack(uint32_t fault_seq, uint8_t reason)
{
    /* Validate BEFORE masking — do not silently truncate. */
    if (reason != 1 && reason != 2)   return PRT_FAULT_PACK_INVALID;
    if (fault_seq > PRT_FAULT_SEQ_MASK) return PRT_FAULT_PACK_INVALID;
    return ((uint32_t)reason << PRT_FAULT_REASON_SHIFT)
         | (fault_seq & PRT_FAULT_SEQ_MASK);
}

/* Returns 0 on success, -1 on invalid wire value. */
static inline int prt_fault_unpack(uint32_t v, uint32_t *fault_seq,
                                   uint8_t *reason)
{
    uint8_t r = (uint8_t)(v >> PRT_FAULT_REASON_SHIFT);
    if (r != 1 && r != 2) return -1;
    *fault_seq = v & PRT_FAULT_SEQ_MASK;
    *reason    = r;
    return 0;
}

/* Format a monotonic timestamp as ms since some arbitrary origin (for logs). */
static inline uint64_t prt_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

#endif /* PRT_PROTO_H */
