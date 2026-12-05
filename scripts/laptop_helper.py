"""
Laptop helper: the ESP32 FINDS litter, the laptop NAMES it with the big ConvNeXt classifier (or rejects sand).
Works with firmware built by  make_firmware_assets.py runs/fomo/<detector> --helper.

Two ways the close-ups reach the laptop:
  --link img   the laptop has the picture (e.g. DevKit fed over USB): it sends the small picture, the chip answers
               "SPOT ..." lines, the laptop cuts the close-ups itself.
  --link full  camera-card path (ESP32-CAM / S3, PSRAM): the laptop sends the full picture once, standing in for the
               camera; the chip keeps it, finds litter and SENDS each close-up ("CROPDATA ...") -> this is the data
               that would travel over WiFi.
Each picture's answer is compared with the PC doing the same thing (chip-exact int8 detector, same close-ups).

  powershell -ExecutionPolicy Bypass -File scripts/esp32_virtual_run.ps1 -Psram -Tcp 5556
  python scripts/laptop_helper.py --detector runs/fomo/devkit_mnv4s050_96_stem16_kd --link full --n 25
  python scripts/laptop_helper.py --detector runs/fomo/devkit_mnv4s050_96_stem16_kd --offline   # score, no chip
"""
import argparse
import json
import os
import struct
import sys
import time
from pathlib import Path

os.environ.setdefault("TFLITE_REF", "1")
import cv2  # noqa: E402
import numpy as np  # noqa: E402
import torch  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402
import two_step as ts  # noqa: E402
from chip_link_test import Link  # noqa: E402
from hybrid_test import FloatCls, BIG_CLS  # noqa: E402

KEYS = {"devkit_mnv4s050_96_stem16_kd": "A DevKit finds, laptop names",
        "cam_mnv4s_96_kd": "B ESP32-S3 finds, laptop names"}


def settings(det_name):
    hy = json.loads((ROOT / "runs/benchmark/hybrid.json").read_text(encoding="utf-8"))
    return hy[KEYS[det_name]]["settings"]


def make_pipe(det_run):
    ts.CHIP_CROP = True                      # close-ups made exactly like the firmware
    pipe = ts.Pipeline(det_run, "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd")
    big = FloatCls(BIG_CLS)
    pipe.cls, pipe.csize, pipe.cache = big, big.size, {}
    return pipe, big


def name_crop(big, crop, pdet, st):
    """crop: csize x csize RGB uint8 -> material index (0..6) or -1 (sand)."""
    x = torch.from_numpy(crop.astype(np.float32))[None].permute(0, 3, 1, 2)
    pc = torch.softmax(big(x)[0], 0).numpy()
    if pc[0] > st["bg_reject"]:
        return -1, float(pc[0])
    pm = pc[1:] / max(pc[1:].sum(), 1e-9)
    return int(np.argmax(pm if st["mode"] == "classifier" or pdet is None else pm * pdet)), float(pc[0])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--detector", required=True)
    ap.add_argument("--link", choices=["img", "full"], default="img")
    ap.add_argument("--port", type=int, default=5556)
    ap.add_argument("--serial", default=None)
    ap.add_argument("--n", type=int, default=25)
    ap.add_argument("--offline", action="store_true", help="score the whole test split on the PC only")
    args = ap.parse_args()
    det_name = Path(args.detector).name
    st = settings(det_name)
    pipe, big = make_pipe(args.detector)

    if args.offline:
        test = ts.load_split("test")
        pt = [pipe.det_prob(img) for _, img, _ in test]
        r = ts.score(pipe, test, pt, st["threshold"], st["crop_factor"], st["bg_reject"], st["mode"],
                     640 / (pipe.dsize // 8))
        r["false_alarms_per_100m2"] = round(ts.false_alarms(pipe, st["threshold"], st["crop_factor"],
                                                            st["bg_reject"], st["mode"], pipe.dsize), 1)
        print(json.dumps(dict(detector=det_name, settings=st, chip_exact_helper=r)))
        return

    link = Link(args.port, args.serial)
    print("chip:", link.wait_for("READY"))
    files = sorted((fomo.DATA / "test" / "images").iterdir())[: args.n]
    same = 0
    sent_bytes, t_chip = [], []
    for p in files:
        full = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        W = full.shape[1]
        if args.link == "img":
            small = cv2.resize(full, (pipe.dsize, pipe.dsize), interpolation=cv2.INTER_AREA)
            link.write(b"IMG!" + small.tobytes())
        else:
            link.write(b"FUL!" + struct.pack("<H", W))
            data = full.tobytes()
            for k in range(0, len(data), 4096):        # flow control: wait for the chip's ACK per 4 KB piece
                link.write(data[k:k + 4096])
                link.wait_for("ACK")
        hdr = link.wait_for("DET").split()
        n = int(hdr[1])
        dets = [link.line().split() for _ in range(n)]
        named, nbytes = [], 0
        while True:
            ln = link.line()
            if ln.startswith("SPOT"):
                _, i, cx, cy, sd = ln.split()
                x0, y0, side = ts.crop_box(full, float(cx) * W, float(cy) * W, float(sd) * W)
                crop = ts.resize_chip(full[y0:y0 + side, x0:x0 + side], big.size)
            elif ln.startswith("CROPDATA"):
                _, i, sz = ln.split()
                sz = int(sz)
                while len(link.buf) < sz * sz * 3:
                    link.buf += link.read(65536)
                crop = np.frombuffer(link.buf[: sz * sz * 3], np.uint8).reshape(sz, sz, 3)
                link.buf = link.buf[sz * sz * 3:]
                nbytes += sz * sz * 3
            elif ln.startswith("DONE"):
                t_chip.append(int(ln.split()[1]) / 1000)
                break
            elif ln.startswith("ERR"):
                sys.exit("chip says: " + ln)
            else:
                continue
            d = dets[int(i)]
            c, _ = name_crop(big, crop, None, st)
            if c >= 0:
                named.append((round(float(d[1]), 1), round(float(d[2]), 1), c))
        sent_bytes.append(nbytes)
        if args.link == "img":
            prob = pipe.det_prob(full)
        else:   # the chip shrank the full picture itself: do exactly the same on the PC
            x = ts.resize_chip(full, pipe.dsize).astype(np.float32)
            prob = torch.softmax(pipe.det(torch.from_numpy(x)[None].permute(0, 3, 1, 2))[0].float(), 0).numpy()
        cell = W / prob.shape[1]
        pc = sorted((round(x / cell, 1), round(y / cell, 1), c)
                    for c, x, y in pipe.predict(p.stem, full, prob, st["threshold"], st["crop_factor"],
                                                st["bg_reject"], st["mode"]))
        ok = sorted(named) == pc
        same += ok
        if not ok:
            print(f"  {p.name}: chip+laptop {sorted(named)} | PC {pc}")
    print(f"{len(files)} pictures ({args.link} link): same spots AND names on {same}; "
          f"close-up data from the chip {np.mean(sent_bytes) / 1024:.0f} KB per picture (raw RGB); "
          f"chip time {'on the real board' if args.serial else 'in emulator (not real speed)'} "
          f"{np.mean(t_chip):.0f} ms")


if __name__ == "__main__":
    main()
