"""
Assets for the 3D simulation, cut from a chosen split (default: TEST, i.e. objects the AI has never seen).

  data/sim_assets/<split>/cutouts/<Class>/*.png   transparent litter "stickers" (cut along the polygon)
  data/sim_assets/<split>/ground/*.jpg            litter-free beach patches (sand, rock, posidonia)
  data/sim_assets/<split>/manifest.json           list of stickers with class + size in metres

Real-world scale: the drone flew 3-7 m high; a 640 px tile covers roughly 1.4 m of beach,
so 1 px ~ 2.2 mm (assumption, adjustable in the simulation).

Usage:  python scripts/make_sim_assets.py [test|valid|train] [dataset]
        dataset (default honest) = a folder data/<dataset>/<split>/{images,labels}; any other dataset than
        honest writes data/sim_assets_<dataset>/<split> (e.g. "jury": the GREENATHON test pictures, a beach the
        final challenge model never saw; built by scripts/make_jury_beach.py)
"""
import json
import random
import sys
from pathlib import Path

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
METRES_PER_PX = 0.0022


def main():
    split = sys.argv[1] if len(sys.argv) > 1 else "test"
    dataset = sys.argv[2] if len(sys.argv) > 2 else "honest"
    src = ROOT / "data" / dataset / split
    out = ROOT / "data" / ("sim_assets" if dataset == "honest" else f"sim_assets_{dataset}") / split
    rng = random.Random(0)
    items, n_ground = [], 0
    for img_path in sorted((src / "images").iterdir()):
        img = cv2.imread(str(img_path))
        h, w = img.shape[:2]
        occupied = np.zeros((h, w), np.uint8)
        lab = src / "labels" / (img_path.stem + ".txt")
        for k, line in enumerate(lab.read_text().splitlines() if lab.exists() else []):
            p = line.split()
            if len(p) < 7:
                continue
            c = int(p[0])
            xy = (np.array(list(map(float, p[1:])), np.float32).reshape(-1, 2) * [w, h]).astype(np.int32)
            cv2.fillPoly(occupied, [xy], 255)
            x0, y0 = xy.min(0)
            x1, y1 = xy.max(0)
            if (x1 - x0) * (y1 - y0) < 300:
                continue
            mask = np.zeros((h, w), np.uint8)
            cv2.fillPoly(mask, [xy], 255)
            mask = cv2.GaussianBlur(mask, (3, 3), 0)          # soft edge so stickers blend into the sand
            rgba = np.dstack([img, mask])[y0:y1 + 1, x0:x1 + 1]
            d = out / "cutouts" / NAMES[c]
            d.mkdir(parents=True, exist_ok=True)
            f = d / f"{img_path.stem}_{k}.png"
            cv2.imwrite(str(f), rgba)
            items.append(dict(file=f.relative_to(out).as_posix(), cls=c, name=NAMES[c],
                              w_m=round((x1 - x0 + 1) * METRES_PER_PX, 4), h_m=round((y1 - y0 + 1) * METRES_PER_PX, 4)))
        dil = cv2.dilate(occupied, np.ones((21, 21), np.uint8))
        for _try in range(40):                                  # one clean ground patch per image if possible
            s = 320
            a, b = rng.randint(0, w - s), rng.randint(0, h - s)
            if dil[b:b + s, a:a + s].max() == 0:
                (out / "ground").mkdir(parents=True, exist_ok=True)
                cv2.imwrite(str(out / "ground" / f"{img_path.stem}.jpg"), img[b:b + s, a:a + s])
                n_ground += 1
                break
    manifest = dict(split=split, metres_per_px=METRES_PER_PX, classes=NAMES, cutouts=items,
                    ground=sorted(p.name for p in (out / "ground").glob("*.jpg")))
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1), encoding="utf-8")
    per = {n: sum(1 for i in items if i["name"] == n) for n in NAMES}
    print(f"{split}: {len(items)} stickers {per}, {n_ground} ground patches -> {out}")


if __name__ == "__main__":
    main()
