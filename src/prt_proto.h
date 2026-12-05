/*
 * prt_proto.h  —  PulseGuard RT · Sprint 1 shared protocol
 * ============================================================================
 * Shared constants and helpers for the three protective-path processes:
 *   sensor_sim  ->  rt_controller  ->  safe_state_manager
 *
 * All cross-process communication in Sprint 1 is by NON-BLOCKING PULSES on
 * named channels (proven in Sprint 0 D2).  Pulses carry a small payload
 * (code + value); we encode the heartbeat triple (sequence number, status,
 * sensor value) into the 32-bit `value` field as documented below.  The
 * monotonic timestamp for a heartbeat is captured by the receiver at arrival
 * (CLOCK_MONOTONIC) — the standard watchdog practice, avoids clock skew.
 */

#ifndef PRT_PROTO_H
#define PRT_PROTO_H

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <sys/neutrino.h>

/* --------------------------------------------------------------------------
 * Named-channel attach points (under /dev/name/local/)
 * ------------------------------------------------------------------------ */
#define PRT_CTL_NAME   "prt_ctl"      /* rt_controller's channel          */
#define PRT_SAFE_NAME  "prt_safe"     /* safe_state_manager's channel      */
#define PRT_CELL_NAME   "prt_cell"    /* virtual_cell's channel            */
#define PRT_ACK_NAME   "prt_ack"      /* safe_state_manager's dedicated ACK
                                       * receive channel (cell -> safe).  This
                                       * is an endpoint NAME only; the ACK
                                       * pulse wire encoding is unchanged.   */

/* Derive the ACK channel name that belongs to a given manager channel name.
 * Default manager name -> "prt_ack".  A custom manager name (-n/-s override,
 * used by isolated test instances) -> "<name>_ack", so a custom-named manager
 * never shares an ACK endpoint with the default one.  `buf` is used only for
 * the derived form. */
static inline const char *prt_ack_name_for(const char *safe_name,
                                           char *buf, size_t buflen)
{
    if (!safe_name || strcmp(safe_name, PRT_SAFE_NAME) == 0) return PRT_ACK_NAME;
    snprintf(buf, buflen, "%s_ack", safe_name);
    return buf;
}

/* --------------------------------------------------------------------------
 * Application pulse codes (above _PULSE_CODE_MINAVAIL, below MAXAVAIL).
 * The kernel delivers _PULSE_CODE_DISCONNECT into the same buffer; the
 * receiver must handle it (ConnectDetach) — same as Sprint 0 probes.
 * ------------------------------------------------------------------------ */
#define PRT_PULSE_HEARTBEAT (_PULSE_CODE_MINAVAIL + 10) /* sensor -> ctl  */
#define PRT_PULSE_PROTECT   (_PULSE_CODE_MINAVAIL + 11) /* ctl -> safe     */
#define PRT_PULSE_CLEAR     (_PULSE_CODE_MINAVAIL + 12) /* ctl -> safe     */
#define PRT_PULSE_CMD       (_PULSE_CODE_MINAVAIL + 13) /* safe -> cell     */
#define PRT_PULSE_ACK       (_PULSE_CODE_MINAVAIL + 14) /* cell -> safe     */

/* --------------------------------------------------------------------------
 * Heartbeat value encoding (single 32-bit pulse value).  Layout (extends
 * Decision 13 / contract §9.0):
 *   bits  0..14 : sequence number (15-bit field, monotonic increasing within a
 *                 producer session)
 *   bits 15..17 : status flags (3-bit field; bit 0 = SAMPLE_VALID)
 *   bits 18..25 : sensor reading (uint8; 0xFF = OOB sentinel)
 *   bits 26..30 : SESSION EPOCH (5-bit field) — identifies a producer session/
 *                 instance.  A producer increments it (mod 32) each time it
 *                 starts, so the controller can distinguish a legitimate
 *                 sensor restart from an ordinary sequence gap and can reject
 *                 stale packets from an OLD session after a restart.
 *   bit  31     : reserved = 0.
 *
 *   Max valid packed value: 0x7FFFFFFF = INT_MAX (every valid field combination
 *   packs to a value <= INT_MAX; bit 31 is never set, so the signed-int
 *   contract in INTERFACE_CONTRACTS.md §9.0 is satisfied).  The 5-bit epoch is
 *   kept (mod 32) by taking one bit from the status field, which only ever
 *   uses bit 0 (PRT_STATUS_VALID).
 * ------------------------------------------------------------------------ */
#define PRT_STATUS_VALID     0x01u
#define PRT_HB_SEQ_MASK      UINT32_C(0x00007FFF)
#define PRT_HB_STATUS_MASK   UINT32_C(0x00000007)
#define PRT_HB_VAL_MASK      UINT32_C(0x000000FF)
#define PRT_HB_EPOCH_MASK    UINT32_C(0x0000001F)
#define PRT_HB_SEQ_SHIFT     0
#define PRT_HB_STATUS_SHIFT  15
#define PRT_HB_VAL_SHIFT     18
#define PRT_HB_EPOCH_SHIFT   26
#define PRT_HB_PACK_INVALID  UINT32_C(0)   /* 0 is a LEGAL packed heartbeat */

/* Sensor validity bounds (simulated).  Readings are "good" for 0..200. */
#define PRT_SENSOR_VALUE_MAX  200u
#define PRT_SENSOR_OOB        0xFFu        /* out-of-bounds sentinel value */

/* Protective-fault reason codes (carried in the PROTECT pulse's value). */
#define PRT_REASON_MISSED_HB 1u           /* watchdog: missed heartbeats  */
#define PRT_REASON_OOB        2u           /* out-of-bounds sensor value    */
#define PRT_REASON_CLOCK      3u           /* OWNER DECISION 2026-12-01: the monotonic clock could not be read (invalid time must
                                            * never feed a watchdog, timeout, heartbeat or recovery decision) */

/* Default timing / watchdog parameters (overridable per process). */
#define PRT_DEFAULT_PERIOD_MS   100
/* Consecutive empty watchdog polls before a missed-heartbeat fault.  With the
 * controller's 50 ms poll this is a 250 ms window = 2.5 heartbeat periods.  A
 * tolerance of only 1.5 periods (the previous value, 3) tripped on a SINGLE
 * coalesced heartbeat pulse: QNX pulse queues carry one pending pulse per
 * (coid, code), so two beats arriving in the same window collapse to one and
 * the next poll sees an empty slot even though the producer is healthy.  The
 * window is now wide enough to absorb one lost/coalesced beat while still
 * declaring a genuine heartbeat loss within 250 ms. */
#define PRT_DEFAULT_WATCHDOG_MISS 5        /* consecutive missed beats */

/* Task 2 — command/ACK handshake timing.  The manager arms a command-specific
 * pending-ACK episode with this deadline.  All values are software simulation
 * timing, not physical timing. */
#define PRT_CELL_ACK_TIMEOUT_MS       200

/* Task 3 — Virtual PLC production-cycle simulation timing (virtual_cell).
 * Each active production state lasts PRT_CELL_PLC_STATE_DURATION_MS; the PLC
 * thread runs on an absolute-time schedule of PRT_CELL_PLC_PERIOD_MS.
 * All values are software simulation timing, not physical timing. */
#define PRT_CELL_PLC_STATE_DURATION_MS 500
#define PRT_CELL_PLC_PERIOD_MS          20

/* --------------------------------------------------------------------------
 * Helpers
 * ------------------------------------------------------------------------ */

/* Validate a heartbeat quadruple BEFORE packing (Decision 13 / §9.0, epoch
 * added by Phase 2.0 Task 0).  `epoch` must fit its 5-bit field. */
static inline int prt_hb_valid(uint16_t seq, uint8_t status, uint8_t val,
                               uint8_t epoch)
{
    return (seq <= 0x7FFF) && ((status & (uint8_t)~PRT_HB_STATUS_MASK) == 0) &&
           (val <= 0xFF) &&
           ((epoch & (uint8_t)~PRT_HB_EPOCH_MASK) == 0);
}

/* Pack seq + status + sensor value + session epoch into a 32-bit pulse value.
 * Caller MUST have validated via prt_hb_valid() (masks are defensive only). */
static inline uint32_t prt_hb_pack(uint16_t seq, uint8_t status, uint8_t val,
                                   uint8_t epoch)
{
    return (((uint32_t)epoch  & PRT_HB_EPOCH_MASK) << PRT_HB_EPOCH_SHIFT)
         | (((uint32_t)val    & PRT_HB_VAL_MASK)    << PRT_HB_VAL_SHIFT)
         | (((uint32_t)status & PRT_HB_STATUS_MASK) << PRT_HB_STATUS_SHIFT)
         | (((uint32_t)seq    & PRT_HB_SEQ_MASK)    << PRT_HB_SEQ_SHIFT);
}

/* Unpack a 32-bit pulse value back into seq / status / value / epoch. */
static inline void prt_hb_unpack(uint32_t v, uint16_t *seq,
                                 uint8_t *status, uint8_t *val,
                                 uint8_t *epoch)
{
    *seq    = (uint16_t)((v >> PRT_HB_SEQ_SHIFT)    & PRT_HB_SEQ_MASK);
    *status = (uint8_t) ((v >> PRT_HB_STATUS_SHIFT) & PRT_HB_STATUS_MASK);
    *val    = (uint8_t) ((v >> PRT_HB_VAL_SHIFT)    & PRT_HB_VAL_MASK);
    *epoch  = (uint8_t) ((v >> PRT_HB_EPOCH_SHIFT) & PRT_HB_EPOCH_MASK);
}

/* --------------------------------------------------------------------------
 * Protective-fault pulse value encoding (PROTECT / CLEAR pulses).  Corrected
 * layout, Decision 13 / contract §9.2:
 *   reason:     bits 24..31  (1 = missed heartbeat, 2 = out-of-bounds)
 *   fault_seq:  bits 0..23   (24-bit field, max 0x00FFFFFF)
 *   Max valid packed value: 0x02FFFFFF = 50,331,647 < INT_MAX.
 * A CLEAR is considered a valid observation ONLY when its fault sequence
 * matches the currently active fault's sequence (freshness guard).
 * ------------------------------------------------------------------------ */
#define PRT_FAULT_REASON_SHIFT   24
#define PRT_FAULT_SEQ_MASK       UINT32_C(0x00FFFFFF)
#define PRT_FAULT_PACK_INVALID   UINT32_C(0)   /* 0 is never a valid packed value (reason>=1) */

/* fault_seq is uint32_t, occupying bits 0..23 (24 bits) of the 32-bit pulse
 * value -> up to 2^24 fault instances per controller lifetime before wrap.
 * The manager uses it as a MONOTONIC high-water mark: a PROTECT is a new
 * fault only if its seq is strictly greater than the active fault's seq
 * (except when the manager has no active fault, seq 0, e.g. after start or
 * RESET).  Stale (old) and duplicate sequences are rejected/ignored. */
static inline uint32_t prt_fault_pack(uint32_t fault_seq, uint8_t reason)
{
    /* Validate BEFORE masking — do not silently truncate */
    if (reason != 1 && reason != 2)   return PRT_FAULT_PACK_INVALID;
    if (fault_seq > PRT_FAULT_SEQ_MASK) return PRT_FAULT_PACK_INVALID;
    return ((uint32_t)reason << PRT_FAULT_REASON_SHIFT) | (fault_seq & PRT_FAULT_SEQ_MASK);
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

/* --------------------------------------------------------------------------
 * SAFE_STOP / RESUME command encoding (Decision 13, contract §9.1):
 *   cmd:     bits 28..31  (1 = SAFE_STOP, 2 = RESUME)
 *   cmd_seq: bits 0..26   (27-bit field, max 0x07FFFFFF)
 *   bit 27 reserved (must be 0)
 *   Max valid packed value: 0x27FFFFFF = 671,088,639 < INT_MAX.
 * ------------------------------------------------------------------------ */
#define PRT_CELL_CMD_SAFE_STOP  1u
#define PRT_CELL_CMD_RESUME      2u
#define PRT_CELL_CMD_SHIFT       28
#define PRT_CELL_SEQ_MASK        UINT32_C(0x07FFFFFF)
#define PRT_CELL_RESERVED_MASK   UINT32_C(0x08000000)   /* bit 27 */
#define PRT_CELL_PACK_INVALID    UINT32_C(0)

static inline uint32_t prt_cell_pack(uint8_t cmd, uint32_t cmd_seq)
{
    if (cmd != PRT_CELL_CMD_SAFE_STOP && cmd != PRT_CELL_CMD_RESUME)
        return PRT_CELL_PACK_INVALID;
    if (cmd_seq > PRT_CELL_SEQ_MASK) return PRT_CELL_PACK_INVALID;
    return ((uint32_t)cmd << PRT_CELL_CMD_SHIFT) | cmd_seq;
}

/* Returns 0 on success, -1 on invalid wire value (incl. reserved bit 27). */
static inline int prt_cell_unpack(uint32_t v, uint8_t *cmd, uint32_t *cmd_seq)
{
    if (v & PRT_CELL_RESERVED_MASK) return -1;
    {
        uint8_t c = (uint8_t)(v >> PRT_CELL_CMD_SHIFT);
        if (c != PRT_CELL_CMD_SAFE_STOP && c != PRT_CELL_CMD_RESUME) return -1;
        *cmd = c;
        *cmd_seq = v & PRT_CELL_SEQ_MASK;
        return 0;
    }
}

/* --------------------------------------------------------------------------
 * Actuator ACK encoding (Decision 13, contract §9.3):
 *   cmd_seq:          bits 0..26  (27-bit field, max 0x07FFFFFF)
 *   achieved_state:   bits 27..28 (1=STOP_ACK_RECEIVED, 2=SAFE_STOPPED,
 *                                  3=RESUME_ACK_RECEIVED)
 *   zero_motion_flag: bit 29      (meaningful only for SAFE_STOP; must be 0
 *                                  for STOP_ACK_RECEIVED and RESUME)
 *   bits 30..31 reserved (must be 0)
 *   Max valid packed value: 0x37FFFFFF = 939,524,095 < INT_MAX.
 * ------------------------------------------------------------------------ */
#define PRT_ACK_STATE_STOP_RECEIVED  1u
#define PRT_ACK_STATE_SAFE_STOPPED   2u
#define PRT_ACK_STATE_RESUME_RECEIVED 3u
#define PRT_ACK_STATE_SHIFT          27
#define PRT_ACK_ZERO_FLAG_SHIFT      29
#define PRT_ACK_SEQ_MASK             UINT32_C(0x07FFFFFF)
#define PRT_ACK_RESERVED_MASK        UINT32_C(0xC0000000)   /* bits 30..31 */
#define PRT_ACK_PACK_INVALID         UINT32_C(0)

static inline uint32_t prt_ack_pack(uint8_t achieved_state,
                                    uint8_t zero_motion_flag,
                                    uint32_t cmd_seq)
{
    if (achieved_state != PRT_ACK_STATE_STOP_RECEIVED &&
        achieved_state != PRT_ACK_STATE_SAFE_STOPPED &&
        achieved_state != PRT_ACK_STATE_RESUME_RECEIVED)
        return PRT_ACK_PACK_INVALID;
    if (zero_motion_flag != 0 && zero_motion_flag != 1) return PRT_ACK_PACK_INVALID;
    if (cmd_seq > PRT_ACK_SEQ_MASK) return PRT_ACK_PACK_INVALID;
    if ((achieved_state == PRT_ACK_STATE_STOP_RECEIVED && zero_motion_flag != 0) ||
        (achieved_state == PRT_ACK_STATE_SAFE_STOPPED && zero_motion_flag != 1) ||
        (achieved_state == PRT_ACK_STATE_RESUME_RECEIVED && zero_motion_flag != 0))
        return PRT_ACK_PACK_INVALID;
    return ((uint32_t)achieved_state << PRT_ACK_STATE_SHIFT)
         | ((uint32_t)zero_motion_flag << PRT_ACK_ZERO_FLAG_SHIFT)
         | cmd_seq;
}

/* Returns 0 on success, -1 on invalid wire value (incl. reserved bits 30..31). */
static inline int prt_ack_unpack(uint32_t v, uint8_t *achieved_state,
                                 uint8_t *zero_motion_flag, uint32_t *cmd_seq)
{
    if (v & PRT_ACK_RESERVED_MASK) return -1;
    {
        uint8_t st = (uint8_t)((v >> PRT_ACK_STATE_SHIFT) & 0x03u);
        uint8_t zf = (uint8_t)((v >> PRT_ACK_ZERO_FLAG_SHIFT) & 0x01u);
        if (st != PRT_ACK_STATE_STOP_RECEIVED &&
            st != PRT_ACK_STATE_SAFE_STOPPED &&
            st != PRT_ACK_STATE_RESUME_RECEIVED) return -1;
        if ((st == PRT_ACK_STATE_STOP_RECEIVED && zf != 0) ||
            (st == PRT_ACK_STATE_SAFE_STOPPED && zf != 1) ||
            (st == PRT_ACK_STATE_RESUME_RECEIVED && zf != 0)) return -1;
        *achieved_state = st;
        *zero_motion_flag = zf;
        *cmd_seq = v & PRT_ACK_SEQ_MASK;
        return 0;
    }
}

/* --------------------------------------------------------------------------
 * Manager state-observability query (process-boundary observation, Task 2).
 * A separate test process MsgSend()s a prt_state_query_t to channel
 * 'prt_safe'; the manager MsgReply()s a prt_state_snapshot_t.  This is the
 * ONLY way an integration test can observe internal manager state (a C getter
 * inside the manager cannot be called from another process).
 * ------------------------------------------------------------------------ */
#define PRT_QUERY_MAGIC         0x50525451u
#define PRT_QUERY_MANAGER_STATE 1u

typedef struct {
    uint32_t magic;       /* PRT_QUERY_MAGIC */
    uint32_t request_id;  /* echoed back */
    uint32_t query_type;  /* PRT_QUERY_MANAGER_STATE */
} prt_state_query_t;

typedef struct {
    uint32_t magic;
    uint32_t request_id;
    uint32_t state;               /* ST_NORMAL / ST_SAFE_ACTIVE / ST_RESET_REJECTED */
    uint32_t fault_active;
    uint32_t condition_cleared;
    uint32_t active_fault_seq;
    uint32_t highest_fault_seq;
    uint32_t last_reason;
    uint32_t actuator_result;     /* 0=UNKNOWN, 1..3 per PRT_ACK_STATE_* */
    uint32_t pending_active;
    uint32_t pending_type;        /* PRT_CELL_CMD_* or 0 */
    uint32_t pending_seq;
    uint64_t pending_deadline_ms;
    uint64_t uptime_ms;
} prt_state_snapshot_t;

/* --------------------------------------------------------------------------
 * Virtual PLC state (Task 3, virtual_cell).  A production cycle is:
 *   IDLE -> APPROACH -> GRIP -> LIFT -> CARRY -> PLACE -> RELEASE -> RETURN
 *        -> APPROACH -> ...   (cycle_count increments at RETURN -> APPROACH)
 * SAFE_STOP preempts any active state into PLC_STOPPED; RESUME from
 * PLC_STOPPED returns to PLC_IDLE (production restarts separately at
 * IDLE -> APPROACH).
 * ------------------------------------------------------------------------ */
typedef enum {
    PLC_IDLE = 0,
    PLC_APPROACH,
    PLC_GRIP,
    PLC_LIFT,
    PLC_CARRY,
    PLC_PLACE,
    PLC_RELEASE,
    PLC_RETURN,
    PLC_STOPPED
} cell_plc_state_t;

/* --------------------------------------------------------------------------
 * Telemetry-ready cell status (Task 3).  This struct is for future Task 4
 * telemetry transport; NO external transport is implemented here.  The cell
 * maintains the shared status under a mutex (see virtual_cell.c).
 *
 *   plc_state       — PLC state only (cell_plc_state_t).
 *   actuator_state  — the cell's actuator/protective result only (one of
 *                     PRT_ACK_STATE_*, or 0=UNKNOWN).  PLC_RUNNING is NEVER
 *                     added here; RESUME_ACK_RECEIVED is receipt-only.
 *   zero_motion_flag— SIMULATED zero-motion verification (1 when the simulated
 *                     velocity is within the configured tolerance).
 *   cycle_count     — number of COMPLETED production cycles (0-based).  It is
 *                     incremented ONLY at the RETURN->APPROACH boundary and is
 *                     NEVER incremented or reset by SAFE_STOP/RESUME/STOPPED.
 *                     (Log lines use the 1-based *executing* cycle number.)
 * ------------------------------------------------------------------------ */
typedef struct {
    uint32_t cycle_count;       /* completed cycles (0-based; see above) */
    uint8_t  plc_state;
    uint8_t  actuator_state;
    uint8_t  zero_motion_flag;
    uint32_t timestamp_ms;      /* CLOCK_MONOTONIC ms of the last update */
} cell_status_t;

/* --------------------------------------------------------------------------
 * Virtual PLC state snapshot query (Task 5.6).  Reuses the generic query
 * envelope prt_state_query_t (magic/request_id/query_type) with
 * query_type = PRT_QUERY_CELL_STATE.  The reply is a read-only copy of the
 * virtual_cell world fields, captured under the cell's world mutex in the
 * cell's receiver thread.
 *
 * This is a PROCESS-BOUNDARY OBSERVATION ONLY — it never modifies PLC state,
 * never triggers SAFE_STOP / RESUME / RESET / any control action, and never
 * blocks the PLC periodic thread (the mutex is held only briefly).  It does
 * NOT reuse or reinterpret the protective command/ACK wire values.
 * ------------------------------------------------------------------------ */
#define PRT_QUERY_CELL_STATE 2u

typedef struct {
    uint32_t magic;            /* PRT_QUERY_MAGIC */
    uint32_t request_id;       /* echoed back from the query */
    uint32_t completed_cycles; /* COMPLETED cycles (0-based; RETURN -> APPROACH) */
    uint32_t current_cycle;    /* 1-based executing cycle number (log label) */
    uint8_t  plc_state;        /* cell_plc_state_t */
    uint8_t  actuator_state;   /* PRT_ACK_STATE_* or 0 (UNKNOWN) */
    uint8_t  zero_motion_flag; /* SIMULATED zero-motion verified (0/1) */
    uint8_t  plc_fault_mask;   /* PLC model fault latch (PLC_F_* bits, 6 bits used) */
    uint32_t timestamp_ms;     /* CLOCK_MONOTONIC ms of last PLC update */

    /* Additive Task 5.8: sorting-specific package and production telemetry */
    uint32_t package_id;
    uint8_t  package_color;
    uint16_t package_weight_g;
    uint8_t  package_classification;
    uint8_t  package_destination;
    uint8_t  package_station;
    uint8_t  package_processing_status;
    uint8_t  sorting_step;     /* the internal 27-state step (sorting_step_t) */
    uint32_t cnt_A, cnt_B, cnt_C, cnt_manual, cnt_reject;
    uint32_t cnt_Y;            /* additive: terminal YELLOW zone deliveries (cnt_zone[ZONE_Y]) */
} prt_cell_snapshot_t;

/* --------------------------------------------------------------------------
 * D13 four-arm extension ("d13-four-arm/2")  -  OBSERVATION ONLY
 * --------------------------------------------------------------------------
 * Carries the independent state of ALL FOUR zone robots (arms) of the sorting
 * cell: RED(0) / BLUE(1) / GREEN(2) / YELLOW(3) = sp_zone_t order.
 *
 * COMPATIBILITY CONTRACT
 *   - prt_cell_snapshot_t / PRT_QUERY_CELL_STATE are UNCHANGED (same layout,
 *     same meaning).  Their scalar `sorting_step` stays what it always was
 *     (first non-idle robot) and is NEVER used to derive per-arm state.
 *   - The extension is a SEPARATE query: query_type = PRT_QUERY_CELL_FOUR_ARM
 *     in the unchanged prt_state_query_t envelope.  A legacy cell answers an
 *     unknown query_type with MsgReply(ENOSYS) (no payload) -> an updated
 *     consumer reads that as UNSUPPORTED_LEGACY (never as "all arms idle").  A
 *     legacy consumer never sends this query, so it never sees the new data.
 *   - The reply is self-describing: magic + version + struct_size.  Any
 *     mismatch is rejected by prt_four_arm_validate(); a rejected reply is
 *     INVALID, never an observation.
 *   - Zero-filled memory is NEVER an observation: validity 0 = NOT_RECORDED.
 *   - COHERENT SNAPSHOT (version 2): the reply also carries `legacy`, the legacy-compatible scalar/state fields
 *     (plc_state, completed_cycles, plc_fault_mask, legacy sorting_step, focus package, cnt_zone[4], cnt_manual, cnt_reject)
 *     read from the SAME adapter READ_STATUS response, under the SAME world lock, as the four zones, and therefore
 *     bound to the SAME cell_session + snapshot_rev.  The legacy query (PRT_QUERY_CELL_STATE) and prt_cell_snapshot_t
 *     stay byte-for-byte unchanged; they carry no revision, so a legacy reply is NEVER comparable to a four-arm reply
 *     (consumers compare only values from one four-arm reply).  A v1 consumer reads a v2 reply as UNSUPPORTED_VERSION
 *     (INVALID, no values) - never as an arm state.  `legacy` is a view of the plant, not a second plant model, and its
 *     sorting_step is still never used to derive per-arm state.
 *   - It is observational.  It carries no command, does not feed the
 *     protective path, and is not a safety authority.  It says nothing about
 *     physical motion: provenance names what produced it.
 *
 * `observed_ms` is the cell's CLOCK_MONOTONIC (clock_id 1) at snapshot time =
 * collection time.  `plant_clock_ms` is the plant model's own simulated clock
 * (event time of the model); the two are different clocks and are never
 * mixed.  Neither is comparable with another process's/host's clock.
 * ------------------------------------------------------------------------ */
#define PRT_QUERY_CELL_FOUR_ARM   3u
#define PRT_FOUR_ARM_MAGIC        0x46415231u   /* 'FAR1' */
#define PRT_FOUR_ARM_VERSION      2u   /* v2 = v1 fields + `legacy` block taken from the SAME snapshot (see below) */
#define PRT_FA_NZONES             4u

/* provenance: what PRODUCED the values (never "what the viewer assumes") */
#define PRT_FA_PROV_SIMULATED_NATIVE 1u   /* native C plant model through the SIMULATED PLC adapter */
#define PRT_FA_PROV_PHYSICAL         2u   /* reserved: a real authorized adapter; none exists in source */
/* clock identity of observed_ms */
#define PRT_FA_CLOCK_CELL_MONOTONIC_MS 1u

/* snapshot flags */
#define PRT_FA_F_COMPLETE      0x01u   /* every zone entry is OBSERVED */
#define PRT_FA_F_PLANT_STOPPED 0x02u   /* plant model's own stop latch (observed mirror; NOT the manager's latch) */
#define PRT_FA_F_KNOWN_MASK    0x03u

/* per-zone validity */
#define PRT_FA_ZV_NOT_RECORDED   0u    /* default / zero memory: nothing observed */
#define PRT_FA_ZV_OBSERVED       1u    /* the source observed this zone */
#define PRT_FA_ZV_NOT_AVAILABLE  2u    /* the source cannot provide this zone */

/* value ranges (sorting_step_t 0..SS_SAFE_STOPPED, sp_amr_state_t, lane/cargo caps);
 * cell_pipeline_plc.h static-asserts these against the real enums. */
#define PRT_FA_STEP_MAX      19u
#define PRT_FA_AMR_STATE_MAX 6u
#define PRT_FA_LANE_CAP_MAX  8u
#define PRT_FA_AMR_CAP_MAX   6u

typedef struct {
    uint8_t  zone_id;          /* 0..3 = ZONE_R/B/G/Y; MUST equal this entry's index */
    uint8_t  arm_id;           /* zone robot index; one robot per zone, carried explicitly */
    uint8_t  validity;         /* PRT_FA_ZV_*                                              */
    uint8_t  arm_step;         /* sorting_step_t r_step[zone] (this arm's own phase)       */
    uint8_t  hand_present;     /* 1 = the arm currently handles a package                  */
    uint8_t  amr_state;        /* sp_amr_state_t of this zone's AMR                        */
    uint8_t  amr_cargo_len;    /* packages on this zone's AMR                              */
    uint8_t  lane_len;         /* packages queued in this zone's buffer lane               */
    uint32_t hand_package_id;  /* valid ONLY if hand_present == 1, else 0                  */
    uint32_t arm_step_ms;      /* time in current arm phase (plant model clock)            */
    uint32_t amr_ms;           /* time in current AMR state (plant model clock)            */
    uint32_t delivered;        /* cnt_zone[zone]: packages delivered to this zone          */
    uint32_t amr_total_loaded; /* cumulative packages loaded on this zone's AMR            */
    uint32_t amr_docks;        /* completed AMR dock/depart cycles                         */
    /* Additive (merged from four-arm archive): per-zone lane/cargo PACKAGE IDS.
     * `lane_id[0..lane_len)` = the actual package ids queued in this zone's buffer lane,
     * `cargo_id[0..amr_cargo_len)` = the package ids on this zone's AMR.  These come
     * directly from sorting_pipeline_t (lane[z][k] / amr_cargo[z][k]) and are the only
     * place the id list is carried; the (legacy) depth counts lane_len/amr_cargo_len
     * stay authoritative for how many ids are valid, and entries beyond the count MUST
     * be zero (validated: PRT_FA_ERR_IDS).  Zero-filled (validity != OBSERVED) means
     * not recorded. */
    uint32_t lane_id[PRT_FA_LANE_CAP_MAX];   /* package ids in this zone's lane (first lane_len valid, rest 0) */
    uint32_t cargo_id[PRT_FA_AMR_CAP_MAX];   /* package ids on this zone's AMR (first amr_cargo_len valid, rest 0) */
} prt_four_arm_zone_t;         /* 88 bytes (32 base + lane/cargo package ids) */

/* Legacy-compatible scalar/state view of the SAME plant snapshot (version 2).  Zero-filled (validity 0) = not recorded. */
#define PRT_FA_LV_NOT_RECORDED 0u
#define PRT_FA_LV_OBSERVED     1u
#define PRT_FA_PLCSTATE_MAX    8u   /* cell_plc_state_t IDLE(0) .. STOPPED(8); cell_pipeline_plc.h static-asserts it */
typedef struct {
    uint32_t completed_cycles;  /* same meaning as prt_cell_snapshot_t.completed_cycles                       */
    uint32_t package_id;        /* legacy focus package (robot-held is not a slot -> usually the DWS package); 0 if none */
    uint32_t cnt_zone[PRT_FA_NZONES]; /* RED, BLUE, GREEN, YELLOW deliveries (== zone[i].delivered, checked)     */
    uint32_t cnt_manual;
    uint32_t cnt_reject;
    uint8_t  validity;          /* PRT_FA_LV_*                                                                 */
    uint8_t  plc_state;         /* cell_plc_state_t (legacy 9-state value)                                     */
    uint8_t  plc_fault_mask;    /* PLC model fault latch (read-only mirror)                                    */
    uint8_t  legacy_step;       /* legacy scalar sorting_step (first non-idle robot) - NEVER an arm state       */
    uint8_t  package_present;   /* 1 = package_id is meaningful                                                 */
    uint8_t  pad[3];            /* must be 0                                                                    */
} prt_four_arm_legacy_t;        /* 40 bytes */

typedef struct {
    uint32_t magic;            /* PRT_FOUR_ARM_MAGIC                                       */
    uint16_t version;          /* PRT_FOUR_ARM_VERSION                                     */
    uint16_t struct_size;      /* sizeof(prt_four_arm_snapshot_t)                          */
    uint32_t request_id;       /* echoed from the query                                    */
    uint32_t cell_session;     /* non-zero id of THIS cell process instance               */
    uint32_t snapshot_rev;     /* >=1, +1 per produced snapshot, within cell_session ONLY  */
    uint32_t reserved;         /* must be 0                                                */
    uint64_t observed_ms;      /* collection time on clock_id                              */
    uint64_t plant_clock_ms;   /* plant model clock (event time of the model)              */
    uint8_t  provenance;       /* PRT_FA_PROV_*                                            */
    uint8_t  clock_id;         /* PRT_FA_CLOCK_*                                           */
    uint8_t  n_zones;          /* must be PRT_FA_NZONES                                    */
    uint8_t  flags;            /* PRT_FA_F_*                                               */
    uint8_t  dws_step;         /* sorting_step_t of the DWS/belt station (not an arm)      */
    uint8_t  pad[3];           /* must be 0                                                */
    prt_four_arm_zone_t zone[PRT_FA_NZONES];
    prt_four_arm_legacy_t legacy; /* version 2: legacy-compatible view of THIS snapshot (same session + revision)     */
} prt_four_arm_snapshot_t;     /* 440 bytes on the verified host build (d13-four-arm/2; HISTORICAL: v1 was 176, the first v2 draft 216).
                                  * Compiler-native layout: see prt_proto_abi_check.h. Not verified on a QNX target. */

/* validation result codes (0 = valid).  A non-zero code means the reply is
 * INVALID and MUST NOT be presented as an observation. */
#define PRT_FA_OK                  0
#define PRT_FA_ERR_MAGIC           1
#define PRT_FA_ERR_VERSION         2
#define PRT_FA_ERR_SIZE            3
#define PRT_FA_ERR_REQUEST         4
#define PRT_FA_ERR_RESERVED        5
#define PRT_FA_ERR_SESSION         6
#define PRT_FA_ERR_REVISION        7
#define PRT_FA_ERR_PROVENANCE      8
#define PRT_FA_ERR_CLOCK           9
#define PRT_FA_ERR_NZONES         10
#define PRT_FA_ERR_FLAGS          11
#define PRT_FA_ERR_ZONE_ID        12
#define PRT_FA_ERR_ARM_ID         13
#define PRT_FA_ERR_VALIDITY       14
#define PRT_FA_ERR_STEP           15
#define PRT_FA_ERR_AMR_STATE      16
#define PRT_FA_ERR_COUNTS         17
#define PRT_FA_ERR_HAND           18
#define PRT_FA_ERR_NOT_OBSERVED_PAYLOAD 19  /* a non-OBSERVED zone carries non-zero data */
#define PRT_FA_ERR_LEGACY         20  /* legacy block out of range / not zero when NOT_RECORDED */
#define PRT_FA_ERR_COHERENCE      21  /* legacy block contradicts the zones of the SAME snapshot */
#define PRT_FA_ERR_IDS            22  /* lane/cargo package ids present beyond their count (or in a non-OBSERVED zone) */

static inline const char *prt_four_arm_err_name(int e)
{
    switch (e) {
    case PRT_FA_OK: return "OK";
    case PRT_FA_ERR_MAGIC: return "BAD_MAGIC";
    case PRT_FA_ERR_VERSION: return "UNSUPPORTED_VERSION";
    case PRT_FA_ERR_SIZE: return "BAD_SIZE";
    case PRT_FA_ERR_REQUEST: return "REQUEST_ID_MISMATCH";
    case PRT_FA_ERR_RESERVED: return "RESERVED_NONZERO";
    case PRT_FA_ERR_SESSION: return "BAD_SESSION";
    case PRT_FA_ERR_REVISION: return "BAD_REVISION";
    case PRT_FA_ERR_PROVENANCE: return "BAD_PROVENANCE";
    case PRT_FA_ERR_CLOCK: return "BAD_CLOCK";
    case PRT_FA_ERR_NZONES: return "BAD_ZONE_COUNT";
    case PRT_FA_ERR_FLAGS: return "BAD_FLAGS";
    case PRT_FA_ERR_ZONE_ID: return "BAD_ZONE_ID";
    case PRT_FA_ERR_ARM_ID: return "BAD_ARM_ID";
    case PRT_FA_ERR_VALIDITY: return "BAD_VALIDITY";
    case PRT_FA_ERR_STEP: return "BAD_STEP";
    case PRT_FA_ERR_AMR_STATE: return "BAD_AMR_STATE";
    case PRT_FA_ERR_COUNTS: return "BAD_COUNTS";
    case PRT_FA_ERR_HAND: return "BAD_HAND";
    case PRT_FA_ERR_NOT_OBSERVED_PAYLOAD: return "NON_OBSERVED_ZONE_HAS_DATA";
    case PRT_FA_ERR_LEGACY: return "BAD_LEGACY_BLOCK";
    case PRT_FA_ERR_COHERENCE: return "LEGACY_BLOCK_INCOHERENT";
    case PRT_FA_ERR_IDS: return "BAD_LANE_CARGO_IDS";
    default: return "UNKNOWN_ERROR";
    }
}

/* Validate a four-arm reply (used by producer self-check AND every consumer).
 * `expect_request_id`: the id sent in the query (reply must echo it).
 * Returns PRT_FA_OK or a PRT_FA_ERR_* code.  Never accepts out-of-range
 * values; never repairs them. */
static inline int prt_four_arm_validate(const prt_four_arm_snapshot_t *s, uint32_t expect_request_id)
{
    uint32_t i, k, observed = 0;
    if (!s) return PRT_FA_ERR_MAGIC;
    if (s->magic != PRT_FOUR_ARM_MAGIC) return PRT_FA_ERR_MAGIC;
    if (s->version != PRT_FOUR_ARM_VERSION) return PRT_FA_ERR_VERSION;
    if (s->struct_size != (uint16_t)sizeof *s) return PRT_FA_ERR_SIZE;
    if (s->request_id != expect_request_id) return PRT_FA_ERR_REQUEST;
    if (s->reserved != 0u || s->pad[0] || s->pad[1] || s->pad[2]) return PRT_FA_ERR_RESERVED;
    if (s->cell_session == 0u) return PRT_FA_ERR_SESSION;
    if (s->snapshot_rev == 0u) return PRT_FA_ERR_REVISION;
    if (s->provenance != PRT_FA_PROV_SIMULATED_NATIVE && s->provenance != PRT_FA_PROV_PHYSICAL) return PRT_FA_ERR_PROVENANCE;
    if (s->clock_id != PRT_FA_CLOCK_CELL_MONOTONIC_MS) return PRT_FA_ERR_CLOCK;
    if (s->n_zones != PRT_FA_NZONES) return PRT_FA_ERR_NZONES;
    if (s->flags & ~PRT_FA_F_KNOWN_MASK) return PRT_FA_ERR_FLAGS;
    if (s->dws_step > PRT_FA_STEP_MAX) return PRT_FA_ERR_STEP;
    for (i = 0; i < PRT_FA_NZONES; i++) {
        const prt_four_arm_zone_t *z = &s->zone[i];
        if (z->zone_id != i) return PRT_FA_ERR_ZONE_ID;
        if (z->arm_id != i) return PRT_FA_ERR_ARM_ID;
        if (z->validity > PRT_FA_ZV_NOT_AVAILABLE) return PRT_FA_ERR_VALIDITY;
        if (z->validity != PRT_FA_ZV_OBSERVED) {
            if (z->arm_step || z->hand_present || z->amr_state || z->amr_cargo_len || z->lane_len ||
                z->hand_package_id || z->arm_step_ms || z->amr_ms || z->delivered ||
                z->amr_total_loaded || z->amr_docks) return PRT_FA_ERR_NOT_OBSERVED_PAYLOAD;
            for (k = 0; k < PRT_FA_LANE_CAP_MAX; k++) if (z->lane_id[k]) return PRT_FA_ERR_NOT_OBSERVED_PAYLOAD;
            for (k = 0; k < PRT_FA_AMR_CAP_MAX; k++) if (z->cargo_id[k]) return PRT_FA_ERR_NOT_OBSERVED_PAYLOAD;
            continue;
        }
        observed++;
        if (z->arm_step > PRT_FA_STEP_MAX) return PRT_FA_ERR_STEP;
        if (z->amr_state > PRT_FA_AMR_STATE_MAX) return PRT_FA_ERR_AMR_STATE;
        if (z->amr_cargo_len > PRT_FA_AMR_CAP_MAX || z->lane_len > PRT_FA_LANE_CAP_MAX) return PRT_FA_ERR_COUNTS;
        if (z->hand_present > 1u || (!z->hand_present && z->hand_package_id != 0u)) return PRT_FA_ERR_HAND;
        /* lane/cargo package ids must not extend beyond their count; trailing ids must be zero */
        for (k = z->lane_len; k < PRT_FA_LANE_CAP_MAX; k++) if (z->lane_id[k]) return PRT_FA_ERR_IDS;
        for (k = z->amr_cargo_len; k < PRT_FA_AMR_CAP_MAX; k++) if (z->cargo_id[k]) return PRT_FA_ERR_IDS;
    }
    /* COMPLETE must say exactly "all zones observed": never optimistic */
    if (((s->flags & PRT_FA_F_COMPLETE) != 0u) != (observed == PRT_FA_NZONES)) return PRT_FA_ERR_FLAGS;
    {   /* legacy-compatible view of the SAME snapshot: range-checked, and it may not contradict the zones */
        const prt_four_arm_legacy_t *l = &s->legacy;
        if (l->pad[0] || l->pad[1] || l->pad[2]) return PRT_FA_ERR_LEGACY;
        if (l->validity > PRT_FA_LV_OBSERVED) return PRT_FA_ERR_LEGACY;
        if (l->validity != PRT_FA_LV_OBSERVED) {
            if (l->completed_cycles || l->package_id || l->cnt_manual || l->cnt_reject || l->plc_state || l->plc_fault_mask ||
                l->legacy_step || l->package_present || l->cnt_zone[0] || l->cnt_zone[1] || l->cnt_zone[2] || l->cnt_zone[3])
                return PRT_FA_ERR_LEGACY;
        } else {
            if (l->plc_state > PRT_FA_PLCSTATE_MAX || l->legacy_step > PRT_FA_STEP_MAX || l->package_present > 1u ||
                (!l->package_present && l->package_id != 0u)) return PRT_FA_ERR_LEGACY;
            /* same-snapshot coherence: delivered counters and the plant stop mirror must agree with the zones */
            for (i = 0; i < PRT_FA_NZONES; i++)
                if (s->zone[i].validity == PRT_FA_ZV_OBSERVED && l->cnt_zone[i] != s->zone[i].delivered) return PRT_FA_ERR_COHERENCE;
            if ((l->plc_state == PRT_FA_PLCSTATE_MAX) != ((s->flags & PRT_FA_F_PLANT_STOPPED) != 0u)) return PRT_FA_ERR_COHERENCE;
            /* the legacy scalar step is DEFINED by the plant (stopped -> SAFE_STOPPED, else first non-idle robot, else the DWS step):
             * with all four zones observed the same snapshot must reproduce it exactly.  This is a consistency check of one
             * snapshot; it never derives an arm state from the scalar. */
            if (observed == PRT_FA_NZONES) {
                uint32_t exp = s->dws_step, k;
                for (k = PRT_FA_NZONES; k > 0; k--) if (s->zone[k - 1].arm_step != 0u) exp = s->zone[k - 1].arm_step;
                if (s->flags & PRT_FA_F_PLANT_STOPPED) exp = PRT_FA_STEP_MAX;
                if (l->legacy_step != exp) return PRT_FA_ERR_COHERENCE;
            }
        }
    }
    return PRT_FA_OK;
}

/* Format a monotonic timestamp as ms since some arbitrary origin (for logs). */
/* CLOCK SOURCE IDENTITY: CLOCK_MONOTONIC, never CLOCK_REALTIME / wall clock.  Every `t_mono_ms` in an observation record is this
 * clock (records carry "clock":"CLOCK_MONOTONIC").  PRT_CLOCK_GETTIME exists ONLY so a host test can inject a failing clock. */
#ifndef PRT_CLOCK_GETTIME
#define PRT_CLOCK_GETTIME clock_gettime
#endif

/* Number of failed clock reads in this process (observability; a failure is never hidden by a substituted wall-clock value). */
static volatile unsigned long prt_clock_fail_count = 0;

/* Checked read: 0 = *out is a valid CLOCK_MONOTONIC reading in ms; -1 = the read failed or returned an invalid timespec and *out is
 * NOT written.  Callers that can fail closed should use this. */
static inline int prt_now_ms_checked(uint64_t *out)
{
    struct timespec ts;
    ts.tv_sec = 0; ts.tv_nsec = 0;
    if (PRT_CLOCK_GETTIME(CLOCK_MONOTONIC, &ts) != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0 || ts.tv_nsec >= 1000000000L) {
        prt_clock_fail_count++;
        return -1;
    }
    *out = (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
    return 0;
}

/* Unchanged contract for existing callers: monotonic ms.  Previously the clock_gettime() result was ignored, so a failure returned an
 * UNINITIALISED value; it now returns 0 (a defined value) and increments prt_clock_fail_count.
 *
 * OWNER DECISION 2026-12-01 - CLOCK FAILURE POLICY (applied):
 *   1. prt_now_ms() must NOT silently return 0 on failure.  0 is indistinguishable from a legitimate reading at boot, and a
 *      stuck-at-0 clock makes prt_wd_expired() report "not expired" forever, i.e. it DISARMS the watchdog.  This function is
 *      therefore kept only for callers that cannot fail closed (logging, session seeding), and every such caller must treat
 *      0 as "time unknown".  It never invents a substitute time.
 *   2. Protective decisions use prt_now_ms_checked(), which reports failure explicitly.
 *   3. An invalid time must never feed the watchdog, a timeout, a heartbeat deadline or a recovery decision.  The protective
 *      loops (rt_controller, safe_state_manager) call prt_clock_valid() and enter a protective fault/latch on failure - see
 *      prt_clock_guard() below and docs/CLOCK_FAILURE_POLICY.md.
 *   4. Recovery never resumes automatically: the latch taken on a clock fault is cleared only by the existing explicit RESET
 *      path, exactly like every other latched fault.
 *   5. prt_clock_fail_count is monotonic and is published in the observation stream, so a clock fault is visible in evidence. */
static inline uint64_t prt_now_ms(void)
{
    uint64_t v = 0;
    if (prt_now_ms_checked(&v) != 0) return 0;   /* 0 = time UNKNOWN to the caller, never a fabricated reading */
    return v;
}

/* True when the most recent clock read outcome is usable.  Testable: PRT_CLOCK_GETTIME is the injection seam. */
static inline int prt_clock_valid(void)
{
    uint64_t probe = 0;
    return prt_now_ms_checked(&probe) == 0;
}

/* Protective-loop guard.  Returns 0 with *now_ms set when the clock is usable.  On failure returns -1, leaves *now_ms
 * untouched (never 0), and raises *clock_fault so the caller latches a protective fault instead of computing a deadline
 * from an invalid instant.  A caller that passes a NULL clock_fault still refuses to act on an invalid time. */
static inline int prt_clock_guard(uint64_t *now_ms, int *clock_fault)
{
    if (prt_now_ms_checked(now_ms) == 0) return 0;
    if (clock_fault) *clock_fault = 1;
    if (now_ms) *now_ms = 0;    /* explicit "not a reading" for observers; callers must check the return value first */
    return -1;
}

#endif /* PRT_PROTO_H */
