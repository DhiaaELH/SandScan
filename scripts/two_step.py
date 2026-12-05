"""
Two-step test for the ESP32 cards: (1) the FOMO detector finds litter spots, (2) the slim classifier looks at a
crop around each spot and names the material (or says "Background" -> the spot is dropped as a false alarm).
Both run as int8 TFLite = exactly what the chip computes. Same scoring as the FOMO results (fomo.match).
Settings (crop size, thresholds, how to combine) are chosen on the VALIDATION pictures, then the test is run once.

  python scripts/two_step.py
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
from export_tflite import TFLiteModel  # noqa: E402

COMBOS = [  # (board label, FOMO detector run, classifier run)
    ("ESP32 DevKit / CAM", "runs/fomo/devkit_mnv4s050_96_stem16_kd", "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd"),
    ("ESP32-S3", "runs/fomo/cam_mnv4s_96_kd", "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd"),
    ("ESP32-S3 (bigger classifier, slow memory)", "runs/fomo/cam_mnv4s_96_kd", "runs/cls/s3_mnv4s_96_kd"),
]
CROP_F = (1.0, 1.4, 1.8)          # crop side = blob size x f
THRS = (0.5, 0.7, 0.85, 0.93)     # FOMO "is litter" threshold (lower is fine: the classifier filters)
BG_REJECT = (0.4, 0.6, 0.8, 1.01)  # drop the spot if the classifier says Background with prob > this
MODES = ("classifier", "product")  # who names the material: classifier alone, or detector x classifier


def blobs(prob, thr):
    """FOMO decode with the blob's bounding box (grid units): (gx, gy, w, h, det_class_probs, score)."""
    obj = 1 - prob[0]
    m = (obj >= thr).astype(np.uint8)
    if not m.any():
        return []
    n, lab, st, cen = cv2.connectedComponentsWithStats(m, connectivity=8)
    out = []
    for j in range(1, n):
        sel = lab == j
        pc = prob[1:, sel].sum(1)
        out.append((cen[j][0] + 0.5, cen[j][1] + 0.5, st[j, 2], st[j, 3], pc / pc.sum(), float(obj[sel].max())))
    return out


def resize_chip(src, out):
    """The exact shrink/enlarge the ESP32 firmware does (main.cc ResizeInto): one step, separable,
    area average when shrinking, bilinear (pixel-centre aligned) when enlarging. Float32, round half up."""
    side = src.shape[0]
    w = np.zeros((out, side), np.float32)
    if side >= out:
        sc = side / out
        for o in range(out):
            a, b = o * sc, (o + 1) * sc
            for i in range(int(np.floor(a)), min(int(np.ceil(b)), side)):
                w[o, i] = (min(b, i + 1) - max(a, i)) / sc
    else:
        for o in range(out):
            x = (o + 0.5) * side / out - 0.5
            x0 = int(np.floor(x))
            f = x - x0
            w[o, min(max(x0, 0), side - 1)] += 1 - f
            w[o, min(max(x0 + 1, 0), side - 1)] += f
    f = src.astype(np.float32)
    rows = np.einsum("oi,ijc->ojc", w, f)
    res = np.einsum("pj,ojc->opc", w, rows)
    return np.floor(res + 0.5).clip(0, 255).astype(np.uint8)


def crop_box(img, cx, cy, side):
    h, w = img.shape[:2]
    side = int(min(max(side, 24), w, h))
    x0 = int(np.clip(np.floor(cx - side / 2 + 0.5), 0, w - side))
    y0 = int(np.clip(np.floor(cy - side / 2 + 0.5), 0, h - side))
    return x0, y0, side


CHIP_CROP = False   # True: crops made exactly like the firmware (resize_chip) instead of OpenCV


def crop(img, cx, cy, side):
    h, w = img.shape[:2]
    side = int(min(max(side, 24), w, h))
    x0 = int(np.clip(round(cx - side / 2), 0, w - side))
    y0 = int(np.clip(round(cy - side / 2), 0, h - side))
    c = cv2.resize(img[y0:y0 + side, x0:x0 + side], (128, 128), interpolation=cv2.INTER_AREA)  # like make_crops
    return c


class Pipeline:
    def __init__(self, det_run, cls_run):
        self.det = TFLiteModel(ROOT / det_run / "model_int8.tflite")
        self.dsize = torch.load(ROOT / det_run / "best.pt", map_location="cpu", weights_only=False)["size"]
        self.cls = TFLiteModel(ROOT / cls_run / "model_int8.tflite")
        self.csize = torch.load(ROOT / cls_run / "best.pt", map_location="cpu", weights_only=False)["size"]
        self.cache = {}

    def det_prob(self, img):
        x = cv2.resize(img, (self.dsize, self.dsize), interpolation=cv2.INTER_AREA).astype(np.float32)
        lg = self.det(torch.from_numpy(x)[None].permute(0, 3, 1, 2))[0]
        return torch.softmax(lg.float(), 0).numpy()

    def cls_prob(self, key, img, cx, cy, side):
        k = (key, round(cx), round(cy), round(side))
        if k not in self.cache:
            if CHIP_CROP:
                x0, y0, sd = crop_box(img, cx, cy, side)
                c = resize_chip(img[y0:y0 + sd, x0:x0 + sd], self.csize)
            else:
                c = cv2.resize(crop(img, cx, cy, side), (self.csize, self.csize), interpolation=cv2.INTER_AREA)
            lg = self.cls(torch.from_numpy(c.astype(np.float32))[None].permute(0, 3, 1, 2))[0]
            self.cache[k] = torch.softmax(lg.float(), 0).numpy()   # [Background, 7 materials (fomo.NAMES order)]
        return self.cache[k]

    def predict(self, key, img, prob, thr, f, bg, mode):
        h = img.shape[0]
        cell = h / prob.shape[1]
        preds = []
        for gx, gy, bw, bh, pdet, s in blobs(prob, thr):
            cx, cy = gx * cell, gy * cell
            pc = self.cls_prob(key, img, cx, cy, max(bw, bh) * cell * f)
            if pc[0] > bg:
                continue
            pm = pc[1:] / max(pc[1:].sum(), 1e-9)
            c = int(np.argmax(pm if mode == "classifier" else pm * pdet))
            preds.append((c, cx, cy))
        return preds


def load_split(split):
    out = []
    for p in sorted((fomo.DATA / split / "images").iterdir()):
        img = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        h, w = img.shape[:2]
        objs = fomo.read_labels(fomo.DATA / split / "labels" / (p.stem + ".txt"), w, h)
        out.append((p.stem, img, [(c, *xy.min(0), *xy.max(0)) for c, xy in objs]))
    return out


def score(pipe, data, probs, thr, f, bg, mode, cell_px):
    k = fomo.NC - 1
    acc = {ca: [np.zeros(k), np.zeros(k), np.zeros(k)] for ca in (True, False)}
    for (key, img, gts), prob in zip(data, probs):
        pr = pipe.predict(key, img, prob, thr, f, bg, mode)
        for ca in (True, False):
            for a, b in zip(acc[ca], fomo.match(pr, gts, cell_px, ca)):
                a += b
    res = {}
    for ca, name in ((True, "class"), (False, "litter")):
        tp, fp, fn = acc[ca]
        P, R = tp / np.maximum(tp + fp, 1), tp / np.maximum(tp + fn, 1)
        F = 2 * P * R / np.maximum(P + R, 1e-9)
        res[name] = round(100 * 2 * tp.sum() / max(2 * tp.sum() + fp.sum() + fn.sum(), 1), 1)   # = fomo's F1
        if ca:
            res["per_class"] = {fomo.NAMES[i]: round(100 * float(F[i])) for i in range(k)}
    return res


def false_alarms(pipe, thr, f, bg, mode, size):
    files = sorted((ROOT / "data" / "sim_assets" / "test" / "ground").glob("*.jpg"))
    n_fa, area = 0, 0.0
    for i in range(0, len(files) - 3, 4):
        ims = [cv2.cvtColor(cv2.imread(str(x)), cv2.COLOR_BGR2RGB) for x in files[i:i + 4]]
        mos = np.vstack([np.hstack(ims[:2]), np.hstack(ims[2:])])
        n_fa += len(pipe.predict(f"fa{i}", mos, pipe.det_prob(mos), thr, f, bg, mode))
        area += (mos.shape[0] * 0.0022) ** 2
    return 100.0 * n_fa / max(area, 1e-6)


def check_chip_crop():
    """Score the test split with the firmware's crop method and the settings already chosen in two_step.json."""
    global CHIP_CROP
    CHIP_CROP = True
    test = load_split("test")
    for row in json.loads((ROOT / "runs" / "benchmark" / "two_step.json").read_text(encoding="utf-8")):
        det, cls = f"runs/fomo/{row['detector']}", f"runs/cls/{row['classifier']}"
        pipe = Pipeline(det, cls)
        st = row["settings"]
        pt = [pipe.det_prob(img) for _, img, _ in test]
        r = score(pipe, test, pt, st["threshold"], st["crop_factor"], st["bg_reject"], st["mode"], 640 / (pipe.dsize // 8))
        print(f"{row['board']}: firmware crops -> names {r['class']} finds {r['litter']} | "
              f"OpenCV crops -> names {row['two_step']['class']} finds {row['two_step']['litter']}", flush=True)


def main():
    if "--chip-crop" in sys.argv:
        return check_chip_crop()
    val, test = load_split("valid"), load_split("test")
    rows = []
    for board, det_run, cls_run in COMBOS:
        pipe = Pipeline(det_run, cls_run)
        pv = [pipe.det_prob(img) for _, img, _ in val]
        pt = [pipe.det_prob(img) for _, img, _ in test]
        cell_px = 640 / (pipe.dsize // 8)
        best = max(itertools.product(THRS, CROP_F, BG_REJECT, MODES),
                   key=lambda a: score(pipe, val, pv, *a, cell_px)["class"])
        r = score(pipe, test, pt, *best, cell_px)
        r["false_alarms_per_100m2"] = round(false_alarms(pipe, *best, pipe.dsize), 1)
        q = json.loads((ROOT / det_run / "quant_check.json").read_text(encoding="utf-8"))
        rows.append(dict(board=board, detector=Path(det_run).name, classifier=Path(cls_run).name,
                         settings=dict(zip(("threshold", "crop_factor", "bg_reject", "mode"), best)),
                         two_step=r,
                         detector_only=dict(litter=round(100 * q["int8"]["litter"]["f1"], 1),
                                            cls=round(100 * q["int8"]["class"]["f1"], 1),
                                            per_class={k: round(100 * v) for k, v in q["int8"]["per_class_f1"].items()},
                                            false_alarms_per_100m2=round(q.get("int8_false_alarms_per_100m2", -1), 1))))
        print(json.dumps(rows[-1]), flush=True)
    (ROOT / "runs" / "benchmark" / "two_step.json").write_text(json.dumps(rows, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
