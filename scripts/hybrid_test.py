"""
"One model finds, another names" with the BIG classifier (ConvNeXt, laptop) as the namer:
  A. ESP32 DevKit finds (int8 FOMO, the chip's exact output) -> sends small crops -> laptop ConvNeXt names them
     (and throws away crops that are just sand). = "laptop helps the weak card"
  B. ESP32-S3 finds -> laptop names (same idea, better finder)
  C. laptop YOLO finds -> laptop ConvNeXt names (two big models)
Settings chosen on the VALIDATION pictures, test run once, same lenient scoring as all our FOMO results.

  python scripts/hybrid_test.py
"""
import itertools
import json
import sys
from pathlib import Path

import cv2
import numpy as np
import torch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402
import two_step as ts  # noqa: E402
from train_classifier import load as load_cls  # noqa: E402

BIG_CLS = "runs/cls/teacher_convnext_tiny_160/best.pt"
DEV = "cuda" if torch.cuda.is_available() and torch.cuda.device_count() > 0 else "cpu"


class FloatCls:
    """PyTorch classifier with the same call style as the int8 TFLite wrapper."""
    def __init__(self, ckpt):
        self.m, ck = load_cls(ROOT / ckpt, DEV)
        self.size = ck["size"]

    @torch.no_grad()
    def __call__(self, x):
        return self.m(x.to(DEV)).float().cpu()


def chip_finds_laptop_names(det_run, val, test):
    pipe = ts.Pipeline(det_run, "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd")   # loads the chip detector
    big = FloatCls(BIG_CLS)
    pipe.cls, pipe.csize, pipe.cache = big, big.size, {}
    pv = [pipe.det_prob(img) for _, img, _ in val]
    pt = [pipe.det_prob(img) for _, img, _ in test]
    cell = 640 / (pipe.dsize // 8)
    thrs = (0.3, 0.5, 0.7, 0.85)            # the laptop filters false alarms -> the chip can be less strict
    best = max(itertools.product(thrs, ts.CROP_F, ts.BG_REJECT, ts.MODES),
               key=lambda a: ts.score(pipe, val, pv, *a, cell)["class"])
    r = ts.score(pipe, test, pt, *best, cell)
    r["false_alarms_per_100m2"] = round(ts.false_alarms(pipe, *best, pipe.dsize), 1)
    r["settings"] = dict(zip(("threshold", "crop_factor", "bg_reject", "mode"), best))
    return r


def yolo_finds_convnext_names(val, test):
    from ultralytics import YOLO
    yolo = YOLO(str(ROOT / "runs/yolo/honest_yolo26s-seg_640_cp/weights/best.pt"))
    big = FloatCls(BIG_CLS)
    cache = {}

    def boxes(data):
        out = []
        for key, img, gts in data:
            r = yolo.predict(img[:, :, ::-1], imgsz=640, conf=0.05, verbose=False)[0]
            b = r.boxes
            items = []
            for (x0, y0, x1, y1), c, s in zip(b.xyxy.tolist(), b.cls.tolist(), b.conf.tolist()):
                # same crop as make_crops.py: square around the box + 15% margin
                side = max(x1 - x0, y1 - y0) * 1.3
                k = (key, round(x0), round(y0))
                if k not in cache:
                    c128 = ts.crop(img, (x0 + x1) / 2, (y0 + y1) / 2, side)
                    x = cv2.resize(c128, (big.size, big.size), interpolation=cv2.INTER_AREA).astype(np.float32)
                    cache[k] = torch.softmax(big(torch.from_numpy(x)[None].permute(0, 3, 1, 2))[0], 0).numpy()
                items.append((int(c), (x0 + x1) / 2, (y0 + y1) / 2, s, cache[k]))
            out.append((items, gts))
        return out

    def score(data, conf, bg, mode):
        k = fomo.NC - 1
        acc = {ca: [np.zeros(k), np.zeros(k), np.zeros(k)] for ca in (True, False)}
        for items, gts in data:
            pr = []
            for c, x, y, s, pc in items:
                if s < conf or pc[0] > bg:
                    continue
                pr.append((c if mode == "yolo" else int(np.argmax(pc[1:])), x, y))
            for ca in (True, False):
                for a, b in zip(acc[ca], fomo.match(pr, gts, 640 / 12, ca)):
                    a += b
        res = {}
        for ca, name in ((True, "class"), (False, "litter")):
            tp, fp, fn = (v.sum() for v in acc[ca])
            res[name] = round(100 * 2 * tp / max(2 * tp + fp + fn, 1), 1)
        return res

    bv, bt = boxes(val), boxes(test)
    grid = list(itertools.product(np.arange(0.1, 0.6, 0.05), (0.4, 0.6, 0.8, 1.01), ("yolo", "convnext")))
    best = max(grid, key=lambda a: score(bv, *a)["class"])
    yolo_alone = max([g for g in grid if g[1] > 1 and g[2] == "yolo"], key=lambda a: score(bv, *a)["class"])
    return dict(two_models=dict(**score(bt, *best), settings=[round(float(best[0]), 2), best[1], best[2]]),
                yolo_alone=dict(**score(bt, *yolo_alone), settings=[round(float(yolo_alone[0]), 2)]))


def main():
    val, test = ts.load_split("valid"), ts.load_split("test")
    res = {}
    res["A DevKit finds, laptop names"] = chip_finds_laptop_names("runs/fomo/devkit_mnv4s050_96_stem16_kd", val, test)
    print(json.dumps(res), flush=True)
    res["B ESP32-S3 finds, laptop names"] = chip_finds_laptop_names("runs/fomo/cam_mnv4s_96_kd", val, test)
    print(json.dumps(res), flush=True)
    res["C laptop YOLO finds, ConvNeXt names"] = yolo_finds_convnext_names(val, test)
    print(json.dumps(res, indent=1), flush=True)
    (ROOT / "runs" / "benchmark" / "hybrid.json").write_text(json.dumps(res, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
