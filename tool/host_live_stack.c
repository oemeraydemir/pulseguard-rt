/*
 * host_live_stack.c — HOST-ONLY live simulation stack (NOT QNX, NOT a target test, NOT physical equipment).
 * ----------------------------------------------------------------------------------------------------------
 * Purpose: let the Godot twin / cockpit run LIVE on a development host that has no QNX guest.
 *   * The production model is used unchanged: sorting_pipeline.h via cell_pipeline_plc.h (20 ms scan, four independent arms,
 *     real package ids), and the production telemetry_bridge.c (build_json + TCP server, included, main renamed).
 *   * The four-arm snapshot is assembled with the SAME field mapping as virtual_cell.c fa_build() and checked with the SAME
 *     prt_four_arm_validate().  This mapping is a MIRROR of fa_build() (virtual_cell.c cannot be included on a host: QNX IPC).
 *   * There is NO safe_state_manager, NO rt_controller, NO sensor_sim, NO QNX IPC here.  The protective fields in the JSON are a
 *     harness stand-in (state NORMAL, never changed); they are NOT protective evidence.  The bridge `session` string is prefixed
 *     "HOSTSIM-" so the label travels with every JSON line.  Nothing here can issue or influence a protective decision.
 * build: gcc -O2 -Wall -Wextra -Wno-type-limits -pthread -Itool/host_shim_bridge -Isrc -Dmain=bridge_main \
 *            -o host_live_stack tool/host_live_stack.c
 * run  : ./host_live_stack [port=7777] [bind=127.0.0.1] [seconds=0 (run until SIGINT/SIGTERM)]
 */
/* the bridge and the model headers both define a static sorting_step_name() with different signatures: scope-rename the bridge's */
#define sorting_step_name bridge_sorting_step_name
#include "../src/telemetry_bridge.c"
#undef sorting_step_name
#undef main
#include "../src/cell_pipeline_plc.h"

typedef struct { pthread_mutex_t lock; cell_pipeline_plc_t cp; } hs_cell_t;
static hs_cell_t g_cell;
static pthread_t g_main_tid;
static void hs_block_term(void) { sigset_t m; sigemptyset(&m); sigaddset(&m, SIGTERM); sigaddset(&m, SIGINT); pthread_sigmask(SIG_BLOCK, &m, NULL); }

static uint64_t hs_now_ms(void) { return prt_now_ms(); }

static void *scan_thread(void *arg)
{
    (void)arg; hs_block_term();
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    while (!g_quit) {
        pthread_mutex_lock(&g_cell.lock);
        cell_plc_scan(&g_cell.cp, PRT_CELL_PLC_PERIOD_MS, 0 /* no protective stop exists in this harness */);
        pthread_mutex_unlock(&g_cell.lock);
        t.tv_nsec += (long)PRT_CELL_PLC_PERIOD_MS * 1000000L;
        while (t.tv_nsec >= 1000000000L) { t.tv_nsec -= 1000000000L; t.tv_sec++; }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &t, NULL);
    }
    return NULL;
}

/* mirror of virtual_cell.c fa_build(): plca_status_t -> validated prt_four_arm_snapshot_t */
static int hs_fa_build(const plca_status_t *st, uint32_t session, uint32_t rev, uint32_t request_id, prt_four_arm_snapshot_t *out)
{
    memset(out, 0, sizeof *out);
    out->magic = PRT_FOUR_ARM_MAGIC; out->version = (uint16_t)PRT_FOUR_ARM_VERSION; out->struct_size = (uint16_t)sizeof *out;
    out->request_id = request_id; out->cell_session = session; out->snapshot_rev = rev;
    out->observed_ms = st->observed_ms; out->plant_clock_ms = st->plant_clock_ms;
    out->provenance = PRT_FA_PROV_SIMULATED_NATIVE; out->clock_id = PRT_FA_CLOCK_CELL_MONOTONIC_MS;
    out->n_zones = (uint8_t)PRT_FA_NZONES; out->dws_step = st->dws_step;
    out->flags = (uint8_t)(PRT_FA_F_COMPLETE | (st->plant_stopped ? PRT_FA_F_PLANT_STOPPED : 0u));
    for (uint32_t i = 0; i < PRT_FA_NZONES; i++) {
        const plca_arm_t *a = &st->arm[i]; prt_four_arm_zone_t *z = &out->zone[i];
        z->zone_id = (uint8_t)i; z->arm_id = (uint8_t)i; z->validity = PRT_FA_ZV_OBSERVED;
        z->arm_step = a->step; z->hand_present = a->hand_present; z->amr_state = a->amr_state;
        z->amr_cargo_len = a->amr_cargo_len; z->lane_len = a->lane_len;
        z->hand_package_id = a->hand_present ? a->hand_package_id : 0u;
        z->arm_step_ms = a->step_ms; z->amr_ms = a->amr_ms;
        z->delivered = a->delivered; z->amr_total_loaded = a->amr_total_loaded; z->amr_docks = a->amr_docks;
        for (uint32_t k = 0; k < PRT_FA_LANE_CAP_MAX; k++) z->lane_id[k] = (k < a->lane_len) ? a->lane_id[k] : 0u;
        for (uint32_t k = 0; k < PRT_FA_AMR_CAP_MAX; k++) z->cargo_id[k] = (k < a->amr_cargo_len) ? a->cargo_id[k] : 0u;
    }
    if (st->legacy_present) {
        prt_four_arm_legacy_t *l = &out->legacy;
        l->validity = PRT_FA_LV_OBSERVED; l->completed_cycles = st->completed_cycles; l->plc_state = st->plc_state;
        l->plc_fault_mask = st->fault_mask; l->legacy_step = st->legacy_step;
        l->package_present = st->legacy_pkg_present ? 1u : 0u; l->package_id = l->package_present ? st->legacy_pkg_id : 0u;
        l->cnt_manual = st->cnt_manual; l->cnt_reject = st->cnt_reject;
        for (uint32_t i = 0; i < PRT_FA_NZONES; i++) l->cnt_zone[i] = st->arm[i].delivered;
    }
    if (prt_four_arm_validate(out, request_id) != PRT_FA_OK) { memset(out, 0, sizeof *out); return -1; }
    return 0;
}

static int g_selfcheck_fail;

static void *publish_thread(void *arg)
{
    bridge_state_t *bs = arg; hs_block_term();
    uint32_t session = (uint32_t)(getpid() ^ (uint32_t)hs_now_ms()) | 1u, rev = 0, req = 1;
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    while (!g_quit) {
        plca_status_t st; memset(&st, 0, sizeof st);
        pthread_mutex_lock(&g_cell.lock);
        st.valid = 1; st.plc_state = (uint8_t)cell_plc_state(&g_cell.cp);
        st.completed_cycles = cell_plc_completed_cycles(&g_cell.cp);
        st.fault_mask = (uint8_t)(cell_plc_fault_mask(&g_cell.cp) & 0xFFu);
        st.prov = PLCA_PROV_SIMULATED; st.observed_ms = hs_now_ms();
        cellp_four_arm_fill(&g_cell.cp, &st);
        uint32_t cur = cell_plc_current_cycle(&g_cell.cp);
        pthread_mutex_unlock(&g_cell.lock);
        prt_four_arm_snapshot_t fa; int built = hs_fa_build(&st, session, ++rev, req++, &fa);
        uint64_t now = hs_now_ms();
        pthread_mutex_lock(&bs->lock);
        bs->poll_seq++;
        /* ---- harness stand-in for the manager snapshot (NOT the real safe_state_manager; no authority, never changes) ---- */
        bs->stale = 0; bs->timestamp_ms = now; bs->last_valid_ms = now; bs->have_valid = 1;
        bs->state = 0; bs->mgr_valid = 0;    /* mgr_valid=0: manager_* reported null (never fabricated) */
        /* ---- PLC / pipeline observation from the real model ---- */
        bs->plc_data_available = 1; bs->plc_state = st.plc_state; bs->plc_completed_cycles = st.completed_cycles;
        bs->plc_current_cycle = cur; bs->plc_timestamp_ms = (uint32_t)now; bs->plc_fault_mask = st.fault_mask;
        bs->cnt_A = st.arm[0].delivered; bs->cnt_B = st.arm[1].delivered; bs->cnt_C = st.arm[2].delivered; bs->cnt_Y = st.arm[3].delivered;
        bs->cnt_manual = st.cnt_manual; bs->cnt_reject = st.cnt_reject; bs->sorting_step = st.legacy_step;
        if (built == 0) { bs->fa_status = BR_FA_OBSERVED; bs->fa_err = 0; bs->fa_snap = fa; bs->fa_have_snap = 1; bs->fa_valid_ms = now; }
        else { bs->fa_status = BR_FA_INVALID; bs->fa_err = PRT_FA_ERR_STEP; g_selfcheck_fail++; }
        pthread_mutex_unlock(&bs->lock);
        t.tv_nsec += 100L * 1000000L;
        while (t.tv_nsec >= 1000000000L) { t.tv_nsec -= 1000000000L; t.tv_sec++; }
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &t, NULL);
    }
    return NULL;
}

static void *timer_thread(void *arg) { long s = *(long *)arg; hs_block_term(); sleep((unsigned)s); pthread_kill(g_main_tid, SIGTERM); return NULL; }

int main(int argc, char **argv)
{
    int port = argc > 1 ? atoi(argv[1]) : BRIDGE_DEFAULT_PORT;
    struct in_addr bind_a; inet_pton(AF_INET, argc > 2 ? argv[2] : "127.0.0.1", &bind_a);
    long secs = argc > 3 ? atol(argv[3]) : 0;
    g_main_tid = pthread_self();
    signal(SIGINT, on_signal); signal(SIGTERM, on_signal);
    pthread_mutex_init(&g_cell.lock, NULL);
    cell_plc_init(&g_cell.cp, PRT_CELL_PLC_STATE_DURATION_MS, 60);
    static bridge_state_t bs; memset(&bs, 0, sizeof bs);
    prt_mutex_init_pi(&bs.lock);
    snprintf(bs.session, sizeof bs.session, "HOSTSIM-%ld-%llu", (long)getpid(), (unsigned long long)prt_now_ms());
    bs.stale = 1;
    printf("[host_live_stack] HOST SIMULATION ONLY: real sorting_pipeline model + real bridge JSON; no QNX, no manager, no physical equipment\n");
    pthread_t a, b, c;
    pthread_create(&a, NULL, scan_thread, NULL); pthread_create(&b, NULL, publish_thread, &bs);
    if (secs > 0) pthread_create(&c, NULL, timer_thread, &secs);
    run_tcp_server(port, bind_a, 100, &bs);
    g_quit = 1; pthread_join(a, NULL); pthread_join(b, NULL);
    printf("[host_live_stack] exit; four-arm self-validation failures=%d\n", g_selfcheck_fail);
    return g_selfcheck_fail ? 1 : 0;
}
