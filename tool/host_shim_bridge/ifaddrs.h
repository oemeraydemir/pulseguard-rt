/* HOST-ONLY Windows stub for <ifaddrs.h>.
 *
 * The bridge host test compiles the production telemetry_bridge.c only to call
 * build_json(); it never enumerates interfaces.  MinGW-w64 has neither the
 * header nor the getifaddrs symbol, so this stub returns "no interfaces" and
 * is used ONLY under -Itool/host_shim_bridge.  QNX builds never see it.
 */
#ifndef PG_HOST_SHIM_IFADDRS_H
#define PG_HOST_SHIM_IFADDRS_H
#ifdef _WIN32
#include <winsock2.h>
struct ifaddrs {
    struct ifaddrs *ifa_next;
    char *ifa_name;
    unsigned int ifa_flags;
    struct sockaddr *ifa_addr;
    struct sockaddr *ifa_netmask;
    void *ifa_data;
};
static __inline int getifaddrs(struct ifaddrs **out)
{
    if (out) *out = NULL;
    return -1;
}
static __inline void freeifaddrs(struct ifaddrs *p) { (void)p; }
#else
#error "host_shim_bridge/ifaddrs.h is Windows-only; use the POSIX system header"
#endif
#endif
