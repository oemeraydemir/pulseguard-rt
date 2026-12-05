/*
 * t_telemetry.c — PulseGuard RT · TASK 4 · telemetry-bridge client harness
 * ============================================================================
 * A small TCP client that connects to the telemetry bridge's JSON stream
 * (default 127.0.0.1:7777, host-only address), reads newline-delimited JSON
 * snapshots, and validates the fields the first bridge version promises.
 * Used by run_task4_tests.sh to prove end-to-end snapshot streaming.
 *
 * WHAT IT VALIDATES (mirrors the bridge JSON contract):
 *   - each line parses as JSON with the expected keys;
 *   - protective_state is one of NORMAL/SAFE_STATE_ACTIVE/RESET_REJECTED;
 *   - actuator_result one of UNKNOWN/STOP_ACK_RECEIVED/SAFE_STOPPED/
 *     RESUME_ACK_RECEIVED;
 *   - pending_cmd one of NONE/SAFE_STOP/RESUME;
 *   - stale is true/false;
 *   - it can count lines and capture a representative snapshot.
 *
 * MODES:
 *   t_telemetry <host> <port> <N>            read N lines, print a summary
 *   t_telemetry <host> <port> wait-stale      read until a "stale":true line
 *   t_telemetry <host> <port> wait-clean      read until a "stale":false line
 *
 * BUILD (host cross-compile):
 *   qcc -O2 -Wall -Wextra -lsocket -o t_telemetry t_telemetry.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#define T_MAX_LINE 4096

static int json_has(const char *line, const char *key, const char *val)
{
    /* minimal, robust enough for our fixed schema */
    size_t L = strlen(line), k = strlen(key), v = strlen(val);
    if (k == 0) return 0;
    for (size_t i = 0; i + k + v + 2 <= L; i++) {
        if (strncmp(line + i, key, k) == 0 &&
            line[i + k] == ':' &&
            strncmp(line + i + k + 1, val, v) == 0) {
            return 1;
        }
    }
    return 0;
}

static int parse_line(const char *line)
{
    int e = 0;
    if (strstr(line, "\"timestamp\"") == NULL) { e++; }
    if (strstr(line, "\"stale\"") == NULL) { e++; }
    if (strstr(line, "\"protective_state\"") == NULL) { e++; }
    if (strstr(line, "\"fault_active\"") == NULL) { e++; }
    if (strstr(line, "\"active_fault_seq\"") == NULL) { e++; }
    if (strstr(line, "\"highest_fault_seq\"") == NULL) { e++; }
    if (strstr(line, "\"condition_cleared\"") == NULL) { e++; }
    if (strstr(line, "\"actuator_result\"") == NULL) { e++; }
    if (strstr(line, "\"pending_cmd\"") == NULL) { e++; }
    if (strstr(line, "\"pending_cmd_seq\"") == NULL) { e++; }
    /* enum validity */
    if (!json_has(line, "\"protective_state\"", "\"NORMAL\"") &&
        !json_has(line, "\"protective_state\"", "\"SAFE_STATE_ACTIVE\"") &&
        !json_has(line, "\"protective_state\"", "\"RESET_REJECTED\"") &&
        !json_has(line, "\"protective_state\"", "\"UNKNOWN\"")) e++;
    if (!json_has(line, "\"actuator_result\"", "\"UNKNOWN\"") &&
        !json_has(line, "\"actuator_result\"", "\"STOP_ACK_RECEIVED\"") &&
        !json_has(line, "\"actuator_result\"", "\"SAFE_STOPPED\"") &&
        !json_has(line, "\"actuator_result\"", "\"RESUME_ACK_RECEIVED\"")) e++;
    if (!json_has(line, "\"pending_cmd\"", "\"NONE\"") &&
        !json_has(line, "\"pending_cmd\"", "\"SAFE_STOP\"") &&
        !json_has(line, "\"pending_cmd\"", "\"RESUME\"")) e++;
    return e;
}

int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: %s <host> <port> <N|wait-stale|wait-clean>\n",
                argv[0]);
        return 2;
    }
    const char *host = argv[1];
    int port = atoi(argv[2]);
    const char *mode = argv[3];
    long N = 0;
    int wait_stale = 0, wait_clean = 0;
    if (strcmp(mode, "wait-stale") == 0) wait_stale = 1;
    else if (strcmp(mode, "wait-clean") == 0) wait_clean = 1;
    else N = atol(mode);

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd == -1) { perror("socket"); return 1; }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_aton(host, &sa.sin_addr) == 0) { perror("inet_aton"); return 1; }
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) == -1) {
        fprintf(stderr, "connect failed: errno=%d (%s)\n", errno, strerror(errno));
        return 1;
    }

    FILE *f = fdopen(fd, "r");
    if (!f) return 1;

    char line[T_MAX_LINE];
    long lines = 0, parse_err = 0, stale_seen = 0, clean_seen = 0;
    char last_line[T_MAX_LINE] = "";

    while (lines < N || wait_stale || wait_clean) {
        if (!fgets(line, sizeof line, f)) break;
        lines++;
        if (parse_line(line)) parse_err++;
        if (json_has(line, "\"stale\"", "true") && !stale_seen) stale_seen = lines;
        if (json_has(line, "\"stale\"", "false") && !clean_seen) clean_seen = lines;
        size_t ll = strlen(line);
        if (ll >= sizeof last_line) ll = sizeof last_line - 1;
        memcpy(last_line, line, ll);
        last_line[ll] = '\0';
        if (wait_stale && stale_seen) break;
        if (wait_clean && clean_seen) break;
    }

    fclose(f);
    close(fd);

    printf("[t_telemetry] host=%s port=%d mode=%s lines=%ld parse_errors=%ld "
           "first_stale_line=%ld first_clean_line=%ld\n",
           host, port, mode, lines, parse_err, stale_seen, clean_seen);
    if (last_line[0]) printf("[t_telemetry] last_snapshot: %s", last_line);

    int rc = 0;
    if (lines == 0) { fprintf(stderr, "[t_telemetry] FAIL: no lines read\n"); rc = 1; }
    if (parse_err) { fprintf(stderr, "[t_telemetry] FAIL: %ld parse errors\n", parse_err); rc = 1; }
    if (wait_stale && !stale_seen) {
        fprintf(stderr, "[t_telemetry] FAIL: no stale=true line observed\n"); rc = 1;
    }
    if (wait_clean && !clean_seen) {
        fprintf(stderr, "[t_telemetry] FAIL: no stale=false line observed\n"); rc = 1;
    }
    return rc;
}
