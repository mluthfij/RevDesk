#!/usr/bin/env python3
"""Renders a matching macOS AppIcon.iconset (monitor + Wi-Fi waves, stdlib only)."""
import math
import pathlib
import struct
import sys
import zlib

SAMPLES = 2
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
    return r_in <= dist <= r_out and dy > 0 and abs(dx) <= dy


def colour_at(x, y):
    if not rounded_rect(x, y, 4, 4, 44, 44, 9):
        return None
    if wave(x, y, 4.4, 6.4) or wave(x, y, 8.4, 10.4) or math.hypot(x - 24, y - 26.4) <= 1.8:
        return WAVES
    if 11 <= x <= 37 and 14.5 <= y <= 29.5:
        return SCREEN
    if rounded_rect(x, y, 8, 11.5, 40, 32.5, 2):
        return FRAME
    if (20.5 <= x <= 27.5 and 32.5 <= y <= 36) or (16.5 <= x <= 31.5 and 35.5 <= y <= 38.5):
        return FRAME
    return BACKGROUND


def render(size):
    rows = []
    scale = 48.0 / size
    samples = 1 if size >= 512 else SAMPLES
    for py in range(size):
        row = bytearray([0])
        for px in range(size):
            r = g = b = a = 0
            for sy in range(samples):
                for sx in range(samples):
                    c = colour_at((px + (sx + 0.5) / samples) * scale, (py + (sy + 0.5) / samples) * scale)
                    if c:
                        r += c[0]
                        g += c[1]
                        b += c[2]
                        a += 1
            n = samples * samples
            row += bytes((r // a, g // a, b // a, 255 * a // n)) if a else bytes(4)
        rows.append(bytes(row))
    return png(size, size, b"".join(rows))


def png(width, height, raw):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")


if __name__ == "__main__":
    out_dir = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("build/AppIcon.iconset")
    out_dir.mkdir(parents=True, exist_ok=True)
    specs = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
    ]
    for name, size in specs:
        (out_dir / name).write_bytes(render(size))
    print(f"iconset ready: {out_dir}")
