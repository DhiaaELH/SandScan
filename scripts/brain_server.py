"""
"Brain server" for the 3D simulation: receives the drone camera picture from Godot, cuts it into tiles at the
training scale (~1.4 m of beach per tile), runs the chosen AI "brain" and sends back the detections.

Brains (choose with --brains, switch live in the sim with keys 1..9):
  fomo:<run dir>           tiny FOMO model, float, on the PC (GPU if available)
  fomo-int8:<run dir>      tiny FOMO model, int8 TFLite = exactly what the ESP32 computes
  serial:<COM port>        the REAL ESP32 over USB (firmware/litter_fomo, PC-link mode)
  tcp:<host>:<port>        the EMULATED ESP32 (QEMU started with -serial tcp::<port>,server)
  yolo:<weights.pt>        YOLO on the GPU (reference "big brain")
Add @devkit / @cam / @s3 / @pi to any brain to make it answer at that card's (estimated) speed, taken from
runs/benchmark/boards.json, e.g.  devkit=fomo-int8:runs/fomo/devkit_mnv4s050_96_stem16_kd@devkit

Example:
  python scripts/brain_server.py --brains "devkit-int8=fomo-int8:runs/fomo/mobilenetv4_conv_small_050_96_stem16;gpu-yolo=yolo:runs/yolo/honest_yolo11n-seg_640/weights/best.pt"

Protocol (little endian):  client -> [u32 header_len][header JSON][raw RGB bytes]
                           server -> [u32 len][JSON reply]
"""
import argparse
import json
import socket
import struct
import sys
import time
from pathlib import Path

import cv2
import numpy as np
import torch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402

NAMES = fomo.NAMES
TILE_M = 1.4  # metres of beach per training tile


# ----------------------------------------------------------------------------- brains
class FomoBrain:
    def __init__(self, run, int8=False):
        run = Path(run)
        self.run_name = run.name
        self.model, ck = fomo.load(run / "best.pt", "cuda" if torch.cuda.is_available() and not int8 else "cpu")
        self.size, self.thr = ck["size"], ck.get("thresholds", {}).get("full", 0.85)
        self.dev = next(self.model.parameters()).device
        if int8:
            from export_tflite import TFLiteModel
            self.model, self.dev = TFLiteModel(run / "model_int8.tflite"), "cpu"
        self.info = f"FOMO {'int8' if int8 else 'float'} {run.name} ({self.size}px)"

    @torch.no_grad()
    def infer(self, tiles):
        x = np.stack([cv2.resize(t, (self.size, self.size), interpolation=cv2.INTER_AREA) for t in tiles])
        logits = self.model(torch.from_numpy(x.astype(np.float32)).permute(0, 3, 1, 2).to(self.dev))
        g = self.size // 8
        return [[(c, gx / g, gy / g, s) for c, gx, gy, _, s in fomo.decode(lg, self.thr)] for lg in logits]


class Esp32Brain:
    """Talks to the firmware's PC-link mode, over USB serial (real chip) or TCP (QEMU emulator)."""

    def __init__(self, spec):
        kind, addr = spec.split(":", 1)
        if kind == "serial":
            import serial
            self.io = serial.Serial(addr, 921600, timeout=10)
            self.write, self.readline = self.io.write, lambda: self.io.readline().decode(errors="ignore")
        else:
            host, port = addr.rsplit(":", 1)
            self.io = socket.create_connection((host, int(port)), timeout=60)
            f = self.io.makefile("rb")
            self.write, self.readline = self.io.sendall, lambda: f.readline().decode(errors="ignore")
        self.size = self.grid = None
        t0 = time.time()
        while time.time() - t0 < 60 and self.size is None:   # wait for "READY <size> <grid>"
            line = self.readline()
            if line.startswith("READY"):
                _, s, g = line.split()
                self.size, self.grid = int(s), int(g)
        if self.size is None:
            self.write(b"\n")
            raise RuntimeError("ESP32 did not say READY (reset the board and try again)")
        self.info = f"ESP32 {'REAL board ' + addr if kind == 'serial' else 'emulated (QEMU) ' + addr} ({self.size}px)"
        self.chip_ms = 0.0

    def infer(self, tiles):
        out, us = [], 0
        for t in tiles:
            img = cv2.resize(t, (self.size, self.size), interpolation=cv2.INTER_AREA)
            self.write(b"IMG!" + img.astype(np.uint8).tobytes())
            line = self.readline()
            while not line.startswith("DET"):
                line = self.readline()
            _, n, t_us = line.split()
            us += int(t_us)
            dets = []
            for _ in range(int(n)):
                c, x, y, cells, s = self.readline().split()
                dets.append((int(c), float(x) / self.grid, float(y) / self.grid, float(s)))
            out.append(dets)
        self.chip_ms = us / 1000
        return out


class YoloBrain:
    def __init__(self, weights):
        from ultralytics import YOLO
        self.model = YOLO(weights)
        self.run_name = Path(weights).parent.parent.name
        self.imgsz = self.model.ckpt.get("train_args", {}).get("imgsz", 640) if hasattr(self.model, "ckpt") else 640
        self.info = f"YOLO {Path(weights).parent.parent.name} ({self.imgsz}px, GPU)"

    def infer(self, tiles):
        res = self.model.predict(list(tiles), imgsz=self.imgsz, conf=0.35, verbose=False)
        out = []
        for r in res:
            b = r.boxes
            xywhn = b.xywhn.cpu().numpy()
            out.append([(int(c), float(x), float(y), float(s))
                        for (x, y, _, _), c, s in zip(xywhn, b.cls.cpu().numpy(), b.conf.cpu().numpy())])
        return out


BOARD_NAMES = dict(devkit="ESP32 DevKit V1", cam="ESP32-CAM", s3="ESP32-S3 cam board", pi="Raspberry Pi Zero 2 W")


def board_time_ms(run_name, board):
    """Estimated time per tile of this model on this card, from the benchmark table."""
    rows = json.loads((ROOT / "runs" / "benchmark" / "boards.json").read_text(encoding="utf-8"))
    for r in rows:
        if r["model"] == run_name and r["board"] == BOARD_NAMES[board]:
            return r["time_ms"]
    raise ValueError(f"no benchmark row for {run_name} on {board} (run benchmark_boards.py first)")


def make_brain(spec):
    board = None
    if "@" in spec:
        spec, board = spec.rsplit("@", 1)
    brain = _make_brain(spec)
    brain.tile_ms = 0.0
    if board:
        brain.tile_ms = board_time_ms(brain.run_name, board)
        brain.info = f"{BOARD_NAMES[board]}: {brain.info}, ~{brain.tile_ms:.0f} ms per tile (estimated)"
    return brain


def _make_brain(spec):
    kind, arg = spec.split(":", 1)
    if kind == "fomo":
        return FomoBrain(arg)
    if kind == "fomo-int8":
        return FomoBrain(arg, int8=True)
    if kind in ("serial", "tcp"):
        return Esp32Brain(spec)
    if kind == "yolo":
        return YoloBrain(arg)
    raise ValueError(spec)


# ----------------------------------------------------------------------------- server
def split_tiles(img, footprint_m):
    """Cut the camera picture into n x n tiles so each tile shows ~TILE_M metres (the training scale)."""
    n = int(np.clip(round(footprint_m / TILE_M), 1, 4))
    h, w = img.shape[:2]
    tiles, boxes = [], []
    for r in range(n):
        for c in range(n):
            y0, y1, x0, x1 = h * r // n, h * (r + 1) // n, w * c // n, w * (c + 1) // n
            tiles.append(img[y0:y1, x0:x1])
            boxes.append((x0 / w, y0 / h, (x1 - x0) / w, (y1 - y0) / h))
    return n, tiles, boxes


def recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise ConnectionError
        buf += chunk
    return bytes(buf)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--brains", required=True, help='"name=spec;name2=spec2"')
    ap.add_argument("--port", type=int, default=5555)
    args = ap.parse_args()
    specs = [b.split("=", 1) for b in args.brains.split(";") if b.strip()]
    brains = {}
    for name, spec in specs:
        try:
            brains[name] = make_brain(spec)
            print(f"[ok] {name}: {brains[name].info}")
        except Exception as e:
            print(f"[skipped] {name}: {e}")
    names = list(brains)
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(1)
    print(f"brain server listening on 127.0.0.1:{args.port} - start the Godot simulation now")
    while True:
        conn, _ = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        print("simulation connected")
        try:
            while True:
                hl = struct.unpack("<I", recv_exact(conn, 4))[0]
                hdr = json.loads(recv_exact(conn, hl))
                if hdr.get("cmd") == "hello":
                    reply = dict(brains=[dict(name=n, info=brains[n].info) for n in names])
                else:
                    w, h = hdr["w"], hdr["h"]
                    img = np.frombuffer(recv_exact(conn, w * h * 3), np.uint8).reshape(h, w, 3)
                    name = hdr.get("brain") or names[0]
                    brain = brains[name]
                    n, tiles, boxes = split_tiles(img, hdr.get("footprint_m", TILE_M))
                    t0 = time.time()
                    per_tile = brain.infer(tiles)
                    ms = (time.time() - t0) * 1000
                    if brain.tile_ms:     # behave like the real card: answer only after its (estimated) time
                        target = brain.tile_ms * len(tiles)
                        time.sleep(max(0.0, target - ms) / 1000)
                        ms = max(ms, target)
                        brain.chip_ms = target
                    dets = []
                    for (bx, by, bw, bh), td in zip(boxes, per_tile):
                        for c, x, y, s in td:
                            dets.append(dict(cls=c, name=NAMES[c], x=bx + x * bw, y=by + y * bh, score=round(s, 3)))
                    reply = dict(brain=name, info=brain.info, tiles=n, ms=round(ms, 1),
                                 chip_ms=round(getattr(brain, "chip_ms", 0.0), 1), dets=dets)
                data = json.dumps(reply).encode()
                conn.sendall(struct.pack("<I", len(data)) + data)
        except (ConnectionError, OSError) as e:
            print("simulation disconnected", e)
        finally:
            conn.close()


if __name__ == "__main__":
    main()
