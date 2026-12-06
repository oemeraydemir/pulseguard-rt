/* HOST-ONLY Windows shim for <arpa/inet.h>.
 * MinGW-w64 has inet_pton in ws2tcpip.h but no inet_aton; provide it locally.
 */
#ifndef PG_HOST_SHIM_ARPA_INET_H
#define PG_HOST_SHIM_ARPA_INET_H
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
static __inline int pg_host_inet_aton(const char *cp, struct in_addr *inp)
{
    struct in_addr a;
    if (!cp || !inp || inet_pton(AF_INET, cp, &a) != 1) return 0;
    inp->s_addr = a.s_addr;
    return 1;
}
#define inet_aton pg_host_inet_aton
#else
#error "host_shim_bridge/arpa/inet.h is Windows-only; use the POSIX system header"
#endif
#endif
