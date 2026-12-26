/// Reclaims every socket of this process the way iOS does for a suspended
/// app: pid_shutdown_sockets(self, SHUTDOWN_SOCKET_LEVEL_DISCONNECT_ALL).
/// Returns 0 on success.
int xauxat_reclaim_own_sockets(void);
