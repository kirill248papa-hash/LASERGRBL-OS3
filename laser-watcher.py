#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""LASERGRBL OS watcher: следит за /home/laser/LaserJobs.

Новый PNG/JPG -> конвертирует в G-code -> отправляет в плату GRBL
(Arduino через /dev/ttyUSB* или /dev/ttyACM*). Обработанный файл
переносит в LaserJobs/done, G-code остаётся в LaserJobs/gcode.
"""
import glob
import os
import subprocess
import sys
import time

JOBS = "/home/laser/LaserJobs"
DONE = os.path.join(JOBS, "done")
GCODE_DIR = os.path.join(JOBS, "gcode")
BAUD = 115200

try:
    import serial
except ImportError:
    serial = None


def find_port():
    for pat in ("/dev/ttyUSB*", "/dev/ttyACM*"):
        found = sorted(glob.glob(pat))
        if found:
            return found[0]
    return None


def send_gcode(port, path):
    ser = serial.Serial(port, BAUD, timeout=2)
    time.sleep(2.5)          # GRBL перезагружается при открытии порта
    ser.write(b"\n\n")       # будим строку разбора
    ser.flush()
    time.sleep(0.5)
    ser.reset_input_buffer()
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith((";", "(")):
                continue
            ser.write((line + "\n").encode())
            deadline = time.time() + 30
            while time.time() < deadline:
                resp = ser.readline().decode(errors="ignore").strip()
                if resp.startswith("ok"):
                    break
                if resp.lower().startswith("error"):
                    print("[GRBL] %s на строке: %s" % (resp, line))
                    ser.close()
                    raise RuntimeError("GRBL ответил ошибкой")
            else:
                ser.close()
                raise RuntimeError("GRBL не ответил ok (таймаут)")
    ser.write(b"\n")
    ser.close()


def process(png):
    base = os.path.splitext(os.path.basename(png))[0]
    gcode = os.path.join(GCODE_DIR, base + ".gcode")
    print("[watcher] обработка:", png, flush=True)
    subprocess.run(
        [sys.executable, "/usr/local/bin/png2gcode.py", png, gcode],
        check=True,
    )
    port = find_port()
    if not port:
        print("[watcher] плата не найдена (ttyUSB/ttyACM), повторю позже", flush=True)
        return False
    print("[watcher] плата:", port, flush=True)
    send_gcode(port, gcode)
    os.replace(png, os.path.join(DONE, os.path.basename(png)))
    print("[watcher] готово:", base, flush=True)
    return True


def main():
    os.makedirs(DONE, exist_ok=True)
    os.makedirs(GCODE_DIR, exist_ok=True)
    print("[watcher] запущен, слежу за", JOBS, flush=True)
    while True:
        queue = sorted(glob.glob(os.path.join(JOBS, "*.png"))) + \
                sorted(glob.glob(os.path.join(JOBS, "*.jpg")))
        for png in queue:
            try:
                process(png)
            except Exception as e:
                print("[watcher] ошибка:", e, flush=True)
        time.sleep(3)


if __name__ == "__main__":
    main()
