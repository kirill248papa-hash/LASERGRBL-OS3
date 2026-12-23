#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""LASERGRBL OS: конвертер PNG -> G-code (растровая гравировка для GRBL).

Использование:
    png2gcode.py картинка.png результат.gcode [размер_мм] [мощность] [скорость]
"""
import sys
from PIL import Image

THRESHOLD = 128   # всё темнее — гравируем
DEFAULT_SIZE_MM = 100.0
DEFAULT_POWER   = 1000   # S-значение для GRBL (M4 S...)
DEFAULT_SPEED   = 1000   # мм/мин


def png_to_gcode(src, dst, size_mm=DEFAULT_SIZE_MM, power=DEFAULT_POWER, speed=DEFAULT_SPEED):
    img = Image.open(src).convert("L")
    img.thumbnail((512, 512))
    w, h = img.size
    if w == 0 or h == 0:
        raise ValueError("пустое изображение")
    scale = size_mm / max(w, h)

    lines = [
        "; LASERGRBL OS auto-generated G-code",
        "; source: %s" % src,
        "G21 ; mm",
        "G90 ; absolute",
        "M4 S%d ; laser mode, power %d" % (power, power),
    ]

    for y in range(h):
        yy = y * scale
        runs, run = [], None
        for x in range(w + 1):
            dark = (x < w) and (img.getpixel((x, y)) < THRESHOLD)
            if dark and run is None:
                run = x
            elif (not dark) and (run is not None):
                runs.append((run, x))
                run = None
        # зигзаг: нечётные строки проходим справа налево
        if y % 2:
            runs = [((w - b), (w - a)) for (a, b) in reversed(runs)]
        for a, b in runs:
            lines.append("G0 X%.2f Y%.2f" % (a * scale, yy))
            lines.append("G1 X%.2f Y%.2f F%d" % (b * scale, yy, speed))

    lines += ["M5 ; laser off", "G0 X0 Y0", ""]
    with open(dst, "w") as f:
        f.write("\n".join(lines))
    return len(lines)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(1)
    src, dst = sys.argv[1], sys.argv[2]
    size_mm = float(sys.argv[3]) if len(sys.argv) > 3 else DEFAULT_SIZE_MM
    power   = int(sys.argv[4])   if len(sys.argv) > 4 else DEFAULT_POWER
    speed   = int(sys.argv[5])   if len(sys.argv) > 5 else DEFAULT_SPEED
    n = png_to_gcode(src, dst, size_mm, power, speed)
    print("OK: %s (%d строк G-code)" % (dst, n))


if __name__ == "__main__":
    main()
