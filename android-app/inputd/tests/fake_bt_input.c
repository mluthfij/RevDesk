/*
 * Test tool: creates a fake *Bluetooth* mouse + keyboard through /dev/uinput (needs root) and
 * plays a fixed script, so revdesk-inputd and the whole "* Full Mac control" path can be checked
 * without a human moving a real mouse. Run by android-app/tools/fake-bt-input.sh.
 *
 * Script: move right 200 counts in 20 reports, left click, right click, middle click, Back,
 * wheel away 2 notches and toward 1, tilt right 1, then ⌘C (Meta + C) and Ctrl+Shift+Left.
 */
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int fd;

static void emit(int type, int code, int value) {
    struct input_event ev;
    memset(&ev, 0, sizeof ev);
    ev.type = (unsigned short) type;
    ev.code = (unsigned short) code;
    ev.value = value;
    if (write(fd, &ev, sizeof ev) != (ssize_t) sizeof ev) perror("write");
}

static void syn(void) {
    emit(EV_SYN, SYN_REPORT, 0);
    usleep(12000);
}

static void click(int button) {
    emit(EV_KEY, button, 1);
    syn();
    usleep(60000);
    emit(EV_KEY, button, 0);
    syn();
    usleep(150000);
}

static void key(int code, int value) {
    emit(EV_KEY, code, value);
    syn();
    usleep(30000);
}

int main(void) {
    struct uinput_user_dev dev;
    int i;
    int keys[] = {KEY_A, KEY_C, KEY_SPACE, KEY_LEFTMETA, KEY_LEFTCTRL, KEY_LEFTSHIFT, KEY_LEFT};
    int buttons[] = {BTN_LEFT, BTN_RIGHT, BTN_MIDDLE, BTN_SIDE, BTN_EXTRA};

    fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) {
        perror("/dev/uinput");
        return 1;
    }
    ioctl(fd, UI_SET_EVBIT, EV_KEY);
    ioctl(fd, UI_SET_EVBIT, EV_REL);
    ioctl(fd, UI_SET_EVBIT, EV_SYN);
    ioctl(fd, UI_SET_RELBIT, REL_X);
    ioctl(fd, UI_SET_RELBIT, REL_Y);
    ioctl(fd, UI_SET_RELBIT, REL_WHEEL);
    ioctl(fd, UI_SET_RELBIT, REL_HWHEEL);
    for (i = 0; i < (int) (sizeof buttons / sizeof buttons[0]); i++) ioctl(fd, UI_SET_KEYBIT, buttons[i]);
    for (i = 0; i < (int) (sizeof keys / sizeof keys[0]); i++) ioctl(fd, UI_SET_KEYBIT, keys[i]);
    memset(&dev, 0, sizeof dev);
    snprintf(dev.name, UINPUT_MAX_NAME_SIZE, "RevDesk fake BT input");
    dev.id.bustype = BUS_BLUETOOTH;
    dev.id.vendor = 0x7ab0;
    dev.id.product = 0x0001;
    if (write(fd, &dev, sizeof dev) != (ssize_t) sizeof dev || ioctl(fd, UI_DEV_CREATE) < 0) {
        perror("uinput create");
        return 1;
    }
    printf("fake device created; waiting for revdesk-inputd to grab it\n");
    fflush(stdout);
    sleep(3);

    printf("move right 200\n");
    for (i = 0; i < 20; i++) {
        emit(EV_REL, REL_X, 10);
        syn();
    }
    usleep(300000);
    printf("clicks: left, right, middle, back\n");
    click(BTN_LEFT);
    click(BTN_RIGHT);
    click(BTN_MIDDLE);
    click(BTN_SIDE);
    printf("wheel away 2, toward 1, tilt right 1\n");
    emit(EV_REL, REL_WHEEL, 2);
    syn();
    usleep(150000);
    emit(EV_REL, REL_WHEEL, -1);
    syn();
    usleep(150000);
    emit(EV_REL, REL_HWHEEL, 1);
    syn();
    usleep(300000);
    printf("Meta+C\n");
    key(KEY_LEFTMETA, 1);
    key(KEY_C, 1);
    key(KEY_C, 0);
    key(KEY_LEFTMETA, 0);
    usleep(200000);
    printf("Ctrl+Shift+Left\n");
    key(KEY_LEFTCTRL, 1);
    key(KEY_LEFTSHIFT, 1);
    key(KEY_LEFT, 1);
    key(KEY_LEFT, 0);
    key(KEY_LEFTSHIFT, 0);
    key(KEY_LEFTCTRL, 0);
    sleep(1);
    ioctl(fd, UI_DEV_DESTROY);
    close(fd);
    printf("done\n");
    return 0;
}
