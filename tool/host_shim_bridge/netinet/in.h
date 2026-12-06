/* HOST-ONLY Windows shim for <netinet/in.h>.  QNX/Linux use the real header. */
#ifndef PG_HOST_SHIM_NETINET_IN_H
#define PG_HOST_SHIM_NETINET_IN_H
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#error "host_shim_bridge/netinet/in.h is Windows-only; use the POSIX system header"
#endif
#endif
