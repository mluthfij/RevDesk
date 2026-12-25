/* Mac-side test of the pure core: cc -I.. inputd_core_test.c ../inputd_core.c && ./a.out */
#include "../inputd_core.h"

#include <stdio.h>
#include <string.h>

static int failures, passed;

static void expect(const char *got, const char *want, const char *what) {
    if (strcmp(got, want) == 0) {
        passed++;
    } else {
        failures++;
        printf("FAIL %s: got \"%s\" want \"%s\"\n", what, got, want);
    }
}

static const char *feed(tm_mouse *m, int type, int code, int value) {
    static char line[64];
    line[0] = 0;
    tm_feed(m, type, code, value, line, sizeof line);
    return line;
}

int main(void) {
    tm_mouse m;
    tm_mouse_init(&m);
    expect(feed(&m, TM_EV_REL, TM_REL_X, 3), "", "motion waits for SYN");
    expect(feed(&m, TM_EV_REL, TM_REL_Y, -2), "", "motion waits for SYN");
    expect(feed(&m, TM_EV_REL, TM_REL_X, 1), "", "motion adds up");
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "M 4 -2 0 0 0\n", "one line per report");
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "", "empty report sends nothing");
    feed(&m, TM_EV_KEY, TM_BTN_LEFT, 1);
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "M 0 0 1 0 0\n", "left press");
    feed(&m, TM_EV_KEY, TM_BTN_RIGHT, 1);
    feed(&m, TM_EV_REL, TM_REL_WHEEL, -1);
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "M 0 0 3 -1 0\n", "right too, wheel toward user");
    feed(&m, TM_EV_KEY, TM_BTN_LEFT, 0);
    feed(&m, TM_EV_KEY, TM_BTN_RIGHT, 0);
    feed(&m, TM_EV_KEY, TM_BTN_SIDE, 1);
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "M 0 0 8 0 0\n", "side button is Back");
    feed(&m, TM_EV_REL, TM_REL_X, 100000);
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "M 32767 0 8 0 0\n", "clamped to int16");
    feed(&m, TM_EV_REL, 0x0b /* REL_WHEEL_HI_RES */, 120);
    expect(feed(&m, TM_EV_SYN, TM_SYN_REPORT, 0), "", "unknown axes ignored");
    expect(feed(&m, TM_EV_KEY, 30 /* KEY_A */, 1), "K 30 1\n", "key down at once");
    expect(feed(&m, TM_EV_KEY, 30, 2), "K 30 2\n", "auto-repeat");
    expect(feed(&m, TM_EV_KEY, 125 /* KEY_LEFTMETA */, 0), "K 125 0\n", "meta up");
    expect(feed(&m, TM_EV_KEY, 0x14a /* BTN_TOUCH */, 1), "", "other buttons ignored");
    expect(feed(&m, TM_EV_KEY, 0x100, 1), "", "joystick buttons ignored");
    if (failures) printf("FAILED: %d of %d\n", failures, passed + failures);
    else printf("OK: %d inputd core tests passed\n", passed);
    return failures ? 1 : 0;
}
