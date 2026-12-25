#include "inputd_core.h"

#include <stdio.h>

void tm_mouse_init(tm_mouse *m) {
    m->dx = m->dy = m->wheel_v = m->wheel_h = 0;
    m->buttons = m->reported_buttons = 0;
    m->dirty = 0;
}

unsigned tm_button_bit(int code) {
    switch (code) {
        case TM_BTN_LEFT: return 1;
        case TM_BTN_RIGHT: return 2;
        case TM_BTN_MIDDLE: return 4;
        case TM_BTN_SIDE:
        case TM_BTN_BACK: return 8;
        case TM_BTN_EXTRA:
        case TM_BTN_FORWARD: return 16;
        default: return 0;
    }
}

static int clamp16(int v) {
    return v > 32767 ? 32767 : v < -32768 ? -32768 : v;
}

static int clamp8(int v) {
    return v > 127 ? 127 : v < -128 ? -128 : v;
}

size_t tm_feed(tm_mouse *m, int type, int code, int value, char *out, size_t out_size) {
    int n;
    if (type == TM_EV_REL) {
        switch (code) {
            case TM_REL_X: m->dx += value; break;
            case TM_REL_Y: m->dy += value; break;
            case TM_REL_WHEEL: m->wheel_v += value; break;
            case TM_REL_HWHEEL: m->wheel_h += value; break;
            default: return 0;
        }
        m->dirty = 1;
        return 0;
    }
    if (type == TM_EV_KEY) {
        unsigned bit = tm_button_bit(code);
        if (bit) {
            if (value) m->buttons |= bit;
            else m->buttons &= ~bit;
            m->dirty = 1;
            return 0;
        }
        if (code <= 0 || code > TM_KEY_MAX_KEYBOARD || value < 0 || value > 2) return 0;
        n = snprintf(out, out_size, "K %d %d\n", code, value);
        return n > 0 && (size_t) n < out_size ? (size_t) n : 0;
    }
    if (type == TM_EV_SYN && code == TM_SYN_REPORT && m->dirty) {
        if (m->dx == 0 && m->dy == 0 && m->wheel_v == 0 && m->wheel_h == 0
                && m->buttons == m->reported_buttons) {
            m->dirty = 0;
            return 0;
        }
        n = snprintf(out, out_size, "M %d %d %u %d %d\n", clamp16(m->dx), clamp16(m->dy), m->buttons,
                     clamp8(m->wheel_v), clamp8(m->wheel_h));
        m->reported_buttons = m->buttons;
        m->dx = m->dy = m->wheel_v = m->wheel_h = 0;
        m->dirty = 0;
        return n > 0 && (size_t) n < out_size ? (size_t) n : 0;
    }
    return 0;
}
