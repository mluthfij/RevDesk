#!/usr/bin/env python3
"""Renders the launcher icon (monitor + Wi-Fi waves) to res/mipmap-*/ic_launcher.png.

Standard library only: shapes are rasterised with 4x4 supersampling and written as RGBA PNGs.
Android 7 launchers expect bitmap icons (vector app icons log "Unable to create badged icon").
"""
import math
import pathlib
import struct
import zlib

SIZES = {"mdpi": 48, "hdpi": 72, "xhdpi": 96, "xxhdpi": 144, "xxxhdpi": 192}
SAMPLES = 4

BACKGROUND = (0x0D, 0x47, 0xA1)
FRAME = (0xE3, 0xF2, 0xFD)
SCREEN = (0x19, 0x76, 0xD2)
WAVES = (0xFF, 0xFF, 0xFF)


def rounded_rect(x, y, x0, y0, x1, y1, r):
    if not (x0 <= x <= x1 and y0 <= y <= y1):
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def wave(x, y, r_in, r_out, cx=24.0, cy=27.0):
    dx, dy = x - cx, cy - y
    dist = math.hypot(dx, dy)
    return r_in <= dist <= r_out and dy > 0 and abs(dx) <= dy  # within 45 degrees of straight up


def colour_at(x, y):
    """Colour of the 48x48 design at (x, y), or None for transparent."""
    if not rounded_rect(x, y, 2, 2, 46, 46, 6):
        return None
    if wave(x, y, 4.4, 6.4) or wave(x, y, 8.4, 10.4) or math.hypot(x - 24, y - 26.4) <= 1.8:
        return WAVES
    if 10 <= x <= 38 and 14 <= y <= 30:
        return SCREEN
    if rounded_rect(x, y, 7, 11, 41, 33, 2):
        return FRAME
    if (20 <= x <= 28 and 33 <= y <= 36.5) or (16 <= x <= 32 and 36 <= y <= 39):
        return FRAME
    return BACKGROUND


def render(size):
    rows = []
    scale = 48.0 / size
    for py in range(size):
        row = bytearray([0])  # PNG filter: none
        for px in range(size):
            r = g = b = a = 0
            for sy in range(SAMPLES):
                for sx in range(SAMPLES):
                    colour = colour_at((px + (sx + 0.5) / SAMPLES) * scale, (py + (sy + 0.5) / SAMPLES) * scale)
                    if colour:
                        r, g, b, a = r + colour[0], g + colour[1], b + colour[2], a + 1
            n = SAMPLES * SAMPLES
            row += bytes((r // a, g // a, b // a, 255 * a // n)) if a else bytes(4)
        rows.append(bytes(row))
    return png(size, size, b"".join(rows))


def png(width, height, raw):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")


if __name__ == "__main__":
    res = pathlib.Path(__file__).resolve().parent.parent / "res"
    for density, size in SIZES.items():
        out = res / f"mipmap-{density}" / "ic_launcher.png"
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(render(size))
        print(f"{out.relative_to(res.parent)}  {size}x{size}")
