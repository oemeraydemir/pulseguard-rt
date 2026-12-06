/* HOST-ONLY Windows shim for <sys/select.h>.  select() lives in winsock2.h. */
#ifndef PG_HOST_SHIM_SYS_SELECT_H
#define PG_HOST_SHIM_SYS_SELECT_H
#ifdef _WIN32
#include <winsock2.h>
#else
#error "host_shim_bridge/sys/select.h is Windows-only; use the POSIX system header"
#endif
#endif
