/* HOST-ONLY Windows shim for <sys/socket.h>.
 * MinGW-w64 exposes BSD sockets through winsock2.h/ws2tcpip.h; QNX uses the real
 * POSIX header.  This shim is used ONLY by -Itool/host_shim_bridge host tests.
 */
#ifndef PG_HOST_SHIM_SYS_SOCKET_H
#define PG_HOST_SHIM_SYS_SOCKET_H
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#ifndef MSG_DONTWAIT
#define MSG_DONTWAIT 0      /* host JSON test never runs the TCP server */
#endif
static __inline int pg_host_setsockopt(int s, int level, int opt,
                                       const void *val, int len)
{
    return setsockopt(s, level, opt, (const char *)val, len);
}
#define setsockopt(s, level, opt, val, len) \
    pg_host_setsockopt((s), (level), (opt), (val), (len))
#else
#error "host_shim_bridge/sys/socket.h is Windows-only; use the POSIX system header"
#endif
#endif
