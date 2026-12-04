"""
How good is a ready-made model that was NEVER trained on our data? YOLOE (open-vocabulary YOLO: you type what
to look for) is asked for each material by name. Same lenient scoring as our chip models (yolo_fomo_metric.py).

  python scripts/zero_shot.py [weights]      (default yoloe-26l-seg.pt, downloaded once)
"""
import json
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402
from yolo_fomo_metric import score  # noqa: E402

PROMPTS = {  # text prompt -> our class
    "cardboard": "Cardboard", "paper": "Cardboard", "carton box": "Cardboard",
    "cloth": "Fabrics", "fabric": "Fabrics", "rag": "Fabrics",
    "glass bottle": "Glass", "broken glass": "Glass",
    "metal can": "Metal", "aluminium can": "Metal", "scrap metal": "Metal",
    "plastic bottle": "Plastic", "plastic bag": "Plastic", "plastic wrapper": "Plastic", "plastic cup": "Plastic",
    "wood": "Wood", "wooden plank": "Wood",
    "trash": "Other", "litter": "Other",
}


def main():
    from ultralytics import YOLOE
    w = sys.argv[1] if len(sys.argv) > 1 else "yoloe-26l-seg.pt"
    model = YOLOE(w)
    names = list(PROMPTS)
    model.set_classes(names, model.get_text_pe(names))
    to_ours = [fomo.NAMES.index(PROMPTS[n]) for n in names]

    def run(split):
        out = []
        for p in sorted((fomo.DATA / split / "images").iterdir()):
            r = model.predict(str(p), imgsz=640, conf=0.02, verbose=False)[0]
            b = r.boxes
            preds = [(to_ours[int(c)], float((x0 + x1) / 2), float((y0 + y1) / 2), float(s))
                     for (x0, y0, x1, y1), c, s in zip(b.xyxy.tolist(), b.cls.tolist(), b.conf.tolist())]
            h, ww = r.orig_shape
            objs = fomo.read_labels(fomo.DATA / split / "labels" / (p.stem + ".txt"), ww, h)
            out.append((preds, [(c, *xy.min(0), *xy.max(0)) for c, xy in objs]))
        return out

    val, test = run("valid"), run("test")
    thr = max(np.arange(0.02, 0.6, 0.02), key=lambda t: score(val, t)["litter"])
    r = dict(model=w, threshold=round(float(thr), 2), **score(test, thr))
    print(r)
    (ROOT / "runs" / "benchmark" / "zero_shot.json").write_text(json.dumps(r, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
