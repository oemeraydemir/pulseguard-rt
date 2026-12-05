/* vplc_core.h -- PulseGuard Virtual PLC core + Modbus PDU handler (header-only, C99, no allocation, no I/O).
 *
 * EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  This is the C port of tool/virtual_plc.py: a project-owned PLC SIMULATOR (scan cycle, heartbeat
 * and comms watchdogs, SAFE_STOP latch, gated RESET, sequence/ACK judgement, outputs de-energised outside RUN).  It is not a certified PLC,
 * not a vendor runtime and not a physical device.  Compiling it, or running it on a host, proves nothing about QNX; only a qcc build that
 * ran on the QNX guest does, and only for what that run observed.
 *
 * Behaviour is defined by tool/virtual_plc.py and checked against it by differential tests (tool/test_vplc_c_parity.py): the same scripted
 * input sequence must give the same register image after every operation.  Do not change one side without the other.
 *
 * Register map (holding = master writes, input = PLC reports): see tool/virtual_plc.py and config/pulseguard/virtual_plant.json.
 * Time enters only through vplc_step()/vplc_note_activity()/vplc_write_holding() as an explicit millisecond clock: the core never reads a clock.
 */
#ifndef VPLC_CORE_H
#define VPLC_CORE_H

#include <stdint.h>
#include <string.h>

#define VPLC_NREG 64
enum { VPLC_ST_INIT = 0, VPLC_ST_RUN = 1, VPLC_ST_STOPPED = 2, VPLC_ST_FAULT = 3 };
enum { VPLC_F_HB = 1, VPLC_F_COMMS = 2, VPLC_F_SENSOR = 4 };
enum { VPLC_ACK_NONE = 0, VPLC_ACK_OK = 1, VPLC_ACK_STALE = 2, VPLC_ACK_INVALID = 3, VPLC_ACK_NOT_RUNNING = 4, VPLC_ACK_BUSY = 5 };
enum { VPLC_ARM_IDLE = 0, VPLC_ARM_BUSY = 1, VPLC_ARM_DONE = 2 };
enum { VPLC_H_HB = 0, VPLC_H_SEQ = 1, VPLC_H_ARM = 2, VPLC_H_ACTION = 3, VPLC_H_ZONE = 4, VPLC_H_SAFE = 5, VPLC_H_RESET = 6 };
enum { VPLC_I_STATE = 0, VPLC_I_FAULTS = 1, VPLC_I_SCAN = 2, VPLC_I_ACKSEQ = 3, VPLC_I_ACK = 4, VPLC_I_ARM1 = 5,
       VPLC_I_HBECHO = 9, VPLC_I_MOTION = 10, VPLC_I_RESETRES = 11, VPLC_I_ID = 12 };
#define VPLC_RESET_MAGIC 0xA55Au
#define VPLC_ID_CLASS_VIRTUAL 0xB001u

typedef struct {
    uint16_t hold[VPLC_NREG];
    uint16_t inp[VPLC_NREG];
    int state;
    uint16_t faults;
    uint32_t scans;
    int have_last_seq;
    uint16_t last_seq, seq_seen;
    int arm_timer[4];
    uint16_t last_hb;
    int have_hb;                      /* last_hb_change is valid */
    int64_t last_hb_change;
    int have_first;                   /* first_activity is valid */
    int64_t first_activity;
    int ever_connected;
    int64_t last_activity;
    uint32_t reset_rejected;
    int scan_ms, hb_timeout_ms, comms_timeout_ms, task_scans;
} vplc_t;

static inline void vplc_init(vplc_t *p, int scan_ms, int hb_timeout_ms, int comms_timeout_ms, int task_scans)
{
    memset(p, 0, sizeof *p);
    p->scan_ms = scan_ms; p->hb_timeout_ms = hb_timeout_ms;
    p->comms_timeout_ms = comms_timeout_ms; p->task_scans = task_scans;
    p->state = VPLC_ST_INIT;
    p->inp[VPLC_I_ID] = (uint16_t)VPLC_ID_CLASS_VIRTUAL;
}

static inline void vplc_note_activity(vplc_t *p, int64_t now)
{
    p->last_activity = now;
    p->ever_connected = 1;
    if (!p->have_first) { p->have_first = 1; p->first_activity = now; }
}

/* returns 0 on success, -1 if the block does not fit the table (nothing is written) */
static inline int vplc_write_holding(vplc_t *p, int addr, const uint16_t *vals, int n, int64_t now)
{
    int i;
    if (addr < 0 || n < 0 || addr + n > VPLC_NREG) return -1;
    for (i = 0; i < n; i++) p->hold[addr + i] = vals[i];
    if (addr <= VPLC_H_HB && VPLC_H_HB < addr + n) {
        uint16_t v = p->hold[VPLC_H_HB];
        if (v != p->last_hb || !p->have_hb) { p->last_hb = v; p->last_hb_change = now; p->have_hb = 1; }
    }
    return 0;
}

/* table: 0 = holding, 1 = input.  returns 0 on success, -1 if out of range */
static inline int vplc_read(const vplc_t *p, int table, int addr, int n, uint16_t *out)
{
    const uint16_t *t = table == 0 ? p->hold : p->inp;
    if (addr < 0 || n < 1 || addr + n > VPLC_NREG) return -1;
    memcpy(out, t + addr, (size_t)n * sizeof(uint16_t));
    return 0;
}

static inline void vplc_inject_sensor_fault(vplc_t *p, int on)
{
    if (on) p->faults |= VPLC_F_SENSOR; else p->faults &= (uint16_t)~VPLC_F_SENSOR;
}

/* heartbeat watchdog is armed by the first heartbeat or, fail-closed, by the first bus activity */
static inline int vplc_hb_ref(const vplc_t *p, int64_t *ref)
{
    if (p->have_hb) { *ref = p->last_hb_change; return 1; }
    if (p->have_first) { *ref = p->first_activity; return 1; }
    return 0;
}
static inline int vplc_hb_fresh(const vplc_t *p, int64_t now)
{
    int64_t r;
    return vplc_hb_ref(p, &r) && now - r <= p->hb_timeout_ms;
}
static inline int vplc_comms_fresh(const vplc_t *p, int64_t now)
{
    return !p->ever_connected || now - p->last_activity <= p->comms_timeout_ms;
}

static inline void vplc_judge(vplc_t *p, uint16_t seq)
{
    uint16_t *h = p->hold;
    int ack = VPLC_ACK_OK;
    if (p->have_last_seq) {
        uint16_t diff = (uint16_t)(seq - p->last_seq);
        if (diff == 0 || diff >= 0x8000u) ack = VPLC_ACK_STALE;
    }
    if (ack == VPLC_ACK_OK) {
        uint16_t arm = h[VPLC_H_ARM], act = h[VPLC_H_ACTION], zone = h[VPLC_H_ZONE];
        if (!(arm >= 1 && arm <= 4) || !(act == 1 || act == 2) || (act == 1 && !(zone >= 1 && zone <= 4))) {
            ack = VPLC_ACK_INVALID;
        } else if (p->state != VPLC_ST_RUN) {
            ack = VPLC_ACK_NOT_RUNNING;
        } else if (p->inp[VPLC_I_ARM1 + arm - 1] == VPLC_ARM_BUSY) {
            ack = VPLC_ACK_BUSY;
        } else {
            p->inp[VPLC_I_ARM1 + arm - 1] = VPLC_ARM_BUSY;
            p->arm_timer[arm - 1] = p->task_scans;
        }
    }
    if (ack != VPLC_ACK_STALE) { p->last_seq = seq; p->have_last_seq = 1; }   /* a rejected-but-newer command still advances the mark */
    p->inp[VPLC_I_ACKSEQ] = seq;
    p->inp[VPLC_I_ACK] = (uint16_t)ack;
}

static inline void vplc_step(vplc_t *p, int64_t now)
{
    uint16_t *h = p->hold;
    int a;
    p->scans++;
    if (p->state == VPLC_ST_INIT) p->state = VPLC_ST_RUN;
    {   /* watchdogs: sticky until an accepted reset */
        int64_t r;
        if (!vplc_hb_fresh(p, now) && vplc_hb_ref(p, &r)) p->faults |= VPLC_F_HB;
        if (!vplc_comms_fresh(p, now)) p->faults |= VPLC_F_COMMS;
    }
    if (h[VPLC_H_SAFE] && p->state == VPLC_ST_RUN) p->state = VPLC_ST_STOPPED;
    if (p->faults && p->state == VPLC_ST_RUN) p->state = VPLC_ST_FAULT;
    for (a = 0; a < 4; a++) {                   /* any state but RUN aborts running tasks */
        if (p->state != VPLC_ST_RUN) {
            if (p->inp[VPLC_I_ARM1 + a] == VPLC_ARM_BUSY) p->inp[VPLC_I_ARM1 + a] = VPLC_ARM_IDLE;
            p->arm_timer[a] = 0;
        } else if (p->inp[VPLC_I_ARM1 + a] == VPLC_ARM_BUSY) {
            p->arm_timer[a] -= 1;
            if (p->arm_timer[a] <= 0) p->inp[VPLC_I_ARM1 + a] = VPLC_ARM_DONE;
        }
    }
    if (h[VPLC_H_SEQ] != p->seq_seen) { p->seq_seen = h[VPLC_H_SEQ]; vplc_judge(p, h[VPLC_H_SEQ]); }
    if (h[VPLC_H_RESET] == VPLC_RESET_MAGIC) {  /* accepted only when the cause is gone; a refused request changes nothing */
        int cause_gone;
        h[VPLC_H_RESET] = 0;
        cause_gone = !h[VPLC_H_SAFE] && !(p->faults & VPLC_F_SENSOR) && vplc_hb_fresh(p, now) && vplc_comms_fresh(p, now);
        if ((p->state == VPLC_ST_STOPPED || p->state == VPLC_ST_FAULT) && cause_gone) {
            p->state = VPLC_ST_RUN; p->faults = 0; p->inp[VPLC_I_RESETRES] = 1;
        } else {
            p->inp[VPLC_I_RESETRES] = 2; p->reset_rejected++;
        }
    }
    p->inp[VPLC_I_STATE] = (uint16_t)p->state;
    p->inp[VPLC_I_FAULTS] = p->faults;
    p->inp[VPLC_I_SCAN] = (uint16_t)(p->scans & 0xFFFFu);
    p->inp[VPLC_I_HBECHO] = p->last_hb;
    p->inp[VPLC_I_MOTION] = p->state == VPLC_ST_RUN ? 1 : 0;
}

/* ---- Modbus PDU (function codes 3, 4, 6, 16) ----------------------------------------------------------------------------------------
 * Writes the response PDU to `rsp` (capacity >= 254) and returns its length (>= 2).  Exceptions: 1 illegal function, 2 illegal address,
 * 3 illegal value.  Extra bytes after the fields a function needs are ignored for 3/4/6 (as in the Python reference). */
static inline int vplc_exc(uint8_t *rsp, uint8_t fc, uint8_t code) { rsp[0] = (uint8_t)(fc | 0x80u); rsp[1] = code; return 2; }
static inline unsigned vplc_u16(const uint8_t *b) { return ((unsigned)b[0] << 8) | b[1]; }
#define vplc_u16_pub vplc_u16

static inline int vplc_handle_pdu(vplc_t *p, const uint8_t *pdu, int len, int64_t now, uint8_t *rsp)
{
    uint8_t fc;
    if (len < 1) return vplc_exc(rsp, 0, 3);
    fc = pdu[0];
    if (fc == 3 || fc == 4) {
        unsigned addr, cnt;
        uint16_t vals[125];
        int i;
        if (len < 5) return vplc_exc(rsp, fc, 3);
        addr = vplc_u16(pdu + 1); cnt = vplc_u16(pdu + 3);
        if (cnt < 1 || cnt > 125) return vplc_exc(rsp, fc, 3);
        if (vplc_read(p, fc == 3 ? 0 : 1, (int)addr, (int)cnt, vals) != 0) return vplc_exc(rsp, fc, 2);
        rsp[0] = fc; rsp[1] = (uint8_t)(cnt * 2);
        for (i = 0; i < (int)cnt; i++) { rsp[2 + 2 * i] = (uint8_t)(vals[i] >> 8); rsp[3 + 2 * i] = (uint8_t)(vals[i] & 0xFF); }
        return 2 + 2 * (int)cnt;
    }
    if (fc == 6) {
        unsigned addr, val;
        uint16_t v;
        if (len < 5) return vplc_exc(rsp, fc, 3);
        addr = vplc_u16(pdu + 1); val = vplc_u16(pdu + 3); v = (uint16_t)val;
        if (vplc_write_holding(p, (int)addr, &v, 1, now) != 0) return vplc_exc(rsp, fc, 2);
        memcpy(rsp, pdu, 5);
        return 5;
    }
    if (fc == 16) {
        unsigned addr, cnt, bc;
        uint16_t vals[123];
        int i;
        if (len < 6) return vplc_exc(rsp, fc, 3);
        addr = vplc_u16(pdu + 1); cnt = vplc_u16(pdu + 3); bc = pdu[5];
        if (cnt < 1 || cnt > 123 || bc != cnt * 2 || (unsigned)len != 6 + bc) return vplc_exc(rsp, fc, 3);
        for (i = 0; i < (int)cnt; i++) vals[i] = (uint16_t)vplc_u16(pdu + 6 + 2 * i);
        if (vplc_write_holding(p, (int)addr, vals, (int)cnt, now) != 0) return vplc_exc(rsp, fc, 2);
        memcpy(rsp, pdu, 5);
        return 5;
    }
    return vplc_exc(rsp, fc, 1);
}

#endif /* VPLC_CORE_H */
