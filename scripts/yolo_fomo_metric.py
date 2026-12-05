"""
Fair comparison: grade YOLO with the SAME lenient test as the FOMO chip models.
Each YOLO box becomes its centre point; a hit = centre inside the true object's box (+ half a FOMO grid cell),
exactly fomo.match(). Confidence threshold tuned on the validation pictures (best class F1), then test.

  python scripts/yolo_fomo_metric.py
"""
import json
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402

MODELS = [("runs/yolo/honest_yolo26n-seg_320_cp", 320, "Pi Zero 2 W"),
          ("runs/yolo/honest_yolo26s-seg_640_cp", 640, "laptop GPU"),
          ("runs/yolo/honest_yolo26m-seg_640_cp", 640, "Jetson Orin Nano Super")]
CELL = 640 / 12          # a FOMO 96-px model's grid cell, in 640-tile pixels (same margin as the FOMO scores)


def predict_all(model, split, imgsz):
    out = []
    for p in sorted((fomo.DATA / split / "images").iterdir()):
        r = model.predict(str(p), imgsz=imgsz, conf=0.05, verbose=False)[0]
        b = r.boxes
        preds = [(int(c), float((x0 + x1) / 2), float((y0 + y1) / 2), float(s))
                 for (x0, y0, x1, y1), c, s in zip(b.xyxy.tolist(), b.cls.tolist(), b.conf.tolist())]
        h, w = r.orig_shape
        objs = fomo.read_labels(fomo.DATA / split / "labels" / (p.stem + ".txt"), w, h)
        gts = [(c, *xy.min(0), *xy.max(0)) for c, xy in objs]
        out.append((preds, gts))
    return out


def score(data, thr):
    k = fomo.NC - 1
    acc = {ca: [np.zeros(k), np.zeros(k), np.zeros(k)] for ca in (True, False)}
    cnt = []
    for preds, gts in data:
        pr = [(c, x, y) for c, x, y, s in preds if s >= thr]
        cnt.append(abs(len(pr) - len(gts)))
        for ca in (True, False):
            for a, b in zip(acc[ca], fomo.match(pr, gts, CELL, ca)):
                a += b
    res = {}
    for ca, name in ((True, "class"), (False, "litter")):
        tp, fp, fn = (x.sum() for x in acc[ca])
        P, R = tp / max(tp + fp, 1), tp / max(tp + fn, 1)
        res[name] = 100 * 2 * P * R / max(P + R, 1e-9)
    res["count_err"] = float(np.mean(cnt))
    return res


def main():
    from ultralytics import YOLO
    rows = []
    for run, imgsz, board in MODELS:
        m = YOLO(str(ROOT / run / "weights" / "best.pt"))
        val, test = predict_all(m, "valid", imgsz), predict_all(m, "test", imgsz)
        thr = max(np.arange(0.1, 0.9, 0.05), key=lambda t: score(val, t)["class"])
        r = score(test, thr)
        rows.append(dict(model=Path(run).name, board=board, threshold=round(float(thr), 2), **r))
        print(rows[-1], flush=True)
    (ROOT / "runs" / "benchmark" / "yolo_fomo_metric.json").write_text(json.dumps(rows, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
