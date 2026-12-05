/* t_vplc_core_driver.c -- stdin-driven harness around src/vplc_core.h for differential tests against tool/virtual_plc.py.
 * HOST TEST TOOL ONLY (EVIDENCE CLASS: SIMULATION).  Commands, one per line, answers on stdout:
 *   INIT scan hb comms task | ACT t | W t addr n v1..vn | STEP t | R table addr n | SENSOR 0|1 | PDU t hexbytes | DUMP */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../src/vplc_core.h"

static void dump(const vplc_t *p)
{
    int i;
    printf("D state=%d faults=%u scans=%u rejected=%u inp:", p->state, p->faults, p->scans, p->reset_rejected);
    for (i = 0; i < 13; i++) printf(" %u", p->inp[i]);
    printf(" hold:");
    for (i = 0; i < 8; i++) printf(" %u", p->hold[i]);
    printf("\n");
}

int main(void)
{
    char line[1024];
    vplc_t plc;
    vplc_init(&plc, 10, 100, 500, 50);
    while (fgets(line, sizeof line, stdin)) {
        char cmd[16];
        char *rest;
        if (sscanf(line, "%15s", cmd) != 1) continue;
        rest = line + strlen(cmd) + (line[strlen(cmd)] ? 1 : 0);
        if (!strcmp(cmd, "INIT")) {
            int a, b, c, d;
            if (sscanf(rest, "%d %d %d %d", &a, &b, &c, &d) == 4) vplc_init(&plc, a, b, c, d);
            printf("OK\n");
        } else if (!strcmp(cmd, "ACT")) {
            long long t;
            if (sscanf(rest, "%lld", &t) == 1) vplc_note_activity(&plc, t);
            printf("OK\n");
        } else if (!strcmp(cmd, "W")) {
            long long t; int addr, n, i, off = 0, k;
            uint16_t v[130];
            if (sscanf(rest, "%lld %d %d%n", &t, &addr, &n, &k) >= 3) {
                off = k;
                for (i = 0; i < n && i < 130; i++) { int x, kk; if (sscanf(rest + off, "%d%n", &x, &kk) != 1) break; v[i] = (uint16_t)x; off += kk; }
                printf(vplc_write_holding(&plc, addr, v, n, t) == 0 ? "OK\n" : "IDX\n");
            }
        } else if (!strcmp(cmd, "STEP")) {
            long long t;
            if (sscanf(rest, "%lld", &t) == 1) vplc_step(&plc, t);
            printf("OK\n");
        } else if (!strcmp(cmd, "R")) {
            int tb, addr, n, i; uint16_t v[130];
            if (sscanf(rest, "%d %d %d", &tb, &addr, &n) == 3) {
                if (n > 130 || vplc_read(&plc, tb, addr, n, v) != 0) printf("IDX\n");
                else { printf("V"); for (i = 0; i < n; i++) printf(" %u", v[i]); printf("\n"); }
            }
        } else if (!strcmp(cmd, "SENSOR")) {
            int on;
            if (sscanf(rest, "%d", &on) == 1) vplc_inject_sensor_fault(&plc, on);
            printf("OK\n");
        } else if (!strcmp(cmd, "PDU")) {
            long long t; int k = 0, kk = 0, len = 0, i, rl; uint8_t pdu[300], rsp[300]; unsigned b;
            if (sscanf(rest, "%lld%n", &t, &k) >= 1) {
                while (len < 300 && sscanf(rest + k, "%x%n", &b, &kk) == 1) { pdu[len++] = (uint8_t)b; k += kk; }
                rl = vplc_handle_pdu(&plc, pdu, len, t, rsp);
                printf("P");
                for (i = 0; i < rl; i++) printf(" %02x", rsp[i]);
                printf("\n");
            }
        } else if (!strcmp(cmd, "DUMP")) {
            dump(&plc);
        }
    }
    return 0;
}
