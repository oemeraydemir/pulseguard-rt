/* t_sorting_resume.c — package identity & accounting across protective stop/resume.
 * Host test of sorting_plc.h only (no QNX).  gcc -Itool -o t t_sorting_resume.c */
#include <stdio.h>
#include <string.h>
#include "../src/sorting_plc.h"
static int checks=0, fails=0;
#define CK(c,n) do{checks++; if(c) printf("PASS  %s\n",n); else {fails++; printf("FAIL  %s\n",n);} }while(0)
static void run_until(sorting_cell_t *c, sorting_step_t st){ int g=0; while(c->step!=st && g++<200000) sorting_cell_scan(c,20,0); }
int main(void){
  sorting_step_t stops[] = { SS_INFEED, SS_WEIGHING, SS_CLASSIFICATION, SS_ROBOT_GRIP, SS_ROBOT_LIFT, SS_ROBOT_TRANSFER, SS_ROBOT_PLACE, SS_DESTINATION_VERIFY, SS_PACKAGE_COMPLETE };
  for (unsigned i=0;i<sizeof stops/sizeof *stops;i++){
    sorting_cell_t c; sorting_cell_init(&c, 20261115);
    int g=0; while (c.cnt_A+c.cnt_B+c.cnt_C+c.cnt_manual+c.cnt_reject < 2 && g++<400000) sorting_cell_scan(&c,20,0); /* some history */
    run_until(&c, stops[i]);
    /* may already be on a different route; only proceed if we reached the step */
    if (c.step != stops[i]) { /* route skipped this step (e.g. manual route) -> try next package */
      int k=0; while (c.step != stops[i] && k++<20) { sorting_cell_scan(&c,20,0); run_until(&c, stops[i]); }
    }
    if (c.step != stops[i]) continue;
    uint32_t id = c.current.id; int had = c.has_current;
    sorting_cell_scan(&c,20,1);                           /* protective stop */
    CK(c.step==SS_SAFE_STOPPED && c.interrupted_step==stops[i], "stop freezes and records interrupted step");
    uint32_t t0=c.step_ms; for(int k=0;k<50;k++) sorting_cell_scan(&c,20,1);
    CK(c.step==SS_SAFE_STOPPED && c.step_ms==t0 && c.current.id==id, "frozen: no motion, identity unchanged during stop");
    sorting_cell_reset_after_resume(&c);
    CK(c.has_current==had && c.current.id==id, "resume keeps SAME package_id (not dropped)");
    CK(sorting_cell_accounting_ok(&c), "accounting invariant right after resume");
    g=0; uint32_t cm=c.cnt_manual; while (c.step!=SS_IDLE && g++<200000) sorting_cell_scan(&c,20,0);
    CK(c.step==SS_IDLE && sorting_cell_accounting_ok(&c), "returns to IDLE with invariant holding");
    if (stops[i]!=SS_PACKAGE_COMPLETE) CK(c.cnt_manual==cm+1 && c.cnt_interrupted>=1, "interrupted package counted once at manual inspection");
    else CK(c.cnt_manual==cm, "already-completed package not double counted");
  }
  /* repeated stop/resume storms never break accounting or duplicate IDs */
  { sorting_cell_t c; sorting_cell_init(&c, 7); uint32_t last_id=0xFFFFFFFFu; int ok=1;
    for (int n=0;n<3000;n++){ for(int k=0;k<(n%37)+1;k++) sorting_cell_scan(&c,20,0);
      if (c.has_current && n%5==0) { sorting_cell_scan(&c,20,1); sorting_cell_reset_after_resume(&c); }
      if (!sorting_cell_accounting_ok(&c)) ok=0;
      if (c.has_current && c.current.id!=last_id){ if(last_id!=0xFFFFFFFFu && c.current.id!=last_id+1) ok=0; last_id=c.current.id; } }
    CK(ok, "stop/resume storm: accounting holds, package ids strictly sequential (no collision)"); }
  printf("RESULT checks=%d fails=%d\nRESULT %s\n",checks,fails,fails?"FAIL":"PASS");
  return fails?1:0; }
