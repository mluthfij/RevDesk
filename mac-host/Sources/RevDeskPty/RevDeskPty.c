#include "RevDeskPty.h"

#include <signal.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

pid_t tm_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                   unsigned short cols, unsigned short rows, int *master_fd) {
    struct winsize size = {0};
    size.ws_col = cols;
    size.ws_row = rows;
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &size);
    if (pid < 0) return -1;
    if (pid == 0) {
        // Child: only async-signal-safe calls until execve.
        sigset_t none;
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, NULL);
        for (int sig = 1; sig < NSIG; sig++) signal(sig, SIG_DFL);
        int max = getdtablesize();
        for (int fd = 3; fd < max; fd++) close(fd);
        if (cwd != NULL) (void)chdir(cwd);
        execve(path, argv, envp);
        _exit(127);
    }
    *master_fd = master;
    return pid;
}

int tm_pty_resize(int master_fd, unsigned short cols, unsigned short rows) {
    struct winsize size = {0};
    size.ws_col = cols;
    size.ws_row = rows;
    return ioctl(master_fd, TIOCSWINSZ, &size);
}
