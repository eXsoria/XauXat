#include <unistd.h>
#include "Reclaim.h"

// SYS_pid_shutdown_sockets and SHUTDOWN_SOCKET_LEVEL_DISCONNECT_ALL from
// XNU's bsd/kern/syscalls.master and bsd/sys/socket.h. macOS only.
int xauxat_reclaim_own_sockets(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return syscall(436, getpid(), 2);
#pragma clang diagnostic pop
}
