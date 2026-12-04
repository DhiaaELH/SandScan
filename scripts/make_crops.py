"""
From the honest split, build:
  data/cls/<split>/<Class>/*.jpg      square crops of every object (+ "Background" crops)  -> classification
  data/sim_assets/cutouts/<Class>/*.png  transparent "stickers" cut along each polygon (TRAIN only) -> 3D sim
  data/sim_assets/ground/*.jpg        litter-free beach patches (TRAIN only)                -> 3D sim ground

Usage:  python scripts/make_crops.py
        python scripts/make_crops.py --src honest_plus --dst cls_plus   # extra data: TRAIN crops only, no sim files;
                                                                       # valid/test are linked from data/cls (same exam)
"""
import argparse
import os
import random
from pathlib import Path

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "data" / "honest"
CLS = ROOT / "data" / "cls"
SIM = ROOT / "data" / "sim_assets"
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
CROP_SIZE = 128     # saved crop size (we can shrink later for small boards)
PAD = 0.15          # extra context around each object
BG_PER_IMAGE = 1    # background crops per image
rng = random.Random(0)


def polys(label_path, w, h):
    out = []
    for line in label_path.read_text().splitlines():
        p = line.split()
        if len(p) < 7:
            continue
        xy = np.array(list(map(float, p[1:])), dtype=np.float32).reshape(-1, 2) * [w, h]
        out.append((int(p[0]), xy.astype(np.int32)))
    return out


def square_box(x0, y0, x1, y1, w, h, pad):
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    s = max(x1 - x0, y1 - y0) * (1 + 2 * pad)
    s = max(s, 24)
    a, b = int(round(cx - s / 2)), int(round(cy - s / 2))
    a, b = max(0, min(a, w - int(s))), max(0, min(b, h - int(s)))
    return a, b, int(min(s, w, h))


def main():
    global SRC, CLS
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default="honest")
    ap.add_argument("--dst", default="cls")
    a = ap.parse_args()
    SRC, CLS = ROOT / "data" / a.src, ROOT / "data" / a.dst
    extra = a.dst != "cls"
    if extra:  # keep the exam identical: valid/test crops are the original ones
        for split in ("valid", "test"):
            for f in (ROOT / "data" / "cls" / split).rglob("*.jpg"):
                d = CLS / split / f.parent.name
                d.mkdir(parents=True, exist_ok=True)
                if not (d / f.name).exists():
                    os.link(f, d / f.name)
    for split in (["train"] if extra else ["train", "valid", "test"]):
        n_obj = n_bg = 0
        for c in NAMES + ["Background"]:
            (CLS / split / c).mkdir(parents=True, exist_ok=True)
        for img_path in sorted((SRC / split / "images").iterdir()):
            img = cv2.imread(str(img_path))
            h, w = img.shape[:2]
            ps = polys(SRC / split / "labels" / (img_path.stem + ".txt"), w, h)
            occupied = np.zeros((h, w), np.uint8)
            for k, (c, xy) in enumerate(ps):
                cv2.fillPoly(occupied, [xy], 255)
                x0, y0 = xy.min(0)
                x1, y1 = xy.max(0)
                a, b, s = square_box(x0, y0, x1, y1, w, h, PAD)
                crop = cv2.resize(img[b:b + s, a:a + s], (CROP_SIZE, CROP_SIZE), interpolation=cv2.INTER_AREA)
                cv2.imwrite(str(CLS / split / NAMES[c] / f"{img_path.stem}_{k}.jpg"), crop)
                n_obj += 1
                if split == "train" and not extra and (x1 - x0) * (y1 - y0) > 400:
                    # transparent sticker for the 3D simulation
                    mask = np.zeros((h, w), np.uint8)
                    cv2.fillPoly(mask, [xy], 255)
                    rgba = np.dstack([img, mask])[y0:y1 + 1, x0:x1 + 1]
                    d = SIM / "cutouts" / NAMES[c]
                    d.mkdir(parents=True, exist_ok=True)
                    cv2.imwrite(str(d / f"{img_path.stem}_{k}.png"), rgba)
            # background crops: random squares not touching any object
            dil = cv2.dilate(occupied, np.ones((15, 15), np.uint8))
            for _ in range(BG_PER_IMAGE):
                for _try in range(30):
                    s = rng.randint(64, 200)
                    a, b = rng.randint(0, w - s), rng.randint(0, h - s)
                    if dil[b:b + s, a:a + s].max() == 0:
                        crop = cv2.resize(img[b:b + s, a:a + s], (CROP_SIZE, CROP_SIZE), interpolation=cv2.INTER_AREA)
                        cv2.imwrite(str(CLS / split / "Background" / f"{img_path.stem}_bg.jpg"), crop)
                        n_bg += 1
                        break
            # ground textures for the sim: a big litter-free square
            if split == "train" and not extra and rng.random() < 0.25:
                for _try in range(30):
                    s = 256
                    a, b = rng.randint(0, w - s), rng.randint(0, h - s)
                    if dil[b:b + s, a:a + s].max() == 0:
                        (SIM / "ground").mkdir(parents=True, exist_ok=True)
                        cv2.imwrite(str(SIM / "ground" / f"{img_path.stem}.jpg"), img[b:b + s, a:a + s])
                        break
        print(f"{split}: {n_obj} object crops, {n_bg} background crops")
    for c in NAMES:
        d = SIM / "cutouts" / c
        print(f"sim cutouts {c}: {len(list(d.glob('*.png'))) if d.exists() else 0}")
    print("sim ground textures:", len(list((SIM / "ground").glob("*.jpg"))))


if __name__ == "__main__":
    main()
