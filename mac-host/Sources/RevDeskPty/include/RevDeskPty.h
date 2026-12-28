#ifndef REVDESK_PTY_H
#define REVDESK_PTY_H

#include <sys/types.h>

/// Starts `path` with `argv` / `envp` in a new pseudo-terminal of `cols` x `rows`, as a session leader
/// whose controlling terminal is that pty, working directory `cwd`. Signals are back to their
/// defaults and none of the host's other file descriptors leak into it.
/// Returns the child's pid and stores the pty's master side in `*master_fd`, or returns -1.
pid_t tm_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                   unsigned short cols, unsigned short rows, int *master_fd);

/// Tells the pty (and so the program in it, by SIGWINCH) its new size. 0 on success.
int tm_pty_resize(int master_fd, unsigned short cols, unsigned short rows);

#endif
