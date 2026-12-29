#ifndef C_KOUEN_SYS_H
#define C_KOUEN_SYS_H

#include <stddef.h>

// Declarations only — no system headers here. The implementations (in shim.c) need feature macros
// (_XOPEN_SOURCE for posix_openpt, a hand-rolled ucred for SO_PEERCRED) and the system includes that
// come with them; keeping those out of the module's umbrella header avoids leaking a conflicting
// `fd_set` definition into the Swift `CKouenSys` module (it clashed with `CDispatch`'s).
//
// These wrap C facilities Swift can't call portably: the variadic `ioctl`/`open`/`fcntl` (unavailable
// to Swift on Linux), `SO_PEERCRED`/`struct ucred` (gated behind _GNU_SOURCE), and the `posix_openpt`
// family (gated behind _XOPEN_SOURCE).

int kouen_pty_set_winsize(int fd, unsigned short rows, unsigned short cols);
int kouen_pty_get_winsize(int fd, unsigned short *rows, unsigned short *cols);
int kouen_pty_make_controlling(int fd);
int kouen_open_rdwr(const char *path);
int kouen_set_nonblocking(int fd);
int kouen_set_cloexec(int fd);
// Async-signal-safe close loop for forked children before exec. Pass -1 to disable `keep_fd` or
// `already_closed_fd`. `upper_bound` is computed parent-side before fork.
void kouen_close_fds_from(int min_fd, int upper_bound, int keep_fd, int already_closed_fd);

// Peer UID of a connected AF_UNIX stream socket (getpeereid on Darwin, SO_PEERCRED on Linux), or -1.
long kouen_peer_uid(int fd);

// Open a PTY master (O_RDWR|O_NOCTTY), grant + unlock it, and write the slave device path into
// `slave_path` (a caller buffer of `slave_len` bytes). Returns the master fd, or -1 on failure.
int kouen_open_pty_master(char *slave_path, size_t slave_len);

#endif /* C_KOUEN_SYS_H */
