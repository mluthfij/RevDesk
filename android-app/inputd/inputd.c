/*
 * revdesk-inputd: reads Bluetooth / USB mice and keyboards straight from the tablet's kernel and,
 * while the RevDesk app streams and asks for it, grabs them (EVIOCGRAB) so Android no longer sees
 * them: no Android arrow (one cursor, the Mac's), no Android shortcuts on Meta + letter. Their raw
 * events go to the app over the abstract socket "@revdesk-input"; the app forwards them to the Mac.
 *
 * Safety: the grab only lasts while the app's socket is connected and says "GRAB 1". The socket
 * closing (app paused, crashed, killed) releases every device at once, so the tablet never loses
 * its mouse.
 *
 * App → daemon lines:  GRAB 1 | GRAB 0 | LIST
 * Daemon → app lines:  DEVS <n>, then n × "DEV <mouse|keyboard|both> <grabbed 0|1> <name>"
 *                      M … / K … (see inputd_core.h), only while grabbed
 *
 * Started by init (/system/etc/init/revdesk-inputd.rc) as system:input, or by install-inputd.sh as
 * root, in which case it drops to system:input itself once its socket is bound.
 */
#include "inputd_core.h"

#include <android/log.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define TAG "RevDeskInputd"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)

#define SOCKET_NAME "revdesk-input"
#define APP_DATA_DIR "/data/data/com.revdesk.client"
#define INPUT_DIR "/dev/input"
#define MAX_DEVICES 16
#define AID_SYSTEM 1000
#define AID_INPUT 1004
#define AID_SHELL 2000

#define KIND_MOUSE 1
#define KIND_KEYBOARD 2

#define BITS_PER_LONG (sizeof(unsigned long) * 8)
#define NLONGS(n) (((n) + BITS_PER_LONG - 1) / BITS_PER_LONG)
#define TEST_BIT(bit, arr) (((arr)[(bit) / BITS_PER_LONG] >> ((bit) % BITS_PER_LONG)) & 1UL)

typedef struct {
    int fd;
    char path[64];
    char name[96];
    int kind;
    int grabbed;
    tm_mouse state;
} device;

static device devices[MAX_DEVICES];
static int device_count;
static int client_fd = -1;
static int want_grab;
static int allow_shell;
static char client_buf[256];
static size_t client_len;

static unsigned long lines_sent;

static void send_line(const char *line, size_t len) {
    if (client_fd < 0 || len == 0) return;
    if (lines_sent++ % 500 == 0) LOGI("forwarded %lu line(s), last: %.*s", lines_sent, (int) len - 1, line);
    /* Non-blocking: if the app falls behind, a motion line is dropped rather than queued. */
    if (send(client_fd, line, len, MSG_NOSIGNAL | MSG_DONTWAIT) < 0 && errno != EAGAIN) {
        LOGW("send: %s", strerror(errno));
    }
}

static void send_device_list(void) {
    char line[160];
    int i, n = snprintf(line, sizeof line, "DEVS %d\n", device_count);
    send_line(line, (size_t) n);
    for (i = 0; i < device_count; i++) {
        const char *kind = devices[i].kind == (KIND_MOUSE | KIND_KEYBOARD) ? "both"
                : devices[i].kind == KIND_MOUSE ? "mouse" : "keyboard";
        n = snprintf(line, sizeof line, "DEV %s %d %s\n", kind, devices[i].grabbed, devices[i].name);
        if (n > 0) send_line(line, (size_t) (n < (int) sizeof line ? n : (int) sizeof line - 1));
    }
}

static void set_grab(device *d, int on) {
    if (d->grabbed == on) return;
    if (ioctl(d->fd, EVIOCGRAB, on ? 1 : 0) == 0) {
        d->grabbed = on;
        tm_mouse_init(&d->state);
        lines_sent = 0;
        LOGI("%s %s", on ? "grab" : "release", d->name);
    } else {
        LOGW("EVIOCGRAB %d %s: %s", on, d->name, strerror(errno));
    }
}

static void apply_grab(void) {
    int i, on = want_grab && client_fd >= 0;
    for (i = 0; i < device_count; i++) set_grab(&devices[i], on);
}

static int is_open(const char *path) {
    int i;
    for (i = 0; i < device_count; i++) {
        if (strcmp(devices[i].path, path) == 0) return 1;
    }
    return 0;
}

/* Keeps the device if it is an external (Bluetooth / USB) mouse or keyboard. */
static int try_open(const char *path) {
    struct input_id id;
    unsigned long rel[NLONGS(REL_CNT)];
    unsigned long key[NLONGS(KEY_CNT)];
    device *d;
    int kind = 0;
    int fd;

    if (device_count >= MAX_DEVICES || is_open(path)) return 0;
    fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    if (ioctl(fd, EVIOCGID, &id) < 0 || (id.bustype != BUS_BLUETOOTH && id.bustype != BUS_USB)) {
        close(fd);
        return 0;
    }
    memset(rel, 0, sizeof rel);
    memset(key, 0, sizeof key);
    ioctl(fd, EVIOCGBIT(EV_REL, sizeof rel), rel);
    ioctl(fd, EVIOCGBIT(EV_KEY, sizeof key), key);
    if (TEST_BIT(REL_X, rel) && TEST_BIT(REL_Y, rel) && TEST_BIT(BTN_LEFT, key)) kind |= KIND_MOUSE;
    if (TEST_BIT(KEY_A, key) && TEST_BIT(KEY_SPACE, key)) kind |= KIND_KEYBOARD;
    if (!kind) {
        close(fd);
        return 0;
    }
    d = &devices[device_count++];
    memset(d, 0, sizeof *d);
    d->fd = fd;
    d->kind = kind;
    snprintf(d->path, sizeof d->path, "%s", path);
    if (ioctl(fd, EVIOCGNAME(sizeof d->name - 1), d->name) < 0) snprintf(d->name, sizeof d->name, "%s", path);
    tm_mouse_init(&d->state);
    LOGI("found %s (%s, %s)", d->name, path, kind == KIND_MOUSE ? "mouse" : kind == KIND_KEYBOARD ? "keyboard" : "both");
    if (want_grab && client_fd >= 0) set_grab(d, 1);
    return 1;
}

static void drop_device(int i) {
    LOGI("gone %s", devices[i].name);
    close(devices[i].fd);
    devices[i] = devices[--device_count];
}

static int scan(void) {
    DIR *dir = opendir(INPUT_DIR);
    struct dirent *e;
    char path[64];
    int added = 0;
    if (!dir) return 0;
    while ((e = readdir(dir)) != NULL) {
        if (strncmp(e->d_name, "event", 5) != 0) continue;
        snprintf(path, sizeof path, INPUT_DIR "/%s", e->d_name);
        added += try_open(path);
    }
    closedir(dir);
    return added;
}

static void close_client(void) {
    if (client_fd < 0) return;
    close(client_fd);
    client_fd = -1;
    client_len = 0;
    want_grab = 0;
    apply_grab();
    LOGI("app left: devices released");
}

static uid_t app_uid(void) {
    struct stat st;
    return stat(APP_DATA_DIR, &st) == 0 ? st.st_uid : (uid_t) -1;
}

static void accept_client(int listen_fd) {
    struct ucred cred;
    socklen_t len = sizeof cred;
    int fd = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
    if (fd < 0) return;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) < 0
            || !(cred.uid == app_uid() || (allow_shell && (cred.uid == AID_SHELL || cred.uid == 0)))) {
        LOGW("refused uid %d", (int) cred.uid);
        close(fd);
        return;
    }
    close_client();  /* one app at a time: the newest wins */
    client_fd = fd;
    LOGI("app connected (uid %d)", (int) cred.uid);
    send_device_list();
}

static void handle_command(const char *line) {
    if (strcmp(line, "GRAB 1") == 0) {
        want_grab = 1;
        apply_grab();
        send_device_list();
    } else if (strcmp(line, "GRAB 0") == 0) {
        want_grab = 0;
        apply_grab();
        send_device_list();
    } else if (strcmp(line, "LIST") == 0) {
        send_device_list();
    }
}

static void read_client(void) {
    ssize_t n = recv(client_fd, client_buf + client_len, sizeof client_buf - 1 - client_len, 0);
    char *start, *nl;
    if (n <= 0) {
        close_client();
        return;
    }
    client_len += (size_t) n;
    client_buf[client_len] = 0;
    start = client_buf;
    while ((nl = strchr(start, '\n')) != NULL) {
        *nl = 0;
        handle_command(start);
        start = nl + 1;
    }
    client_len = strlen(start);
    memmove(client_buf, start, client_len + 1);
    if (client_len >= sizeof client_buf - 1) client_len = 0;  /* garbage without newlines */
}

/* Returns 0 when the device vanished. */
static int read_device(device *d) {
    struct input_event ev[32];
    char line[64];
    ssize_t n;
    size_t i, len;
    while ((n = read(d->fd, ev, sizeof ev)) > 0) {
        for (i = 0; i < (size_t) n / sizeof ev[0]; i++) {
            len = tm_feed(&d->state, ev[i].type, ev[i].code, ev[i].value, line, sizeof line);
            if (d->grabbed) send_line(line, len);
        }
    }
    return !(n < 0 && errno == ENODEV);
}

static int bind_socket(void) {
    struct sockaddr_un addr;
    socklen_t len;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path + 1, SOCKET_NAME, strlen(SOCKET_NAME));  /* abstract namespace */
    len = (socklen_t) (offsetof(struct sockaddr_un, sun_path) + 1 + strlen(SOCKET_NAME));
    if (bind(fd, (struct sockaddr *) &addr, len) < 0 || listen(fd, 2) < 0) {
        LOGW("bind @%s: %s", SOCKET_NAME, strerror(errno));
        close(fd);
        return -1;
    }
    return fd;
}

static void drop_privileges(void) {
    gid_t groups[] = {AID_INPUT};
    if (getuid() != 0) return;
    if (setgroups(1, groups) < 0 || setgid(AID_SYSTEM) < 0 || setuid(AID_SYSTEM) < 0) {
        LOGW("cannot drop root: %s", strerror(errno));
        exit(1);
    }
}

int main(int argc, char **argv) {
    struct pollfd fds[3 + MAX_DEVICES];
    int listen_fd, inotify_fd, i, nfds;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--allow-shell") == 0) allow_shell = 1;
    }
    signal(SIGPIPE, SIG_IGN);
    listen_fd = bind_socket();
    if (listen_fd < 0) return 1;  /* another copy already runs */
    drop_privileges();
    inotify_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (inotify_fd >= 0) inotify_add_watch(inotify_fd, INPUT_DIR, IN_CREATE | IN_ATTRIB | IN_DELETE);
    scan();
    LOGI("ready: %d device(s)", device_count);

    for (;;) {
        fds[0].fd = listen_fd;
        fds[0].events = POLLIN;
        fds[1].fd = inotify_fd;
        fds[1].events = POLLIN;
        fds[2].fd = client_fd;
        fds[2].events = POLLIN;
        for (i = 0; i < device_count; i++) {
            fds[3 + i].fd = devices[i].fd;
            fds[3 + i].events = POLLIN;
        }
        nfds = 3 + device_count;
        if (poll(fds, (nfds_t) nfds, -1) < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        if (fds[0].revents & POLLIN) accept_client(listen_fd);
        if (fds[1].revents & POLLIN) {
            char buf[1024];
            while (read(inotify_fd, buf, sizeof buf) > 0) {}
            /* Removed nodes show up as ENODEV on read; new ones may need ueventd's chown first. */
            if (scan()) send_device_list();
        }
        if (fds[2].fd >= 0 && fds[2].fd == client_fd && (fds[2].revents & (POLLIN | POLLHUP | POLLERR))) read_client();
        for (i = device_count - 1; i >= 0; i--) {
            if (!(fds[3 + i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            if (fds[3 + i].fd != devices[i].fd) continue;
            if (!read_device(&devices[i]) || (fds[3 + i].revents & (POLLHUP | POLLERR))) {
                drop_device(i);
                send_device_list();
            }
        }
    }
}
