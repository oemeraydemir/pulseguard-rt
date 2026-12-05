/* Test helper: send a bounded number of pulses to a named endpoint.
 * Used only to exercise tool/t_loop.c lifecycle and verdict paths on QNX.
 * usage: t_loop_sender [pulses=40] [name=prt_test]
 * exit: 0 = all pulses sent, 1 = connection/send failure.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/dispatch.h>

int main(int argc, char **argv)
{
    int n = argc > 1 ? atoi(argv[1]) : 40;
    const char *name = argc > 2 ? argv[2] : "prt_test";
    if (n <= 0 || n > (_PULSE_CODE_MAXAVAIL - _PULSE_CODE_MINAVAIL + 1)) {
        fprintf(stderr, "t_loop_sender: pulses must be 1..%d\n",
                _PULSE_CODE_MAXAVAIL - _PULSE_CODE_MINAVAIL + 1);
        return 1;
    }
    int coid = name_open(name, 0);
    if (coid == -1) {
        fprintf(stderr, "name_open(%s) failed: errno=%d (%s)\n", name, errno, strerror(errno));
        return 1;
    }
    for (int i = 0; i < n; i++) {
        if (MsgSendPulse(coid, _PULSE_CODE_MINAVAIL, _PULSE_CODE_MINAVAIL + i, i) == -1) {
            fprintf(stderr, "MsgSendPulse %d failed: errno=%d\n", i, errno);
            name_close(coid);
            return 1;
        }
    }
    name_close(coid);
    printf("T_LOOP_SENDER sent=%d name=%s\n", n, name);
    return 0;
}
