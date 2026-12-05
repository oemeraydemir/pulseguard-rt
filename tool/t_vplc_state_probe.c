/* t_vplc_state_probe.c -- read-only Modbus TCP probe of a running Virtual PLC (plain C, no Python on the guest).
 *
 * EVIDENCE CLASS: VIRTUAL_PLC / SYNTHETIC.  Reads input registers 0..12 once and prints one JSON line.
 * It never writes a register, so it can observe the live PLC while virtual_cell -P vplc is running.
 *
 * Usage: t_vplc_state_probe [--port N]   (default 1502)
 * Exit: 0 on a valid read, 2 on connect/I/O failure.
 */
#define _POSIX_C_SOURCE 200112L
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int rx_all(int fd, uint8_t *b, int n)
{
    int got = 0;
    while (got < n) {
        struct pollfd p;
        ssize_t r;
        p.fd = fd; p.events = POLLIN; p.revents = 0;
        if (poll(&p, 1, 2000) <= 0) return -1;
        r = recv(fd, b + got, (size_t)(n - got), 0);
        if (r <= 0) return -1;
        got += (int)r;
    }
    return 0;
}

int main(int argc, char **argv)
{
    int i, port = 1502, fd;
    uint8_t h[7], q[12], rsp[64];
    uint16_t v[13], ln;
    struct sockaddr_in a;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) port = atoi(argv[++i]);
        else { fprintf(stderr, "usage: t_vplc_state_probe [--port N]\n"); return 2; }
    }
    if (port < 1 || port > 65535) { fprintf(stderr, "bad port\n"); return 2; }

    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return 2;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, "127.0.0.1", &a.sin_addr) != 1 || connect(fd, (struct sockaddr *)&a, sizeof a) != 0) {
        close(fd); return 2;
    }

    /* MBAP: transaction 1, protocol 0, length 6 (unit + 5-byte PDU), unit 1.
       PDU: FC4, address 0, quantity 13. */
    q[0] = 0; q[1] = 1; q[2] = 0; q[3] = 0; q[4] = 0; q[5] = 6; q[6] = 1;
    q[7] = 4; q[8] = 0; q[9] = 0; q[10] = 0; q[11] = 13;
    if (send(fd, q, sizeof q, 0) != (ssize_t)sizeof q || rx_all(fd, h, 7) != 0) { close(fd); return 2; }
    ln = (uint16_t)((h[4] << 8) | h[5]);
    if (ln < 3 || ln > (uint16_t)sizeof rsp + 1) { close(fd); return 2; }
    if (rx_all(fd, rsp, (int)(ln - 1)) != 0) { close(fd); return 2; }
    if (rsp[0] != 4 || rsp[1] != 26) { close(fd); return 2; }
    for (i = 0; i < 13; i++) v[i] = (uint16_t)((rsp[2 + 2 * i] << 8) | rsp[3 + 2 * i]);
    close(fd);

    printf("{\"schema\":\"pulseguard.vplc_state/1\",\"identity\":\"0x%04X\",\"state\":%u,\"faults\":%u,\"motion\":%u,\"safe\":%u,\"hbecho\":%u}\n",
           (unsigned)v[12], (unsigned)v[0], (unsigned)v[1], (unsigned)v[10], (unsigned)v[5], (unsigned)v[9]);
    return 0;
}
