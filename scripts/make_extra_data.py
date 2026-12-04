"""
Build the EXTRA training data, in the same formats our own pictures use, without touching the originals.

  1. TACO stickers   data/extra/stickers/<Class>/*.png
       Cans, cartons, paper, glass ... cut out along their TACO outline (transparent background).
       Only the rare materials we need: Metal, Cardboard, Glass.
  2. data/honest_plus/   (YOLO polygon format, same as data/honest)
       train = all our own training pictures  +  N "synthetic" copies of training pictures with 1-3 TACO
               stickers pasted on free sand, shrunk to the size real objects of that class have in our tiles
       valid, test = EXACTLY our own valid/test pictures (hard links) -> scores stay comparable
       Used by: YOLO (--split honest_plus), FOMO (--data honest_plus), classifier crops (make_crops --src honest_plus)
  3. data/extra/beachlitter_tiles/   (YOLO polygon format, class 255 = "litter, material unknown")
       Small squares cut from the NEAR part of BeachLitter photos (the part closest to the camera, most
       top-down), containing man-made litter on sand. Used only by FOMO (--extra-litter), which learns
       from them "this is litter" without being told the material.

Nothing here comes from our valid/test pictures, so the honest test stays honest.

  python -I scripts/make_extra_data.py --synth 800 --bl-max 1500
"""
import argparse
import json
import os
import random
import shutil
from pathlib import Path

import cv2
import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
TACO = ROOT / "data" / "extra" / "taco"
BL = ROOT / "data" / "extra" / "beachlitter" / "beachlitter_dataset_2022" / "beachlitter"
STICK = ROOT / "data" / "extra" / "stickers"
SRC = ROOT / "data" / "honest"
DST = ROOT / "data" / "honest_plus"
BLT = ROOT / "data" / "extra" / "beachlitter_tiles"
UNKNOWN = 255

# TACO category -> our class (only the materials we are short of; ambiguous ones left out)
TACO_MAP = {
    "Metal": ["Aluminium foil", "Metal bottle cap", "Food Can", "Aerosol", "Drink can", "Metal lid", "Pop tab",
              "Scrap metal"],
    "Cardboard": ["Toilet tube", "Other carton", "Egg carton", "Drink carton", "Corrugated carton", "Meal carton",
                  "Pizza box", "Paper cup", "Magazine paper", "Wrapping paper", "Normal paper", "Paper bag"],
    "Glass": ["Glass bottle", "Broken glass", "Glass cup", "Glass jar"],
}


# ----------------------------------------------------------------------------------------------- 1. TACO
def make_stickers():
    d = json.loads((TACO / "annotations.json").read_text(encoding="utf-8"))
    cat2cls = {}
    for c in d["categories"]:
        for k, v in TACO_MAP.items():
            if c["name"] in v:
                cat2cls[c["id"]] = k
    ims = {i["id"]: i for i in d["images"]}
    if STICK.exists():
        shutil.rmtree(STICK)
    n = {k: 0 for k in TACO_MAP}
    cache = {}
    for a in d["annotations"]:
        cls = cat2cls.get(a["category_id"])
        im = ims[a["image_id"]]
        p = TACO / "images640" / im["file_name"]
        if cls is None or not p.exists() or not isinstance(a["segmentation"], list):
            continue
        if p not in cache:
            cache = {p: cv2.imread(str(p))}
        img = cache[p]
        h, w = img.shape[:2]
        f = w / im["width"]                                      # annotation coords are for the full-size photo
        mask = np.zeros((h, w), np.uint8)
        for seg in a["segmentation"]:
            xy = (np.array(seg, np.float32).reshape(-1, 2) * f).round().astype(np.int32)
            if len(xy) >= 3:
                cv2.fillPoly(mask, [xy], 255)
        ys, xs = np.nonzero(mask)
        if len(xs) == 0:
            continue
        x0, x1, y0, y1 = xs.min(), xs.max() + 1, ys.min(), ys.max() + 1
        if max(x1 - x0, y1 - y0) < 24:                           # too small to be a useful cut-out
            continue
        rgba = np.dstack([img[y0:y1, x0:x1], mask[y0:y1, x0:x1]])
        out = STICK / cls
        out.mkdir(parents=True, exist_ok=True)
        cv2.imwrite(str(out / f"taco_{a['id']}.png"), rgba)
        n[cls] += 1
    print("TACO stickers:", n)


# ----------------------------------------------------------------------------------------------- 2. honest_plus
def polys(label_path, w, h):
    out = []
    if label_path.exists():
        for line in label_path.read_text().splitlines():
            p = line.split()
            if len(p) >= 7:
                out.append((int(p[0]), (np.array(list(map(float, p[1:])), np.float32).reshape(-1, 2) * [w, h])))
    return out


def link_or_copy(a, b):
    try:
        os.link(a, b)
    except OSError:
        shutil.copy2(a, b)


def mask_to_poly(m):
    cs, _ = cv2.findContours(m, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    if not cs:
        return None
    c = max(cs, key=cv2.contourArea)
    c = cv2.approxPolyDP(c, 1.0, True).reshape(-1, 2)
    return c if len(c) >= 3 else None


def fmt(c, xy, w, h):
    return f"{c} " + " ".join(f"{x / w:.5f} {y / h:.5f}" for x, y in xy)


def make_plus(n_synth, rng):
    if DST.exists():
        shutil.rmtree(DST)
    for split in ("train", "valid", "test"):
        for sub in ("images", "labels"):
            (DST / split / sub).mkdir(parents=True)
            for f in (SRC / split / sub).iterdir():
                link_or_copy(f, DST / split / sub / f.name)
    (DST / "data.yaml").write_text(
        f"path: {DST.as_posix()}\ntrain: train/images\nval: valid/images\ntest: test/images\nnames:\n"
        + "".join(f"  {i}: {n}\n" for i, n in enumerate(NAMES)), encoding="utf-8")

    # how big real objects of each class are in our tiles (long side, px) -> TACO stickers get the same sizes
    sizes = {k: [] for k in NAMES}
    for lp in (SRC / "train" / "labels").glob("*.txt"):
        for c, xy in polys(lp, 640, 640):
            sizes[NAMES[c]].append(float((xy.max(0) - xy.min(0)).max()))
    stickers = {k: sorted((STICK / k).glob("*.png")) for k in TACO_MAP}
    train_imgs = sorted((SRC / "train" / "images").iterdir())
    added = {k: 0 for k in TACO_MAP}
    for i in range(n_synth):
        p = rng.choice(train_imgs)
        img = cv2.imread(str(p))
        h, w = img.shape[:2]
        objs = polys(SRC / "train" / "labels" / (p.stem + ".txt"), w, h)
        occ = np.zeros((h, w), np.uint8)
        for _, xy in objs:
            cv2.fillPoly(occ, [xy.astype(np.int32)], 255)
        occ = cv2.dilate(occ, np.ones((21, 21), np.uint8))
        lines = [fmt(c, xy, w, h) for c, xy in objs]
        for _ in range(rng.randint(1, 3)):
            cls = rng.choice(list(TACO_MAP))                      # class-balanced: each rare class equally often
            st = cv2.imread(str(rng.choice(stickers[cls])), cv2.IMREAD_UNCHANGED)
            st = np.ascontiguousarray(np.rot90(st, rng.randint(0, 3)))
            if rng.random() < 0.5:
                st = np.ascontiguousarray(st[:, ::-1])
            target = rng.choice(sizes[cls]) * rng.uniform(0.85, 1.15)
            s = target / max(st.shape[:2])
            st = cv2.resize(st, None, fx=s, fy=s, interpolation=cv2.INTER_AREA if s < 1 else cv2.INTER_LINEAR)
            sh, sw = st.shape[:2]
            if sh < 8 or sw < 8 or sh >= h - 2 or sw >= w - 2:
                continue
            for _try in range(40):
                y0, x0 = rng.randint(0, h - sh), rng.randint(0, w - sw)
                if occ[y0:y0 + sh, x0:x0 + sw].max() == 0:
                    break
            else:
                continue
            # look like a drone photo: slight blur, light matched a bit to the local sand
            rgb = cv2.GaussianBlur(st[:, :, :3], (0, 0), rng.uniform(0.4, 0.9)).astype(np.float32)
            alpha = cv2.GaussianBlur(st[:, :, 3], (3, 3), 0).astype(np.float32)[..., None] / 255.0
            roi = img[y0:y0 + sh, x0:x0 + sw].astype(np.float32)
            gain = (roi.mean() / max(rgb.mean(), 1.0)) ** 0.3 * rng.uniform(0.9, 1.1)
            img[y0:y0 + sh, x0:x0 + sw] = np.clip(rgb * gain * alpha + roi * (1 - alpha), 0, 255).astype(np.uint8)
            m = np.zeros((h, w), np.uint8)
            m[y0:y0 + sh, x0:x0 + sw] = (st[:, :, 3] > 127).astype(np.uint8) * 255
            xy = mask_to_poly(m)
            if xy is None:
                continue
            occ[max(0, y0 - 10):y0 + sh + 10, max(0, x0 - 10):x0 + sw + 10] = 255
            lines.append(fmt(NAMES.index(cls), xy, w, h))
            added[cls] += 1
        name = f"synth_{i:04d}_{p.stem}"
        cv2.imwrite(str(DST / "train" / "images" / f"{name}.jpg"), img, [cv2.IMWRITE_JPEG_QUALITY, 95])
        (DST / "train" / "labels" / f"{name}.txt").write_text("\n".join(lines) + "\n")
    print(f"honest_plus: {len(train_imgs)} own + {n_synth} synthetic training pictures; pasted objects: {added}")


# ----------------------------------------------------------------------------------------------- 3. BeachLitter
def make_bl_tiles(max_tiles, rng, tile=72):
    """BeachLitter mask values: 1 man-made litter, 2 background, 3 living, 4 sea, 5 natural litter,
    6 sky, 7 sand, 8 non-living."""
    if BLT.exists():
        shutil.rmtree(BLT)
    (BLT / "images").mkdir(parents=True)
    (BLT / "labels").mkdir(parents=True)
    cand = []
    for ip in sorted((BL / "images").iterdir()):
        mp = BL / "maskpngs" / (ip.stem + ".png")
        if not mp.exists():
            continue
        img = cv2.imread(str(ip))
        m = np.array(Image.open(mp))
        if m.shape[:2] != img.shape[:2]:
            m = cv2.resize(m, (img.shape[1], img.shape[0]), interpolation=cv2.INTER_NEAREST)
        h, w = m.shape
        got = []
        ys = list(range(h - tile, int(0.55 * h) - 1, -tile // 2))
        xs = list(range(0, w - tile + 1, tile // 2))
        spots = [(y, x) for y in ys for x in xs]
        rng.shuffle(spots)
        for y, x in spots:
            t = m[y:y + tile, x:x + tile]
            litter = (t == 1).astype(np.uint8)
            if litter.sum() < 20:
                continue
            if (t == 7).mean() < 0.75 or (t == 5).mean() > 0.03:      # mostly sand, almost no driftwood/seaweed
                continue
            n, lab, stats, _ = cv2.connectedComponentsWithStats(litter, connectivity=8)
            items, bad = [], False
            for j in range(1, n):
                bx, by, bw, bh, area = stats[j]
                if area < 6:                                          # 2x2-pixel speck: ignore
                    continue
                cut = bx == 0 or by == 0 or bx + bw == tile or by + bh == tile
                if cut or area > 0.3 * tile * tile:                   # item cut by the square's edge, or huge
                    bad = True
                    break
                xy = mask_to_poly((lab == j).astype(np.uint8) * 255)
                if xy is not None:
                    items.append(xy)
            if bad or not items:
                continue
            if any(abs(y - gy) < tile and abs(x - gx) < tile for gy, gx in got):   # no overlapping tiles
                continue
            got.append((y, x))
            cand.append((ip.stem, img[y:y + tile, x:x + tile].copy(), items))
            if len(got) >= 2:
                break
    rng.shuffle(cand)
    cand = cand[:max_tiles]
    n_obj = 0
    for k, (stem, im, items) in enumerate(cand):
        cv2.imwrite(str(BLT / "images" / f"bl_{stem}_{k}.jpg"), im, [cv2.IMWRITE_JPEG_QUALITY, 95])
        (BLT / "labels" / f"bl_{stem}_{k}.txt").write_text("\n".join(fmt(UNKNOWN, xy, tile, tile) for xy in items) + "\n")
        n_obj += len(items)
    print(f"BeachLitter tiles: {len(cand)} tiles with {n_obj} litter items (material unknown)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--synth", type=int, default=800, help="synthetic training pictures with TACO stickers")
    ap.add_argument("--bl-max", type=int, default=1500, help="max BeachLitter tiles")
    ap.add_argument("--only", choices=["stickers", "plus", "bl"], default=None)
    args = ap.parse_args()
    rng = random.Random(0)
    if args.only in (None, "stickers"):
        make_stickers()
    if args.only in (None, "plus"):
        make_plus(args.synth, rng)
    if args.only in (None, "bl"):
        make_bl_tiles(args.bl_max, rng)


if __name__ == "__main__":
    main()
