/*
 * telemetry_bridge.c — PulseGuard RT · TASK 4 (M1) · snapshot-polling telemetry bridge
 * ============================================================================
 * An OBSERVER-ONLY process.  It is NOT part of the protective control path and
 * never influences protective decisions or actuator commands.  It polls the
 * safe_state_manager's existing process-boundary state query
 * (prt_state_query_t -> prt_state_snapshot_t on 'prt_safe') and exposes the
 * latest protective-state snapshot as a newline-delimited JSON stream on a TCP
 * port (default 7777), bound only to the VirtualBox host-only demo interface.
 *
 * Field provenance (strict — no fabricated values, no invented meanings):
 *   The manager snapshot struct (see prt_proto.h) contains EXACTLY:
 *     state, fault_active, condition_cleared, active_fault_seq,
 *     highest_fault_seq, last_reason, actuator_result, pending_active,
 *     pending_type, pending_seq, pending_deadline_ms, uptime_ms.
 *   The JSON below exposes only the contract-requested subset that genuinely
 *   exists in that snapshot.  Specifically:
 *     - "protective_state"    <- snap.state  (ST_NORMAL/ST_SAFE_ACTIVE/
 *                                                 ST_RESET_REJECTED)
 *     - "fault_active"        <- snap.fault_active
 *     - "condition_cleared"   <- snap.condition_cleared
 *     - "active_fault_seq"    <- snap.active_fault_seq
 *     - "highest_fault_seq"   <- snap.highest_fault_seq
 *     - "actuator_result"     <- snap.actuator_result (PRT_ACK_STATE_*)
 *     - "pending_cmd"         <- snap.pending_type (PRT_CELL_CMD_* or NONE)
 *     - "pending_cmd_seq"     <- snap.pending_seq
 *     - "stale"               <- query state (true when manager unavailable)
 *   reset_pending_finalize is an INTERNAL field of the manager's ack_ctrl_t;
 *   it is NOT exposed by the snapshot query.  It is therefore OMITTED from the
 *   first bridge version rather than fabricated.  PLC state and completed
 *   cycle count are owned by virtual_cell (prt_cell), NOT by the manager
 *   snapshot; they are likewise omitted.
 *
 * Additive capability declaration (schema v1.1, backward compatible):
 *   "capabilities":{"pipeline3":"NOT_CONFIGURED"}
 *   No pipeline-3 producer/channel exists in this build, so the declaration is
 *   NOT_CONFIGURED and NO package/robot/AMR pipeline fields are emitted.  Old
 *   clients ignore the extra key.  A future producer must first be verified on
 *   QNX; only then may this declaration and an additive pipeline block change.
 *
 * Snapshot polling (100 ms target):
 *   - The bridge polls via a dedicated thread.
 *   - A bounded, sender-side IPC timeout is used: the QNX _NTO_TIMEOUT_SEND
 *     flag is armed with TimerTimeout() immediately before EACH MsgSend(),
 *     so a hung/unresponsive manager cannot block the bridge indefinitely.
 *     (A manager-side MsgReceive timeout does NOT bound a caller's MsgSend;
 *     the timeout must be armed by the sender.  This is that sender-side
 *     mechanism, scoped to the send call only.)
 *   - When a query fails (manager absent / send timeout / bad reply):
 *       + the most recent VALID snapshot values are PRESERVED;
 *       + "stale" is set true;
 *       + the bridge keeps polling and automatically recovers when the
 *         manager becomes reachable again (stale -> false).
 *
 * TCP server (port 7777):
 *   - Binds ONLY to the host-only interface (default subnet 192.168.56.0/24,
 *     discovered at runtime via getifaddrs(); overridable with -a <ip> and
 *     -s <a.b.c.d/len>).  Never binds INADDR_ANY unless -a 0.0.0.0 is given.
 *   - Newline-delimited JSON (one snapshot per line).
 *   - On connection: sends the latest snapshot immediately; then periodically.
 *   - Bounded latest-value strategy: each client thread always sends the most
 *     recent buffered snapshot (old unsent snapshots are discarded).
 *   - A stalled/slow client is detected via select()+non-blocking send and is
 *     disconnected rather than allowed to block the polling thread (polling
 *     is a separate thread and is unaffected).
 *   - SIGTERM/SIGINT: clean shutdown (close listen socket, stop polling).
 *
 * BUILD (host cross-compile):
 *   qcc -O2 -Wall -Wextra -lsocket -o telemetry_bridge telemetry_bridge.c
 *
 * USAGE:
 *   telemetry_bridge [-p MS] [-P PORT] [-a IP] [-s SUBNET] [-m NAME] [-h]
 *     -p MS     poll interval in ms (default 100)
 *     -P PORT   TCP port (default 7777)
 *     -a IP     bind address override (default: discovered host-only address)
 *     -s CIDR   host-only subnet to auto-discover (default 192.168.56.0/24)
 *     -m NAME   manager named channel (default prt_safe)
 *     -h        help
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <time.h>
#include <pthread.h>
#include <fcntl.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <net/if.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include "prt_proto.h"
#include "prt_rt.h"

#define BRIDGE_DEFAULT_PORT      7777
#define BRIDGE_DEFAULT_POLL_MS   100
#define BRIDGE_TX_BUF            8192     /* raised from 4096: the additive four_arm block adds ~1.5 KB per line */
#define BRIDGE_MAX_PENDING_RETRY 50      /* max consecutive send-block retries before drop */
#define BRIDGE_RECV_CHUNK        64

/* ------------------------------------------------------------------ state - */
typedef struct {
    pthread_mutex_t lock;
    int      stale;
    uint64_t timestamp_ms;       /* mono ms of last poll attempt (see last_valid_ms for last VALID snapshot) */
    /* Additive identity/provenance (bridge's own bookkeeping; NOT target state): */
    uint64_t poll_seq;           /* increments once per poll iteration -> gap/restart detection by consumers */
    uint64_t last_valid_ms;      /* mono ms of the last VALID manager snapshot (0 + have_valid=0 until one exists) */
    int      have_valid;
    char     session[48];        /* "<pid>-<start mono ms>": identifies THIS bridge process instance */
    /* Observer health (the bridge's OWN bookkeeping about its TCP clients; NOT target/process state): */
    uint64_t clients_total;      /* connections accepted since this bridge instance started */
    uint32_t clients_active;     /* client threads currently running */
    uint64_t clients_dropped;    /* connections ended abnormally (send failure, stall, select/recv error) */
    uint64_t snapshots_skipped;  /* a send could not even start (socket full): that snapshot was superseded, not queued */
    uint64_t partial_sends;      /* lines that needed more than one send() call to leave the socket */
    uint32_t state;
    uint32_t fault_active;
    uint32_t condition_cleared;
    uint32_t active_fault_seq;
    uint32_t highest_fault_seq;
    uint32_t actuator_result;
    uint32_t pending_active;
    uint32_t pending_type;
    uint32_t pending_seq;

    /* Virtual PLC telemetry (Task 5.6 & Phase 1 sorting telemetry), independent of protective path. */
    int      plc_data_available; /* 1 = a valid cell snapshot was received */
    uint32_t plc_completed_cycles;
    uint32_t plc_current_cycle;
    uint8_t  plc_state;          /* cell_plc_state_t */
    uint32_t plc_timestamp_ms;   /* cell-reported mono ms of last PLC update */
    uint8_t  plc_fault_mask;     /* cell-reported PLC fault latch (observation only) */

    /* Additive Phase 1 sorting telemetry fields */
    uint32_t pkg_id;
    uint8_t  pkg_color;
    uint16_t pkg_weight_g;
    uint8_t  pkg_classification;
    uint8_t  pkg_destination;
    uint8_t  pkg_station;
    uint8_t  pkg_processing_status;
    uint8_t  sorting_step;
    uint32_t cnt_A, cnt_B, cnt_C, cnt_manual, cnt_reject;
    uint32_t cnt_Y;              /* direct terminal countersELLOW zone counter (cnt_zone[ZONE_Y]) */

    /* Additive observability (Stage B).  Valid only after the first good
     * manager snapshot; never fabricated. */
    int      mgr_valid;
    uint32_t mgr_last_reason;    /* PRT_REASON_* from the manager snapshot */
    uint64_t mgr_uptime_ms;      /* manager-reported uptime at last valid snapshot */
    /* Manager-query health: every failure is counted and its errno kept; nothing is silently relabelled. */
    uint32_t mq_fail_total;      /* failed manager queries since start */
    uint32_t mq_fail_consec;     /* consecutive failures (reset by a valid reply) */
    uint32_t mq_reconnects;      /* times the stale connection was dropped so name_open() can find the CURRENT manager */
    int      mq_last_errno;      /* errno of the most recent failure (0 = none yet) */
    /* Cell-query health (same lifecycle rules as the manager query; cumulative counters SATURATE, they never wrap to 0). */
    uint32_t cq_fail_total, cq_fail_consec, cq_reconnects;
    int      cq_last_errno;

    /* D13 four-arm extension (observation only).  fa_status is the bridge's own verdict about the LAST four-arm query;
     * fa_snap holds the last VALIDATED reply (never an invalid one).  Zero-initialised = BR_FA_NOT_POLLED. */
    int      fa_status;          /* BR_FA_* */
    int      fa_err;             /* PRT_FA_ERR_* when fa_status == BR_FA_INVALID */
    int      fa_have_snap;
    uint64_t fa_valid_ms;        /* bridge mono ms when fa_snap was received */
    prt_four_arm_snapshot_t fa_snap;
    uint32_t fa_session_changes; /* cell_session changed between two valid replies */
    uint32_t fa_rev_anomalies;   /* snapshot_rev did not increase within the same cell_session */
} bridge_state_t;

/* four-arm query verdicts (the bridge never maps any of them to an operating state) */
enum { BR_FA_NOT_POLLED = 0, BR_FA_OBSERVED, BR_FA_UNSUPPORTED_LEGACY, BR_FA_UNAVAILABLE_SOURCE,
       BR_FA_QUERY_FAILED, BR_FA_INVALID };
#define BR_FA_STALE_MS 1000u     /* a valid reply older than this, with the latest query not OBSERVED, is reported STALE */

/* Poll-thread liveness.  The poll thread is the ONLY writer of bs->stale.  If it stops making progress (blocked IPC, crash of the
 * thread, scheduling starvation) the last value it wrote would stay on the wire as stale:false forever.  A snapshot whose last poll
 * attempt is older than this is therefore reported stale by build_json itself.  0 = the poll thread has never run (unit tests that
 * build a state by hand): the rule is not applied, nothing is guessed. */
#ifndef BR_POLL_WATCHDOG_MS
#define BR_POLL_WATCHDOG_MS 2000u
#endif
#define BR_CONSEC_TIMEOUTS_RECONNECT 5u

/* Counters are cumulative history.  Saturate at UINT32_MAX instead of wrapping to 0 (a wrap would silently erase the failure record). */
static inline void br_sat_inc(uint32_t *c) { if (*c != UINT32_MAX) (*c)++; }

/* Failure bookkeeping shared by the manager and cell queries.  Returns 1 when the connection must be dropped and re-opened by name:
 * any error other than a plain timeout means the connection is dead (peer restarted: ESRCH/EBADF/...), and
 * BR_CONSEC_TIMEOUTS_RECONNECT consecutive timeouts also force a fresh name_open().  Caller holds bs->lock.  Never resets history. */
static inline int br_q_failure(uint32_t *total, uint32_t *consec, uint32_t *reconnects, int *last_errno, int qe)
{
    int drop = (qe != ETIMEDOUT);
    br_sat_inc(total); br_sat_inc(consec); *last_errno = qe;
    if (*consec >= BR_CONSEC_TIMEOUTS_RECONNECT) drop = 1;
    if (drop) br_sat_inc(reconnects);
    return drop;
}

/* Request ids correlate a reply to ITS query.  0 is never used (a zeroed/garbage reply must not match), and the counter wraps past it. */
static inline uint32_t br_next_request_id(uint32_t *ctr)
{
    uint32_t id = (*ctr)++;
    if (id == 0) id = (*ctr)++;
    return id;
}

static volatile sig_atomic_t g_quit = 0;
static void on_signal(int s) { (void)s; g_quit = 1; }

/* ------------------------------------------------------- enum string maps - */
static const char *state_name(uint32_t s)
{
    switch (s) {
    case 0: return "NORMAL";
    case 1: return "SAFE_STATE_ACTIVE";
    case 2: return "RESET_REJECTED";
    default: return "UNKNOWN";
    }
}
static const char *actuator_name(uint32_t a)
{
    switch (a) {
    case PRT_ACK_STATE_STOP_RECEIVED:   return "STOP_ACK_RECEIVED";
    case PRT_ACK_STATE_SAFE_STOPPED:    return "SAFE_STOPPED";
    case PRT_ACK_STATE_RESUME_RECEIVED: return "RESUME_ACK_RECEIVED";
    default: return "UNKNOWN";
    }
}
static const char *cmd_name(uint32_t t)
{
    switch (t) {
    case PRT_CELL_CMD_SAFE_STOP: return "SAFE_STOP";
    case PRT_CELL_CMD_RESUME:     return "RESUME";
    default: return "NONE";
    }
}
static const char *sorting_step_name(uint8_t s)
{
    static const char *const n[] = {
        "IDLE","INFEED","PACKAGE_DETECTED","IDENTIFICATION","WEIGHING",
        "WEIGHT_STABLE","CLASSIFICATION","ROUTE_SELECTION","CONVEYOR_INDEXING",
        "ROBOT_APPROACH","ROBOT_GRIP","ROBOT_LIFT","ROBOT_TRANSFER",
        "ROBOT_PLACE","DESTINATION_VERIFY","PACKAGE_COMPLETE","REJECT_ROUTE",
        "MANUAL_INSPECTION","PROCESS_FAULT","SAFE_STOPPED"
    };
    return s < 20u ? n[s] : "UNKNOWN";
}
static const char *pkg_color_name(uint8_t c)
{
    static const char *const n[] = { "GREEN", "BLUE", "RED", "YELLOW" };
    return c < 4u ? n[c] : "UNKNOWN";
}
static const char *pkg_dest_name(uint8_t d)
{
    static const char *const n[] = { "STATION_A", "STATION_B", "STATION_C", "MANUAL_INSPECTION", "REJECT" };
    return d < 5u ? n[d] : "UNKNOWN";
}

/* PLC state label for the observation-only "plc_state" field.  Mirrors the
 * cell_plc_state_t names used by virtual_cell.c (PLC_IDLE..PLC_STOPPED);
 * bounds-checked so an out-of-range snapshot value is reported as UNKNOWN
 * instead of indexing out of bounds.  Observation-only: no protocol change. */
static const char *plc_name(cell_plc_state_t s)
{
    static const char *const n[] = {
        "IDLE", "APPROACH", "GRIP", "LIFT", "CARRY", "PLACE",
        "RELEASE", "RETURN", "STOPPED"
    };
    return (unsigned)s < (unsigned)(sizeof n / sizeof n[0]) ? n[s] : "UNKNOWN";
}

static const char *reason_name(uint32_t r)
{
    switch (r) {
    case 0:                   return "NONE";
    case PRT_REASON_MISSED_HB: return "MISSED_HEARTBEAT";
    case PRT_REASON_OOB:       return "OUT_OF_BOUNDS";
    default:                   return "UNKNOWN";
    }
}

/* ------------------------------------------------------ JSON serialization - */
static const char *amr_state_name(uint8_t a)
{
    static const char *const n[] = { "NOT_PRESENT", "DOCKING", "DOCKED", "LOADING", "READY_TO_DEPART", "DELIVERING", "RETURNING" };
    return a < 7u ? n[a] : "UNKNOWN";
}

/* Build the additive "four_arm" object (leading comma included).  Statuses: OBSERVED | STALE | NOT_POLLED |
 * UNSUPPORTED_LEGACY_CELL | UNAVAILABLE_SOURCE | QUERY_FAILED | INVALID.  Zone values are emitted ONLY for a validated
 * reply (OBSERVED, or STALE with stale:true).  An INVALID / unavailable / legacy state NEVER carries zone values and is
 * never presented as idle.  Caller holds bs->lock.  Returns the number of bytes written (0 on overflow -> block omitted
 * and the consumer sees no four_arm key, i.e. a legacy-shaped line). */
static size_t build_four_arm_block(const bridge_state_t *bs, char *out, size_t cap)
{
    const uint64_t now = prt_now_ms();
    const char *status; const char *detail = "null"; char det[48];
    int with_values = 0, stale = 0;
    switch (bs->fa_status) {
    case BR_FA_OBSERVED: status = "OBSERVED"; with_values = bs->fa_have_snap; break;
    case BR_FA_UNSUPPORTED_LEGACY: status = "UNSUPPORTED_LEGACY_CELL"; break;
    case BR_FA_UNAVAILABLE_SOURCE: status = "UNAVAILABLE_SOURCE"; break;
    case BR_FA_QUERY_FAILED: status = "QUERY_FAILED"; break;
    case BR_FA_INVALID:
        status = "INVALID";
        snprintf(det, sizeof det, "\"%s\"", prt_four_arm_err_name(bs->fa_err)); detail = det;
        break;
    default: status = "NOT_POLLED"; break;
    }
    if (bs->fa_status != BR_FA_OBSERVED && bs->fa_status != BR_FA_UNSUPPORTED_LEGACY && bs->fa_status != BR_FA_NOT_POLLED &&
        bs->fa_status != BR_FA_INVALID && bs->fa_have_snap && now - bs->fa_valid_ms > BR_FA_STALE_MS) {
        status = "STALE"; stale = 1; with_values = 1;   /* last VALID values kept, explicitly flagged stale */
    }
    size_t n = (size_t)snprintf(out, cap,
        ", \"four_arm\":{\"schema\":\"d13-four-arm/2\",\"status\":\"%s\",\"detail\":%s,\"stale\":%s,"
        "\"cell_session_changes\":%u,\"revision_anomalies\":%u",
        status, detail, stale ? "true" : "false", (unsigned)bs->fa_session_changes, (unsigned)bs->fa_rev_anomalies);
    if (n >= cap) return 0;
    if (with_values) {
        const prt_four_arm_snapshot_t *s = &bs->fa_snap;
        n += (size_t)snprintf(out + n, cap - n,
            ",\"provenance\":\"%s\",\"clock\":\"CELL_CLOCK_MONOTONIC_MS\",\"cell_session\":%u,\"snapshot_rev\":%u,"
            "\"observed_ms\":%llu,\"plant_clock_ms\":%llu,\"age_ms\":%llu,\"complete\":%s,\"plant_stopped\":%s,"
            "\"dws_step\":\"%s\",\"zones\":[",
            s->provenance == PRT_FA_PROV_PHYSICAL ? "PHYSICAL" : "SIMULATED_NATIVE_VIA_SIMULATED_ADAPTER",
            (unsigned)s->cell_session, (unsigned)s->snapshot_rev, (unsigned long long)s->observed_ms,
            (unsigned long long)s->plant_clock_ms, (unsigned long long)(now - bs->fa_valid_ms),
            (s->flags & PRT_FA_F_COMPLETE) ? "true" : "false", (s->flags & PRT_FA_F_PLANT_STOPPED) ? "true" : "false",
            sorting_step_name(s->dws_step));
        for (uint32_t i = 0; i < PRT_FA_NZONES && n < cap; i++) {
            const prt_four_arm_zone_t *z = &s->zone[i];
            static const char *const zn[PRT_FA_NZONES] = { "RED", "BLUE", "GREEN", "YELLOW" };
            char hid[16];
            if (z->hand_present) snprintf(hid, sizeof hid, "%u", (unsigned)z->hand_package_id); else snprintf(hid, sizeof hid, "null");
            char ln[96] = ""; size_t m = 0;
            for (uint32_t k = 0; k < z->lane_len && k < PRT_FA_LANE_CAP_MAX && m < sizeof ln - 12; k++)
                m += (size_t)snprintf(ln + m, sizeof ln - m, "%s%u", k ? "," : "", (unsigned)z->lane_id[k]);
            char cg[80] = ""; size_t cm = 0;
            for (uint32_t k = 0; k < z->amr_cargo_len && k < PRT_FA_AMR_CAP_MAX && cm < sizeof cg - 12; k++)
                cm += (size_t)snprintf(cg + cm, sizeof cg - cm, "%s%u", k ? "," : "", (unsigned)z->cargo_id[k]);
            n += (size_t)snprintf(out + n, cap - n,
                "%s{\"zone\":\"%s\",\"arm\":%u,\"validity\":\"%s\",\"step\":\"%s\",\"hand_package_id\":%s,"
                "\"amr_state\":\"%s\",\"amr_cargo\":%u,\"lane_len\":%u,\"delivered\":%u,\"amr_total_loaded\":%u,"
                "\"amr_docks\":%u,\"step_ms\":%u,\"amr_ms\":%u,\"lane_ids\":[%s],\"cargo_ids\":[%s]}",
                i ? "," : "", zn[i], (unsigned)z->arm_id,
                z->validity == PRT_FA_ZV_OBSERVED ? "OBSERVED" : (z->validity == PRT_FA_ZV_NOT_AVAILABLE ? "NOT_AVAILABLE" : "NOT_RECORDED"),
                z->validity == PRT_FA_ZV_OBSERVED ? sorting_step_name(z->arm_step) : "NOT_RECORDED", hid,
                z->validity == PRT_FA_ZV_OBSERVED ? amr_state_name(z->amr_state) : "NOT_RECORDED",
                (unsigned)z->amr_cargo_len, (unsigned)z->lane_len, (unsigned)z->delivered, (unsigned)z->amr_total_loaded,
                (unsigned)z->amr_docks, (unsigned)z->arm_step_ms, (unsigned)z->amr_ms, ln, cg);
        }
        if (n < cap) n += (size_t)snprintf(out + n, cap - n, "]");
        /* Coherent legacy-compatible scalars: copied from the SAME validated reply (same cell_session + snapshot_rev as the
         * zones).  The top-level scalar fields of this line come from the legacy query, which carries NO revision: they are
         * therefore declared NOT_ESTABLISHED relative to this block and are never compared with it as if simultaneous. */
        if (n < cap) {
            const prt_four_arm_legacy_t *l = &s->legacy;
            if (l->validity == PRT_FA_LV_OBSERVED) {
                char pid[16];
                if (l->package_present) snprintf(pid, sizeof pid, "%u", (unsigned)l->package_id); else snprintf(pid, sizeof pid, "null");
                n += (size_t)snprintf(out + n, cap - n,
                    ",\"legacy_scalar\":{\"binding\":\"SAME_SNAPSHOT\",\"cell_session\":%u,\"snapshot_rev\":%u,\"plc_state\":%u,"
                    "\"completed_cycles\":%u,\"plc_fault_mask\":%u,\"legacy_step\":\"%s\",\"package_id\":%s,"
                    "\"cnt_zone\":[%u,%u,%u,%u],\"cnt_manual\":%u,\"cnt_reject\":%u}",
                    (unsigned)s->cell_session, (unsigned)s->snapshot_rev, (unsigned)l->plc_state, (unsigned)l->completed_cycles,
                    (unsigned)l->plc_fault_mask, sorting_step_name(l->legacy_step), pid,
                    (unsigned)l->cnt_zone[0], (unsigned)l->cnt_zone[1], (unsigned)l->cnt_zone[2], (unsigned)l->cnt_zone[3],
                    (unsigned)l->cnt_manual, (unsigned)l->cnt_reject);
            } else {
                n += (size_t)snprintf(out + n, cap - n, ",\"legacy_scalar\":{\"binding\":\"NOT_RECORDED\"}");
            }
        }
        if (n < cap) n += (size_t)snprintf(out + n, cap - n,
            ",\"toplevel_legacy_binding\":\"NOT_ESTABLISHED\",\"toplevel_legacy_binding_reason\":\"legacy query carries no snapshot revision\"");
    } else if (n < cap) {
        n += (size_t)snprintf(out + n, cap - n, ",\"zones\":null");
    }
    if (n < cap) n += (size_t)snprintf(out + n, cap - n, "}");
    return n < cap ? n : 0;
}

/* Effective staleness as reported on the wire: the poll thread's own verdict, OR'ed with the liveness watchdog.  Never turns a
 * stale snapshot fresh.  Caller holds bs->lock (or owns bs). */
static inline int br_effective_stale(const bridge_state_t *bs, uint64_t now_ms, int *stalled_out)
{
    int stalled = (bs->timestamp_ms != 0 && now_ms > bs->timestamp_ms && now_ms - bs->timestamp_ms > BR_POLL_WATCHDOG_MS);
    if (stalled_out) *stalled_out = stalled;
    return bs->stale || stalled;
}

static size_t build_json(const bridge_state_t *bs, char *out, size_t cap)
{
    int poll_stalled = 0;
    const int stale_eff = br_effective_stale(bs, prt_now_ms(), &poll_stalled);
    /* Virtual PLC fields are ADDITIVE (Task 5.6).  Preserve every existing
     * field and its meaning.  When the cell snapshot is unavailable we emit
     * plc_data_available=false and nulls for the PLC fields — we never reuse
     * a previous PLC state as current data and never fabricate a state or a
     * cycle count.  Protective telemetry is unaffected. */
    char cc[24], cur[24], tsp[24];
    const char *ccp, *curp, *tspp;
    char qplc[16];   /* quoted "plc_state" string, or JSON null */
    char fm[16], mr[40], mu[32];  /* additive: plc_fault_mask / manager_* (or null) */
    if (bs->plc_data_available) snprintf(fm, sizeof fm, "%u", (unsigned)bs->plc_fault_mask);
    else                        snprintf(fm, sizeof fm, "null");
    if (bs->mgr_valid) {
        snprintf(mr, sizeof mr, "\"%s\"", reason_name(bs->mgr_last_reason));
        snprintf(mu, sizeof mu, "%llu", (unsigned long long)bs->mgr_uptime_ms);
    } else {
        snprintf(mr, sizeof mr, "null");
        snprintf(mu, sizeof mu, "null");
    }
    if (bs->plc_data_available) {
        snprintf(cc, sizeof cc, "%u", (unsigned)bs->plc_completed_cycles);
        snprintf(cur, sizeof cur, "%u", (unsigned)bs->plc_current_cycle);
        snprintf(tsp, sizeof tsp, "%u", (unsigned)bs->plc_timestamp_ms);
        snprintf(qplc, sizeof qplc, "\"%s\"", plc_name(bs->plc_state));
        ccp = cc; curp = cur; tspp = tsp;
    } else {
        ccp = "null"; curp = "null"; tspp = "null";
        snprintf(qplc, sizeof qplc, "null");
    }

    /* Phase 1 sorting telemetry fields (additive) */
    char pkg_json[256];
    char cnt_json[128];
    if (bs->plc_data_available) {
        snprintf(pkg_json, sizeof pkg_json,
            "\"sorting_step\":\"%s\",\"package_id\":%u,\"package_color\":\"%s\","
            "\"package_weight_g\":%u,\"package_destination\":\"%s\",",
            sorting_step_name(bs->sorting_step),
            (unsigned)bs->pkg_id,
            pkg_color_name(bs->pkg_color),
            (unsigned)bs->pkg_weight_g,
            pkg_dest_name(bs->pkg_destination));
        snprintf(cnt_json, sizeof cnt_json,
            "\"cnt_A\":%u,\"cnt_B\":%u,\"cnt_C\":%u,\"cnt_manual\":%u,\"cnt_reject\":%u,\"cnt_Y\":%u,",
            (unsigned)bs->cnt_A, (unsigned)bs->cnt_B, (unsigned)bs->cnt_C,
            (unsigned)bs->cnt_manual, (unsigned)bs->cnt_reject,
            (unsigned)bs->cnt_Y);
    } else {
        snprintf(pkg_json, sizeof pkg_json,
            "\"sorting_step\":null,\"package_id\":null,\"package_color\":null,"
            "\"package_weight_g\":null,\"package_destination\":null,");
        snprintf(cnt_json, sizeof cnt_json,
            "\"cnt_A\":null,\"cnt_B\":null,\"cnt_C\":null,\"cnt_manual\":null,\"cnt_reject\":null,\"cnt_Y\":null,");
    }

    /* Additive pipeline-3 live block.  Direct terminal counters ONLY — never
     * inferred by subtraction.  Emitted ONLY when a fresh cell snapshot is
     * available (schema/source/timestamp present); otherwise the capability is
     * declared NOT_CONFIGURED/STALE and NO pipeline block is emitted.  The
     * block is additive and versioned; old clients ignore the extra key. */
    char p3_cap[24];
    char p3_block[512];
    if (bs->plc_data_available && !stale_eff) {
        snprintf(p3_cap, sizeof p3_cap, "\"LIVE\"");
        snprintf(p3_block, sizeof p3_block,
            ", \"pipeline3\":{\"schema\":\"pipeline-3-live\","
            "\"source\":\"QNX_SIMULATED\",\"timestamp\":%u,"
            "\"stale\":false,\"cell_state\":\"%s\",\"sorting_step\":\"%s\","
            "\"zones\":{\"RED\":%u,\"BLUE\":%u,\"GREEN\":%u,\"YELLOW\":%u},"
            "\"package_id\":%u,\"package_color\":\"%s\",\"package_destination\":\"%s\"}",
            (unsigned)bs->plc_timestamp_ms,
            plc_name(bs->plc_state),
            sorting_step_name(bs->sorting_step),
            (unsigned)bs->cnt_A, (unsigned)bs->cnt_B,
            (unsigned)bs->cnt_C, (unsigned)bs->cnt_Y,
            (unsigned)bs->pkg_id,
            pkg_color_name(bs->pkg_color),
            pkg_dest_name(bs->pkg_destination));
    } else if (bs->plc_data_available) {
        snprintf(p3_cap, sizeof p3_cap, "\"STALE\"");
        p3_block[0] = '\0';
    } else {
        snprintf(p3_cap, sizeof p3_cap, "\"NOT_CONFIGURED\"");
        p3_block[0] = '\0';
    }

    char fa_block[3328];
    if (build_four_arm_block(bs, fa_block, sizeof fa_block) == 0) fa_block[0] = '\0';   /* overflow: omit (legacy-shaped line) */
    {   /* additive manager-query health block (legacy readers ignore unknown keys) */
        size_t fl = strlen(fa_block);
        snprintf(fa_block + fl, sizeof fa_block - fl,
                 ", \"manager_query\":{\"fail_total\":%u,\"consecutive\":%u,\"reconnects\":%u,\"last_errno\":%d}",
                 (unsigned)bs->mq_fail_total, (unsigned)bs->mq_fail_consec, (unsigned)bs->mq_reconnects, bs->mq_last_errno);
    }
    {   /* additive bridge-health block: poll-thread liveness + cell-query lifecycle counters (cumulative, saturating) */
        size_t fl = strlen(fa_block);
        snprintf(fa_block + fl, sizeof fa_block - fl,
                 ", \"bridge_health\":{\"poll_stalled\":%s,\"watchdog_ms\":%u,\"cell_query\":{\"fail_total\":%u,\"consecutive\":%u,\"reconnects\":%u,\"last_errno\":%d}}",
                 poll_stalled ? "true" : "false", (unsigned)BR_POLL_WATCHDOG_MS,
                 (unsigned)bs->cq_fail_total, (unsigned)bs->cq_fail_consec, (unsigned)bs->cq_reconnects, bs->cq_last_errno);
    }

    char lvt[24];
    if (bs->have_valid) snprintf(lvt, sizeof lvt, "%llu", (unsigned long long)bs->last_valid_ms);
    else snprintf(lvt, sizeof lvt, "null");

    /* one line, newline-terminated */
    int n = snprintf(out, cap,
        "{\"timestamp\":%llu,\"stale\":%s,\"protective_state\":\"%s\","
        "\"fault_active\":%s,\"active_fault_seq\":%u,\"highest_fault_seq\":%u,"
        "\"condition_cleared\":%s,\"actuator_result\":\"%s\","
        "\"pending_cmd\":\"%s\",\"pending_cmd_seq\":%u,"
        "\"plc_data_available\":%s,\"plc_state\":%s,"
        "\"completed_cycles\":%s,\"current_cycle\":%s,"
        "\"plc_snapshot_timestamp\":%s,"
        "\"plc_fault_mask\":%s,\"manager_last_reason\":%s,\"manager_uptime_ms\":%s,"
        "%s%s\"actuator_provenance\":\"SIMULATED_VIRTUAL_CELL\",\"bridge_session\":\"%s\",\"poll_seq\":%llu,\"last_valid_timestamp\":%s,\"observer\":{\"clients_active\":%u,\"clients_total\":%llu,\"clients_dropped\":%llu,\"snapshots_skipped\":%llu,\"partial_sends\":%llu},\"version\":\"1.2\","
        "\"capabilities\":{\"pipeline3\":%s}"
        "%s%s}\n",
        (unsigned long long)bs->timestamp_ms,
        stale_eff ? "true" : "false",
        state_name(bs->state),
        bs->fault_active ? "true" : "false",
        (unsigned)bs->active_fault_seq, (unsigned)bs->highest_fault_seq,
        bs->condition_cleared ? "true" : "false",
        actuator_name(bs->actuator_result),
        cmd_name(bs->pending_type),
        (unsigned)(bs->pending_active ? bs->pending_seq : 0u),
        bs->plc_data_available ? "true" : "false",
        qplc,
        ccp, curp, tspp, fm, mr, mu,
        pkg_json, cnt_json,
        bs->session, (unsigned long long)bs->poll_seq, lvt,
        (unsigned)bs->clients_active, (unsigned long long)bs->clients_total, (unsigned long long)bs->clients_dropped,
        (unsigned long long)bs->snapshots_skipped, (unsigned long long)bs->partial_sends,
        p3_cap, p3_block, fa_block);
    if (n < 0) return 0;
    if ((size_t)n >= cap) return 0;
    return (size_t)n;
}

/* ----------------------------------------------------- manager query (poll) - */
/* Returns 0 on a valid snapshot, -1 on any failure (manager absent / timeout /
 * bad reply).  On success fills *snap.  On failure leaves *snap untouched so
 * the caller can preserve last-valid values. */
static int query_manager(int coid, uint32_t request_id, prt_state_snapshot_t *snap)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = request_id;
    q.query_type = PRT_QUERY_MANAGER_STATE;

    /* Bounded sender-side IPC timeout covering BOTH the send phase and the
     * reply wait (mirrors probe_send_timeout, verified on QNX 8.0.0): a
     * peer that receives our query but never replies must release us after
     * ~150 ms instead of blocking the poll thread forever.  The peer's
     * _PULSE_CODE_UNBLOCK handling releases the client on timeout.
     * (A manager-side MsgReceive timeout does NOT bound a caller's MsgSend;
     * the timeout must be armed by the sender.  This is that sender-side
     * mechanism, scoped to the send+reply call only.) */
    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t io_timeout_ns = 150 * 1000000u;  /* 150 ms send+reply budget */
    if (TimerTimeout(CLOCK_MONOTONIC,
                     _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY,
                     &ublk, &io_timeout_ns, NULL) == -1) {
        return -1;
    }

    prt_state_snapshot_t reply;
    memset(&reply, 0, sizeof reply);
    if (MsgSend(coid, &q, sizeof q, &reply, sizeof reply) == -1) {
        return -1;               /* errno preserved: ETIMEDOUT = no reply in budget; ESRCH/EBADF/... = the connection is dead */
    }
    if (reply.magic != PRT_QUERY_MAGIC || reply.request_id != request_id) { errno = EPROTO; return -1; }   /* wrong magic or not OUR request */
    *snap = reply;
    return 0;
}

/* Read-only Virtual PLC snapshot query (Task 5.6).  Returns 0 on a valid reply,
 * -1 on any failure (cell absent / timeout / bad reply).  Same bounded
 * sender-side timeout mechanism as query_manager().  This never sends a
 * command: it is a pure observation of the cell's world state. */
static int query_cell(int coid, uint32_t request_id, prt_cell_snapshot_t *snap)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = request_id;
    q.query_type = PRT_QUERY_CELL_STATE;

    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t io_timeout_ns = 150 * 1000000u;  /* 150 ms send+reply budget */
    if (TimerTimeout(CLOCK_MONOTONIC,
                     _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY,
                     &ublk, &io_timeout_ns, NULL) == -1) {
        return -1;
    }

    prt_cell_snapshot_t reply;
    memset(&reply, 0, sizeof reply);
    if (MsgSend(coid, &q, sizeof q, &reply, sizeof reply) == -1) {
        return -1;               /* incl. ETIMEDOUT -> treated as unavailable */
    }
    if (reply.magic != PRT_QUERY_MAGIC || reply.request_id != request_id) { errno = EPROTO; return -1; }   /* wrong magic or not OUR request */
    *snap = reply;
    return 0;
}

/* D13 four-arm query (read-only).  Verdict: BR_FA_OBSERVED with a VALIDATED *snap, or a failure verdict (never a
 * partially trusted reply).  MsgReply(ENOSYS) = a legacy cell that does not know this query_type; MsgReply(ENODATA) =
 * the cell is current but its adapter could not deliver a snapshot.  Neither is ever read as an arm state. */
static int query_four_arm(int coid, uint32_t request_id, prt_four_arm_snapshot_t *snap, int *verr)
{
    prt_state_query_t q;
    memset(&q, 0, sizeof q);
    q.magic = PRT_QUERY_MAGIC;
    q.request_id = request_id;
    q.query_type = PRT_QUERY_CELL_FOUR_ARM;

    struct sigevent ublk; SIGEV_UNBLOCK_INIT(&ublk);
    uint64_t io_timeout_ns = 150 * 1000000u;
    if (TimerTimeout(CLOCK_MONOTONIC, _NTO_TIMEOUT_SEND | _NTO_TIMEOUT_REPLY, &ublk, &io_timeout_ns, NULL) == -1)
        return BR_FA_QUERY_FAILED;

    prt_four_arm_snapshot_t reply;
    memset(&reply, 0, sizeof reply);
    int rc = MsgSend(coid, &q, sizeof q, &reply, sizeof reply);
    if (rc == -1) return BR_FA_QUERY_FAILED;
    if (rc == ENOSYS) return BR_FA_UNSUPPORTED_LEGACY;
    if (rc == ENODATA) return BR_FA_UNAVAILABLE_SOURCE;
    if (rc != EOK) return BR_FA_QUERY_FAILED;
    {
        int e = prt_four_arm_validate(&reply, request_id);
        if (e != PRT_FA_OK) { if (verr) *verr = e; return BR_FA_INVALID; }
    }
    *snap = reply;
    return BR_FA_OBSERVED;
}

/* --------------------------------------------------------- interface lookup - */
static int addr_in_subnet(struct in_addr a, struct in_addr sub, struct in_addr mask)
{
    return ((a.s_addr & mask.s_addr) == (sub.s_addr & mask.s_addr));
}

/* Discover the first IPv4 address on the given subnet.  Returns 0 and fills
 * *out on success; -1 if none found. */
static int discover_hostonly_ip(const char *cidr, struct in_addr *out)
{
    struct in_addr sub, mask;
    unsigned a, b, c, d, len;
    if (sscanf(cidr, "%u.%u.%u.%u/%u", &a, &b, &c, &d, &len) != 5 || len > 32) {
        fprintf(stderr, "[bridge] bad subnet '%s' (want a.b.c.d/len)\n", cidr);
        return -1;
    }
    sub.s_addr = htonl((a << 24) | (b << 16) | (c << 8) | d);
    mask.s_addr = htonl(len ? (0xFFFFFFFFu << (32 - len)) : 0);

    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == -1) { perror("getifaddrs"); return -1; }
    int found = -1;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        struct sockaddr_in *sa = (struct sockaddr_in *)p->ifa_addr;
        if (addr_in_subnet(sa->sin_addr, sub, mask)) {
            *out = sa->sin_addr;
            found = 0;
            printf("[bridge] host-only interface '%s' = %s (subnet %s)\n",
                   p->ifa_name, inet_ntoa(sa->sin_addr), cidr);
            break;
        }
    }
    freeifaddrs(ifa);
    if (found != 0) fprintf(stderr, "[bridge] no interface on subnet %s\n", cidr);
    return found;
}

/* ------------------------------------------------------------ polling thread - */
struct poll_arg {
    const char *mgr_name;
    const char *cell_name;
    long       poll_ms;
    bridge_state_t *bs;
};
static void *poll_thread(void *arg)
{
    (void)prt_rt_report_thread("telemetry_bridge", "poll_thread");
    /* Block termination signals here so a process-directed SIGTERM/SIGINT is
     * always delivered to the main thread (blocked in accept()), which is the
     * only thread that keeps them unblocked.  Otherwise the signal could land
     * on this thread and the main thread would never wake from accept(). */
    sigset_t sm; sigemptyset(&sm); sigaddset(&sm, SIGTERM); sigaddset(&sm, SIGINT);
    pthread_sigmask(SIG_BLOCK, &sm, NULL);

    struct poll_arg *pa = arg;
    bridge_state_t *bs = pa->bs;

    int coid = -1;
    int cell_coid = -1;
    int mgr_seen = 0;
    int cell_seen = 0;
    uint32_t request_id = 1;
    prt_state_snapshot_t snap;
    memset(&snap, 0, sizeof snap);
    prt_cell_snapshot_t csnap;
    memset(&csnap, 0, sizeof csnap);

    uint64_t t_last = prt_now_ms();
    uint64_t t_min = 0, t_max = 0, t_sum = 0;
    uint64_t samples = 0;

    /* absolute poll schedule */
    struct timespec target;
    clock_gettime(CLOCK_MONOTONIC, &target);
    target.tv_nsec += (long)(pa->poll_ms * 1000000L);
    while (target.tv_nsec >= 1000000000L) { target.tv_nsec -= 1000000000L; target.tv_sec++; }

    while (!g_quit) {
        uint64_t now = prt_now_ms();
        if (samples) {
            uint64_t d = now - t_last;
            if (!t_min || d < t_min) t_min = d;
            if (d > t_max) t_max = d;
            t_sum += d;
        }
        t_last = now;
        samples++;
        pthread_mutex_lock(&bs->lock);
        bs->poll_seq++;
        pthread_mutex_unlock(&bs->lock);

        /* ---- protective-path manager query (unchanged semantics) ---- */
        if (coid == -1) {
            coid = name_open(pa->mgr_name, 0);
            if (coid == -1) {
                int e = errno;
                if (!mgr_seen || samples % 10 == 1)
                    fprintf(stderr, "[bridge] manager '%s' unavailable (errno=%d): "
                            "snapshot stale\n", pa->mgr_name, e);
            } else {
                printf("[bridge] connected to manager '%s' coid=%d\n",
                       pa->mgr_name, coid);
            }
        }
        if (coid != -1) {
            const uint32_t q_id = br_next_request_id(&request_id);
            if (query_manager(coid, q_id, &snap) == 0) {
                /* valid -> publish, clear stale */
                pthread_mutex_lock(&bs->lock);
                bs->stale = 0;
                bs->timestamp_ms = now;
                bs->last_valid_ms = now;
                bs->have_valid = 1;
                bs->state = snap.state;
                bs->fault_active = snap.fault_active;
                bs->condition_cleared = snap.condition_cleared;
                bs->active_fault_seq = snap.active_fault_seq;
                bs->highest_fault_seq = snap.highest_fault_seq;
                bs->actuator_result = snap.actuator_result;
                bs->pending_active = snap.pending_active;
                bs->pending_type = snap.pending_type;
                bs->pending_seq = snap.pending_seq;
                bs->mgr_valid = 1;
                bs->mgr_last_reason = snap.last_reason;
                bs->mgr_uptime_ms = snap.uptime_ms;
                bs->mq_fail_consec = 0;
                pthread_mutex_unlock(&bs->lock);
                mgr_seen = 1;
            } else {
                const int qe = errno;       /* read immediately: later calls may overwrite it */
                /* ROOT CAUSE of "manager query failed" while the manager IS running: after a manager restart the stored coid
                 * refers to the OLD instance, every MsgSend on it fails (ESRCH/EBADF/...), and because name_open() only ran when
                 * coid == -1 the bridge never reconnected.  A dead connection (anything but a plain timeout) is dropped at once;
                 * 5 consecutive timeouts also force a fresh name_open().  The snapshot stays STALE until a valid reply arrives. */
                pthread_mutex_lock(&bs->lock);
                const int drop = br_q_failure(&bs->mq_fail_total, &bs->mq_fail_consec, &bs->mq_reconnects, &bs->mq_last_errno, qe);
                pthread_mutex_unlock(&bs->lock);
                if (drop) { ConnectDetach(coid); coid = -1; }
                /* failed: preserve last valid values, mark stale */
                if (!mgr_seen || samples % 5 == 1)
                    fprintf(stderr, "[bridge] manager query failed -> snapshot stale "
                            "(preserving last valid)\n");
                pthread_mutex_lock(&bs->lock);
                bs->stale = 1;
                bs->timestamp_ms = now;
                pthread_mutex_unlock(&bs->lock);
            }
        } else {
            /* manager not reachable: keep the protective snapshot flagged stale */
            pthread_mutex_lock(&bs->lock);
            bs->stale = 1;
            bs->timestamp_ms = now;
            pthread_mutex_unlock(&bs->lock);
        }

        /* ---- Virtual PLC query (independent of the protective path) ---- */
        if (cell_coid == -1) {
            cell_coid = name_open(pa->cell_name, 0);
            if (cell_coid == -1) {
                int e = errno;
                if (!cell_seen || samples % 10 == 1)
                    fprintf(stderr, "[bridge] cell '%s' unavailable (errno=%d): "
                            "PLC telemetry unavailable\n", pa->cell_name, e);
            } else {
                printf("[bridge] connected to cell '%s' coid=%d\n",
                       pa->cell_name, cell_coid);
            }
        }
        {
            int cell_ok = 0, cell_qerr = 0, cell_drop = 0;
            uint32_t cell_qid = 0;
            if (cell_coid != -1 &&
                query_cell(cell_coid, (cell_qid = br_next_request_id(&request_id)), &csnap) == 0) {
                cell_ok = 1;
            } else if (cell_coid != -1) {
                cell_qerr = errno;          /* read immediately: the locking below may overwrite it */
            }
            pthread_mutex_lock(&bs->lock);
            if (cell_ok) bs->cq_fail_consec = 0;   /* cumulative cq_fail_total / cq_reconnects are history and are NOT reset */
            else if (cell_coid != -1) {
                /* SAME root cause as the manager connection: after a cell restart the stored coid is dead and, because name_open()
                 * only ran when cell_coid == -1, the bridge would never find the new cell.  Same drop rules as the manager. */
                cell_drop = br_q_failure(&bs->cq_fail_total, &bs->cq_fail_consec, &bs->cq_reconnects, &bs->cq_last_errno, cell_qerr);
            }
            if (cell_ok) {
                bs->plc_data_available = 1;
                bs->plc_state = csnap.plc_state;
                bs->plc_completed_cycles = csnap.completed_cycles;
                bs->plc_current_cycle = csnap.current_cycle;
                bs->plc_timestamp_ms = csnap.timestamp_ms;
                bs->plc_fault_mask = csnap.plc_fault_mask;

                /* sync new sorting fields */
                bs->pkg_id = csnap.package_id;
                bs->pkg_color = csnap.package_color;
                bs->pkg_weight_g = csnap.package_weight_g;
                bs->pkg_classification = csnap.package_classification;
                bs->pkg_destination = csnap.package_destination;
                bs->pkg_station = csnap.package_station;
                bs->pkg_processing_status = csnap.package_processing_status;
                bs->sorting_step = csnap.sorting_step;
                bs->cnt_A = csnap.cnt_A;
                bs->cnt_B = csnap.cnt_B;
                bs->cnt_C = csnap.cnt_C;
                bs->cnt_manual = csnap.cnt_manual;
                bs->cnt_reject = csnap.cnt_reject;
                bs->cnt_Y = csnap.cnt_Y;

                cell_seen = 1;
            } else {
                /* Never reuse a previous PLC value as current data. */
                bs->plc_data_available = 0;
            }
            pthread_mutex_unlock(&bs->lock);
            if (cell_drop) { ConnectDetach(cell_coid); cell_coid = -1; }   /* outside the lock, like the manager connection */
        }

        /* ---- D13 four-arm query (same cell connection; independent verdict; never touches the protective path) ---- */
        {
            prt_four_arm_snapshot_t fa; int ferr = 0, fv;
            memset(&fa, 0, sizeof fa);
            fv = (cell_coid != -1) ? query_four_arm(cell_coid, br_next_request_id(&request_id), &fa, &ferr) : BR_FA_QUERY_FAILED;
            pthread_mutex_lock(&bs->lock);
            bs->fa_status = fv;
            bs->fa_err = (fv == BR_FA_INVALID) ? ferr : 0;
            if (fv == BR_FA_OBSERVED) {
                if (bs->fa_have_snap) {
                    if (fa.cell_session != bs->fa_snap.cell_session) bs->fa_session_changes++;   /* discontinuity: reported, never merged */
                    else if (fa.snapshot_rev <= bs->fa_snap.snapshot_rev) bs->fa_rev_anomalies++;
                }
                bs->fa_snap = fa; bs->fa_have_snap = 1; bs->fa_valid_ms = now;
            }
            pthread_mutex_unlock(&bs->lock);
        }

        /* report poll-interval statistics every ~50 samples */
        if (samples % 50 == 0) {
            uint64_t avg = samples ? t_sum / samples : 0;
            printf("[bridge] poll stats: n=%llu min=%llu avg=%llu max=%llu ms\n",
                   (unsigned long long)samples,
                   (unsigned long long)t_min, (unsigned long long)avg,
                   (unsigned long long)t_max);
        }

        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, NULL);
        target.tv_nsec += (long)(pa->poll_ms * 1000000L);
        while (target.tv_nsec >= 1000000000L) {
            target.tv_nsec -= 1000000000L; target.tv_sec++;
        }
    }

    if (coid != -1) { name_close(coid); coid = -1; }
    if (cell_coid != -1) { name_close(cell_coid); cell_coid = -1; }
    return NULL;
}

/* ------------------------------------------------------- TCP client thread - */
struct client_arg {
    int fd;
    long poll_ms;
    bridge_state_t *bs;
};
/* Sends one complete JSON line.  Returns 0 = sent completely, 1 = NOTHING was sent because the socket was full (the
 * snapshot is superseded by the next one; line framing is intact), -1 = the line could not be completed or the socket
 * failed (framing would be broken: the caller drops the client).  A line is never left half-sent: a partial send is
 * completed (bounded by BRIDGE_MAX_PENDING_RETRY waits) or the connection is closed. */
static int send_line_all(int fd, const char *buf, size_t len, bridge_state_t *bs)
{
    size_t off = 0;
    int waits = 0, calls = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, MSG_DONTWAIT);
        if (n > 0) { off += (size_t)n; calls++; continue; }
        if (n == -1 && errno == EINTR) continue;
        if (n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (off == 0) return 1;
            if (++waits > BRIDGE_MAX_PENDING_RETRY) return -1;
            fd_set w; FD_ZERO(&w); FD_SET(fd, &w);
            struct timeval tv = { 0, 200000 };
            (void)select(fd + 1, NULL, &w, NULL, &tv);
            continue;
        }
        return -1;
    }
    if (calls > 1) {
        pthread_mutex_lock(&bs->lock);
        bs->partial_sends++;
        pthread_mutex_unlock(&bs->lock);
    }
    return 0;
}

static void *client_thread(void *arg)
{
    (void)prt_rt_report_thread("telemetry_bridge", "client_thread");
    /* See poll_thread: keep termination signals blocked here too so they are
     * delivered to the main thread. */
    sigset_t sm; sigemptyset(&sm); sigaddset(&sm, SIGTERM); sigaddset(&sm, SIGINT);
    pthread_sigmask(SIG_BLOCK, &sm, NULL);

    struct client_arg *ca = arg;
    int fd = ca->fd;
    char json[BRIDGE_TX_BUF];
    int pending_block = 0;

    int unclean = 0;                 /* 1 if this connection ends for any reason other than a clean client close */
    pthread_mutex_lock(&ca->bs->lock);
    ca->bs->clients_total++;
    ca->bs->clients_active++;
    pthread_mutex_unlock(&ca->bs->lock);

    /* send latest snapshot immediately on connection */
    size_t len = 0;
    pthread_mutex_lock(&ca->bs->lock);
    len = build_json(ca->bs, json, sizeof json);
    pthread_mutex_unlock(&ca->bs->lock);
    if (len) {
        int rc0 = send_line_all(fd, json, len, ca->bs);
        if (rc0 < 0) { unclean = 1; goto client_out; }
        if (rc0 == 1) { pthread_mutex_lock(&ca->bs->lock); ca->bs->snapshots_skipped++; pthread_mutex_unlock(&ca->bs->lock); }
    }

    while (!g_quit) {
        fd_set rfds, wfds;
        FD_ZERO(&rfds); FD_ZERO(&wfds);
        FD_SET(fd, &rfds); FD_SET(fd, &wfds);
        struct timeval tv = { 0, 200000 };   /* 200 ms poll */
        int sel = select(fd + 1, &rfds, &wfds, NULL, &tv);
        if (sel < 0) {
            if (errno == EINTR) continue;
            unclean = 1;
            break;
        }
        /* client-initiated disconnect / error */
        if (FD_ISSET(fd, &rfds)) {
            char b[BRIDGE_RECV_CHUNK];
            int n = (int)recv(fd, b, sizeof b, MSG_DONTWAIT);
            if (n == 0) break;                       /* clean close */
            if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) { unclean = 1; break; }
        }
        /* read latest buffered snapshot */
        if (!FD_ISSET(fd, &wfds)) {
            if (++pending_block > BRIDGE_MAX_PENDING_RETRY) { unclean = 1; break; } /* stalled */
            continue;
        }
        pending_block = 0;
        pthread_mutex_lock(&ca->bs->lock);
        len = build_json(ca->bs, json, sizeof json);
        pthread_mutex_unlock(&ca->bs->lock);
        if (!len) continue;
        int rc1 = send_line_all(fd, json, len, ca->bs);
        if (rc1 < 0) { unclean = 1; break; }
        if (rc1 == 1) { pthread_mutex_lock(&ca->bs->lock); ca->bs->snapshots_skipped++; pthread_mutex_unlock(&ca->bs->lock); }
        /* pace the stream at the poll interval */
        struct timespec d = { 0, (long)ca->poll_ms * 1000000L };
        nanosleep(&d, NULL);
    }

client_out:
    pthread_mutex_lock(&ca->bs->lock);
    if (ca->bs->clients_active > 0) ca->bs->clients_active--;
    if (unclean) ca->bs->clients_dropped++;
    pthread_mutex_unlock(&ca->bs->lock);
    close(fd);
    free(ca);
    return NULL;
}

/* ------------------------------------------------------------- TCP server - */
static void run_tcp_server(int port, struct in_addr bindaddr, long poll_ms,
                           bridge_state_t *bs)
{
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd == -1) { perror("socket"); exit(1); }
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

    struct sockaddr_in sa;
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    sa.sin_addr = bindaddr;

    if (bind(lfd, (struct sockaddr *)&sa, sizeof sa) == -1) {
        perror("bind"); close(lfd); exit(1);
    }
    if (listen(lfd, 4) == -1) { perror("listen"); close(lfd); exit(1); }

    printf("[bridge] TCP listening on %s:%d\n", inet_ntoa(bindaddr), port);

    while (!g_quit) {
        int cfd = accept(lfd, NULL, NULL);
        if (cfd == -1) {
            if (errno == EINTR) continue;
            if (g_quit) break;
            perror("accept"); continue;
        }
        printf("[bridge] client connected (fd=%d)\n", cfd);
        struct client_arg *ca = calloc(1, sizeof *ca);
        if (!ca) { close(cfd); continue; }
        ca->fd = cfd; ca->poll_ms = poll_ms; ca->bs = bs;
        pthread_t th;
        if (pthread_create(&th, NULL, client_thread, ca) != 0) {
            perror("pthread_create(client)"); close(cfd); free(ca);
        } else {
            pthread_detach(th);
        }
    }

    close(lfd);
}

/* ---------------------------------------------------------------- main - */
static void usage(const char *prog)
{
    fprintf(stderr,
        "usage: %s [options]\n"
        "  -p MS     poll interval in ms (default 100)\n"
        "  -P PORT   TCP port (default 7777)\n"
        "  -a IP     bind address override (default: auto-discover host-only)\n"
        "  -s CIDR   host-only subnet (default 192.168.56.0/24)\n"
        "  -m NAME   manager channel (default %s)\n"
        "  -c NAME   virtual cell channel (default %s)\n"
        "  -h        this help\n",
        prog, PRT_SAFE_NAME, PRT_CELL_NAME);
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    (void)prt_rt_setup("telemetry_bridge", 20);   /* opt-in: PRT_RT=1 */
    setvbuf(stderr, NULL, _IONBF, 0);

    long poll_ms = BRIDGE_DEFAULT_POLL_MS;
    int port = BRIDGE_DEFAULT_PORT;
    const char *mgr_name = PRT_SAFE_NAME;
    const char *cell_name = PRT_CELL_NAME;
    const char *subnet = "192.168.56.0/24";
    const char *bind_override = NULL;

    int opt;
    while ((opt = getopt(argc, argv, "p:P:a:s:m:c:h")) != -1) {
        switch (opt) {
        case 'p': poll_ms = atol(optarg); break;
        case 'P': port = atoi(optarg); break;
        case 'a': bind_override = optarg; break;
        case 's': subnet = optarg; break;
        case 'm': mgr_name = optarg; break;
        case 'c': cell_name = optarg; break;
        default: usage(argv[0]); return EXIT_FAILURE;
        }
    }
    if (poll_ms <= 0) { fprintf(stderr, "poll must be > 0\n"); return EXIT_FAILURE; }

    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    /* resolve bind address */
    struct in_addr bindaddr;
    if (bind_override) {
        if (inet_aton(bind_override, &bindaddr) == 0) {
            fprintf(stderr, "[bridge] bad bind address '%s'\n", bind_override);
            return EXIT_FAILURE;
        }
        printf("[bridge] bind address override: %s\n", inet_ntoa(bindaddr));
    } else {
        if (discover_hostonly_ip(subnet, &bindaddr) != 0) {
            fprintf(stderr, "[bridge] cannot auto-discover host-only interface "
                    "on %s; use -a <ip> to set it explicitly\n", subnet);
            return EXIT_FAILURE;
        }
    }

    bridge_state_t bs;
    memset(&bs, 0, sizeof bs);
    prt_mutex_init_pi(&bs.lock);
    snprintf(bs.session, sizeof bs.session, "%ld-%llu", (long)getpid(), (unsigned long long)prt_now_ms());
    bs.stale = 1;                       /* until first valid snapshot */

    struct poll_arg pa = { mgr_name, cell_name, poll_ms, &bs };
    pthread_t poll_t;
    if (pthread_create(&poll_t, NULL, poll_thread, &pa) != 0) {
        perror("pthread_create(poll)"); return EXIT_FAILURE;
    }

    run_tcp_server(port, bindaddr, poll_ms, &bs);

    g_quit = 1;
    pthread_join(poll_t, NULL);
    pthread_mutex_destroy(&bs.lock);
    printf("[bridge] exiting cleanly\n");
    return EXIT_SUCCESS;
}
