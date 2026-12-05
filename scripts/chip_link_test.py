"""
Talk to the ESP32 program over its serial link (emulator over TCP, or a real board over USB) and check that the
chip gives the same answers as the PC computing the same int8 models with chip-exact math (TFLITE_REF=1).

Two-step builds: the chip detects on the small picture, then asks for a close-up of every spot ("CROP ..."); this
program cuts it from the full picture exactly like the firmware would (two_step.resize_chip) and sends it back.

  1. build + start the emulated chip with its serial port on TCP:
       python scripts/make_firmware_assets.py runs/fomo/<detector> --cls runs/cls/<classifier>
       powershell -ExecutionPolicy Bypass -File scripts/esp32_virtual_run.ps1 -Tcp 5556      (add -Psram / -Target)
  2. python scripts/chip_link_test.py --detector runs/fomo/<detector> --classifier runs/cls/<classifier> --n 20
     (real board: --serial COM5)
"""
import argparse
import os
import socket
import sys
import time
from pathlib import Path

os.environ.setdefault("TFLITE_REF", "1")     # PC side = chip-exact int8 maths
import cv2  # noqa: E402
import numpy as np  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402
import two_step as ts  # noqa: E402


class Link:
    def __init__(self, port=None, serial_port=None):
        if serial_port:
            import serial
            self.s = serial.Serial()
            self.s.port, self.s.baudrate, self.s.timeout = serial_port, 921600, 30
            self.s.dtr = self.s.rts = False
            self.s.open()
            # take what has arrived (at least 1 byte): read(4096) would wait the full timeout for 4096 bytes
            self.read = lambda n: self.s.read(min(n, max(1, self.s.in_waiting)))
            self.write = self.s.write
            # restart the board and skip everything until its bootloader's first line: the USB chip can still
            # hold an old "READY" from the last session, and a picture sent while the board restarts is lost
            self.s.rts = True
            time.sleep(0.1)
            self.s.reset_input_buffer()
            self.s.rts = False
            t, boot, mark = time.time(), b"", b"2nd stage bootloader"
            while mark not in boot and time.time() - t < 10:
                boot += self.s.read(max(1, self.s.in_waiting))
            self.buf = boot[boot.find(mark):] if mark in boot else boot
            return
        else:
            for _ in range(60):
                try:
                    self.s = socket.create_connection(("127.0.0.1", port), timeout=120)
                    break
                except OSError:
                    time.sleep(2)
            self.read, self.write = self.s.recv, self.s.sendall
        self.buf = b""

    def line(self):
        while b"\n" not in self.buf:
            chunk = self.read(4096)
            if not chunk:
                raise ConnectionError("chip closed the link")
            self.buf += chunk
        ln, self.buf = self.buf.split(b"\n", 1)
        return ln.decode(errors="ignore").strip()

    def wait_for(self, prefix):
        while True:
            ln = self.line()
            if ln.startswith(prefix):
                return ln
            if ln.startswith("ERR"):
                raise RuntimeError("chip says: " + ln)


def run_picture(link, full, size, csize, namer=None):
    """Send one picture; serve the chip's close-up requests. namer(crop) -> (class, p_sand) lets the PC name
    the close-ups itself (laptop helper) instead of sending them to the chip."""
    small = cv2.resize(full, (size, size), interpolation=cv2.INTER_AREA)
    link.write(b"IMG!" + small.astype(np.uint8).tobytes())
    hdr = link.wait_for("DET").split()
    n, us = int(hdr[1]), int(hdr[2])
    dets = []
    for _ in range(n):
        c, x, y, cells, s = link.line().split()
        dets.append([int(c), float(x), float(y), int(cells), float(s), None])
    W = full.shape[1]
    while True:
        ln = link.line()
        if ln.startswith("CROP"):
            _, i, cx, cy, sd = ln.split()
            x0, y0, side = ts.crop_box(full, float(cx) * W, float(cy) * W, float(sd) * W)
            crop = ts.resize_chip(full[y0:y0 + side, x0:x0 + side], csize)
            link.write(b"CRP!" + crop.tobytes())
        elif ln.startswith("NAME"):
            _, i, c, ps = ln.split()
            dets[int(i)][5] = int(c)
        elif ln.startswith("DONE"):
            return dets, us, int(ln.split()[1])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--detector", required=True)
    ap.add_argument("--classifier", required=True)
    ap.add_argument("--port", type=int, default=5556)
    ap.add_argument("--serial", default=None)
    ap.add_argument("--n", type=int, default=20, help="how many test pictures (those with litter first)")
    args = ap.parse_args()
    import json
    import torch
    ck = torch.load(ROOT / args.detector / "best.pt", map_location="cpu", weights_only=False)
    cck = torch.load(ROOT / args.classifier / "best.pt", map_location="cpu", weights_only=False)
    st = dict(threshold=ck["thresholds"]["full"], crop_factor=1.0, bg_reject=0.4, mode="classifier")
    for row in json.loads((ROOT / "runs/benchmark/two_step.json").read_text(encoding="utf-8")):
        if row["detector"] == Path(args.detector).name and row["classifier"] == Path(args.classifier).name:
            st = row["settings"]
    ts.CHIP_CROP = True
    pipe = ts.Pipeline(args.detector, args.classifier)
    link = Link(args.port, args.serial)
    print("chip:", link.wait_for("READY"))
    files = sorted((fomo.DATA / "test" / "images").iterdir())[: args.n]
    same_spots = same_names = total = 0
    t_chip = []
    for p in files:
        full = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        dets, us_det, us_all = run_picture(link, full, ck["size"], cck["size"])
        t_chip.append(us_all / 1000)
        chip = sorted((round(d[1], 1), round(d[2], 1), d[5]) for d in dets if d[5] is not None and d[5] >= 0)
        prob = pipe.det_prob(full)
        cell = 640 / prob.shape[1]
        pc = sorted((round(x / cell, 1), round(y / cell, 1), c)
                    for c, x, y in pipe.predict(p.stem, full, prob, st["threshold"], st["crop_factor"],
                                                st["bg_reject"], st["mode"]))
        total += 1
        same_spots += [(a, b) for a, b, _ in chip] == [(a, b) for a, b, _ in pc]
        same_names += chip == pc
        if chip != pc:
            print(f"  {p.name}: chip {chip} | PC {pc}")
    print(f"{total} pictures: same spots on {same_spots}, same spots AND names on {same_names} "
          f"(chip time {'on the real board' if args.serial else 'in emulator, not real speed'}: "
          f"{np.mean(t_chip):.0f} ms per picture)")


if __name__ == "__main__":
    main()
