/* t_evidence_events.c — TEST-ONLY evidence harness (host build, no QNX, no I/O to devices).
 *
 * Drives the unmodified four-zone model (src/sorting_pipeline.h) through a
 * SAFE_STOP -> frozen -> RESUME -> flow-restarts sequence and records every step as
 * a JSON line with a monotonic timestamp (clock_gettime(CLOCK_MONOTONIC)), a sequence
 * number and the model clock.  Writes a latency summary JSON for the per-step host
 * call time over N iterations.
 *
 * WHAT THIS IS NOT: it is not a QNX measurement and not a real-time latency figure.
 * The model has no ACK path; the ACK event is therefore recorded as NOT OBSERVED here
 * (ACK scenarios exist only in the recorded QNX guest runs).
 *
 * Usage: t_evidence_events <seed> <events.jsonl> <latency.json> <run_id> [iterations]
 */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <math.h>
#include "../src/sorting_pipeline.h"

static FILE *ev; static unsigned long evseq = 0; static const char *run_id = "";
static uint64_t now_ns(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts); return (uint64_t)ts.tv_sec*1000000000ull+(uint64_t)ts.tv_nsec; }
static void emit(const char *scenario, const char *kind, uint64_t t, uint64_t model_ms, const char *detail){
    fprintf(ev,"{\"run_id\":\"%s\",\"seq\":%lu,\"source\":\"harness:t_evidence_events\",\"clock\":\"CLOCK_MONOTONIC\",\"t_mono_ns\":%llu,\"model_clock_ms\":%llu,\"scenario\":\"%s\",\"kind\":\"%s\",\"detail\":\"%s\"}\n",
        run_id, ++evseq, (unsigned long long)t, (unsigned long long)model_ms, scenario, kind, detail);
}
static uint32_t done_total(const sorting_pipeline_t *p){ uint32_t d=0; for(int z=0;z<SP_NZONES;z++) d+=p->cnt_zone[z]; return d+p->cnt_manual+p->cnt_reject; }
static int cmp_u64(const void *a,const void *b){ uint64_t x=*(const uint64_t*)a,y=*(const uint64_t*)b; return x<y?-1:x>y; }
static void warm(sorting_pipeline_t *p, int *scans){ *scans=0; while(sorting_pipeline_inflight(p)<3 && *scans<200000){ sorting_pipeline_scan(p,20,0); (*scans)++; } for(int i=0;i<150;i++){ sorting_pipeline_scan(p,20,0); (*scans)++; } }

int main(int argc,char **argv){
    if(argc<5){ fprintf(stderr,"usage\n"); return 2; }
    uint32_t seed=(uint32_t)strtoul(argv[1],0,10); run_id=argv[4];
    int N = argc>5?atoi(argv[5]):2000;
    ev=fopen(argv[2],"w"); if(!ev) return 2;
    char d[256]; int fails=0;

    /* ---- detailed scenario (iteration 0) ---- */
    sorting_pipeline_t p; sorting_pipeline_init(&p,seed); p.spawn_interval_ms=800;
    int scans; warm(&p,&scans);
    snprintf(d,sizeof d,"seed=%u warmup_scans=%d inflight=%u done=%u",seed,scans,sorting_pipeline_inflight(&p),done_total(&p));
    emit("safe_stop_resume","SCENARIO_START",now_ns(),p.clock_ms,d);
    if(sorting_pipeline_check(&p)){ emit("safe_stop_resume","INVARIANT_FAIL",now_ns(),p.clock_ms,"pre-stop invariant"); fails++; }

    uint64_t t_sent=now_ns(); emit("safe_stop_resume","SAFE_STOP_SENT",t_sent,p.clock_ms,"protective_stop=1 passed to sorting_pipeline_scan (test signal, not a device command)");
    sorting_pipeline_scan(&p,20,1);
    uint64_t t_stopped=now_ns();
    if(p.stopped) emit("safe_stop_resume","STATE_STOPPED",t_stopped,p.clock_ms,"p.stopped==1 observed after the stop scan");
    else { emit("safe_stop_resume","STATE_STOPPED_NOT_OBSERVED",t_stopped,p.clock_ms,"p.stopped==0"); fails++; }

    sorting_pipeline_t snap=p; snap.clock_ms=0;
    uint64_t clk_before=p.clock_ms;
    for(int i=0;i<50;i++) sorting_pipeline_scan(&p,20,1);
    sorting_pipeline_t after=p; after.clock_ms=0;
    uint64_t t_zero=now_ns();
    if(memcmp(&snap,&after,sizeof snap)==0){ snprintf(d,sizeof d,"50 stop scans: model state identical (clock advanced %llu ms, state unchanged)",(unsigned long long)(p.clock_ms-clk_before)); emit("safe_stop_resume","ZERO_MOTION_VERIFIED",t_zero,p.clock_ms,d); }
    else { emit("safe_stop_resume","ZERO_MOTION_VIOLATED",t_zero,p.clock_ms,"model state changed while stopped"); fails++; }

    emit("safe_stop_resume","ACK_NOT_OBSERVED",now_ns(),p.clock_ms,"host model has no ACK path; ACK type/semantics only exist in recorded QNX guest logs");

    uint32_t done0=done_total(&p);
    int rr=sorting_pipeline_resume(&p);
    uint64_t t_resume_done=now_ns();
    snprintf(d,sizeof d,"sorting_pipeline_resume returned %d (receipt-level: model accepted resume; NOT proof that production restarted)",rr);
    emit("safe_stop_resume",rr?"RESUME_RECEIVED":"RESUME_REJECTED",t_resume_done,p.clock_ms,d); if(!rr) fails++;

    int adv=0, k=0; uint32_t clk_step0=(uint32_t)p.dws_ms; (void)clk_step0;
    sorting_pipeline_t pre=p; pre.clock_ms=0;
    for(k=1;k<=5000;k++){ sorting_pipeline_scan(&p,20,0); sorting_pipeline_t cur=p; cur.clock_ms=0; if(memcmp(&pre,&cur,sizeof pre)!=0){ adv=1; break; } }
    uint64_t t_adv=now_ns();
    if(adv){ snprintf(d,sizeof d,"model state first changed %d scans after resume (separate observation from RESUME_RECEIVED)",k); emit("safe_stop_resume","MODEL_ADVANCED",t_adv,p.clock_ms,d); }
    else { emit("safe_stop_resume","MODEL_NOT_ADVANCED",t_adv,p.clock_ms,"no state change within 5000 scans"); fails++; }
    for(int i=0;i<4000;i++) sorting_pipeline_scan(&p,20,0);
    snprintf(d,sizeof d,"done before=%u after=%u invariants=%d dup_assign_check=%d",done0,done_total(&p),sorting_pipeline_check(&p),sorting_pipeline_check(&p));
    emit("safe_stop_resume",(done_total(&p)>done0 && !sorting_pipeline_check(&p))?"FLOW_RESTART_CONFIRMED":"FLOW_RESTART_NOT_CONFIRMED",now_ns(),p.clock_ms,d);
    if(!(done_total(&p)>done0) || sorting_pipeline_check(&p)) fails++;
    emit("safe_stop_resume","SCENARIO_END",now_ns(),p.clock_ms,fails?"FAIL":"PASS");

    /* ---- determinism: same seed twice -> same counters ---- */
    { sorting_pipeline_t a,b; sorting_pipeline_init(&a,seed); sorting_pipeline_init(&b,seed); a.spawn_interval_ms=b.spawn_interval_ms=800;
      for(int i=0;i<6000;i++){ sorting_pipeline_scan(&a,20,0); sorting_pipeline_scan(&b,20,0); }
      int same = a.cnt_zone[0]==b.cnt_zone[0]&&a.cnt_zone[1]==b.cnt_zone[1]&&a.cnt_zone[2]==b.cnt_zone[2]&&a.cnt_zone[3]==b.cnt_zone[3]&&a.cnt_reject==b.cnt_reject&&a.cnt_manual==b.cnt_manual;
      snprintf(d,sizeof d,"R/B/G/Y=%u/%u/%u/%u reject=%u manual=%u (direct model counters)",a.cnt_zone[0],a.cnt_zone[1],a.cnt_zone[2],a.cnt_zone[3],a.cnt_reject,a.cnt_manual);
      emit("determinism",same?"DETERMINISTIC_REPLAY_MATCH":"DETERMINISTIC_REPLAY_MISMATCH",now_ns(),a.clock_ms,d); if(!same) fails++; }

    /* ---- N-iteration host call-time measurement: SAFE_STOP_SENT -> STATE_STOPPED ---- */
    uint64_t *dur=malloc(sizeof(uint64_t)*(size_t)N); int stop_ok=0;
    for(int i=0;i<N;i++){
        sorting_pipeline_t q; sorting_pipeline_init(&q,seed+(uint32_t)i); q.spawn_interval_ms=800; int s; warm(&q,&s);
        uint64_t a=now_ns(); sorting_pipeline_scan(&q,20,1); uint64_t b=now_ns();
        dur[i]=b-a; if(q.stopped) stop_ok++;
    }
    uint64_t *srt=malloc(sizeof(uint64_t)*(size_t)N); memcpy(srt,dur,sizeof(uint64_t)*(size_t)N); qsort(srt,(size_t)N,sizeof(uint64_t),cmp_u64);
    double sum=0; for(int i=0;i<N;i++) sum+=(double)dur[i]; double mean=sum/N; double var=0; for(int i=0;i<N;i++){ double x=(double)dur[i]-mean; var+=x*x; } double sd=sqrt(var/N);
    FILE *lj=fopen(argv[3],"w");
    fprintf(lj,"{\"run_id\":\"%s\",\"measurement\":\"host model call time: SAFE_STOP_SENT -> STATE_STOPPED (one sorting_pipeline_scan with protective_stop=1)\",\"clock\":\"CLOCK_MONOTONIC (clock_gettime), single host, single clock\",\"samples\":%d,\"stop_observed\":%d,\"unit\":\"ns\",\"min\":%llu,\"p50\":%llu,\"p99\":%llu,\"max\":%llu,\"mean\":%.1f,\"stddev_population\":%.1f,\"jitter_definition\":\"stddev_population and (max-min) of per-sample call time\",\"range_max_minus_min\":%llu,\"caveat\":\"Host Linux function-call time of the C model; NOT an RTOS latency, NOT a QNX measurement, NOT a hard-real-time guarantee.\"}\n",
        run_id,N,stop_ok,(unsigned long long)srt[0],(unsigned long long)srt[N/2],(unsigned long long)srt[(int)(0.99*(N-1))],(unsigned long long)srt[N-1],mean,sd,(unsigned long long)(srt[N-1]-srt[0]));
    fclose(lj);
    if(stop_ok!=N) fails++;
    emit("latency","LATENCY_SUMMARY_WRITTEN",now_ns(),0,"see latency json");
    fclose(ev);
    printf("RESULT %s fails=%d samples=%d\n",fails?"FAIL":"PASS",fails,N);
    return fails?1:0;
}
