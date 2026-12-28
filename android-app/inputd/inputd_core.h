/*
 * Pure part of revdesk-inputd: turns Linux input events of one mouse or keyboard into the text
 * lines the RevDesk app reads. No system calls, so tests/inputd_core_test.c runs it on the Mac.
 *
 * Lines (one per SYN_REPORT for a mouse, one per key for a keyboard):
 *   M <dx> <dy> <buttons> <wheelV> <wheelH>   buttons: 1 left, 2 right, 4 middle, 8 back, 16 forward
 *   K <linux key code> <0 up | 1 down | 2 repeat>
 */
#ifndef REVDESK_INPUTD_CORE_H
#define REVDESK_INPUTD_CORE_H

#include <stddef.h>
#include <stdint.h>

/* linux/input-event-codes.h values (fixed ABI), spelled out for the Mac-side test build. */
#define TM_EV_SYN 0x00
#define TM_EV_KEY 0x01
#define TM_EV_REL 0x02
#define TM_SYN_REPORT 0
#define TM_REL_X 0x00
#define TM_REL_Y 0x01
#define TM_REL_HWHEEL 0x06
#define TM_REL_WHEEL 0x08
#define TM_BTN_LEFT 0x110
#define TM_BTN_RIGHT 0x111
#define TM_BTN_MIDDLE 0x112
#define TM_BTN_SIDE 0x113
#define TM_BTN_EXTRA 0x114
#define TM_BTN_BACK 0x116
#define TM_BTN_FORWARD 0x115
#define TM_KEY_MAX_KEYBOARD 0xff

typedef struct {
    int dx, dy, wheel_v, wheel_h;
    unsigned buttons;
    unsigned reported_buttons;
    int dirty;
} tm_mouse;

void tm_mouse_init(tm_mouse *m);

/*
 * Feeds one event. Writes at most one line into out (NUL-terminated) and returns its length, or
 * 0 when nothing is to be sent yet. Mouse motion and buttons wait for SYN_REPORT; keyboard keys
 * (codes below 0x100) are sent at once.
 */
size_t tm_feed(tm_mouse *m, int type, int code, int value, char *out, size_t out_size);

/* Button bit for a BTN_* code, 0 if it is not a mouse button RevDesk forwards. */
unsigned tm_button_bit(int code);

#endif
