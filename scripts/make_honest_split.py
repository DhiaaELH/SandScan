"""
Build a leakage-free ("honest") train/valid/test split of TUN-MED-MAR-UAV-LITTER.

Why: the official split puts video frames taken a fraction of a second apart into
different piles, so the "final exam" (test) contains near-copies of "textbook" (train)
images. Here we keep whole stretches of video together.

How:
  1. Pool every ORIGINAL image (base1 train+valid+test), drop exact duplicates.
  2. Group images into blocks: video frames in blocks of BLOCK_FRAMES frames,
     DJI photos in blocks of BLOCK_DJI consecutive photo numbers, others in blocks of 20.
  3. Merge blocks that contain visually near-identical images (perceptual hash).
  4. Assign whole blocks to train/valid/test, trying many random arrangements and
     keeping the one whose class mix is closest to the overall mix.
  5. Safety gap: remove TRAIN images that are within GAP frames of a valid/test image.
  6. Copy images + labels to data/honest/<split>/{images,labels} and write data.yaml.

Usage:  python scripts/make_honest_split.py
"""
import collections, json, os, random, re, shutil, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "TUN-MED-MAR-UAV-LITTER" / "base non augmentée" / "base1"   # original images
OUT = ROOT / "data" / "honest"
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
RATIOS = {"train": 0.75, "valid": 0.15, "test": 0.10}
BLOCK_FRAMES = 300   # ~10 s of video at 30 fps
BLOCK_DJI = 20       # DJI photo numbers go up by 2, so ~10 consecutive photos
GAP_FRAMES = 45      # ~1.5 s safety gap
GAP_DJI = 4
PHASH_MAX_DIST = 6   # hamming distance (out of 64 bits) to call two images near-identical
TRIALS = 4000
SEED = 0


def parse(stem):
    m = re.match(r"frame_(\d+)_patch_(\d+)_(\d+)", stem)
    if m:
        return "frame", int(m[1])
    m = re.match(r"renamed_DJI_(\d+)_tile", stem)
    if m:
        return "dji", int(m[1])
    m = re.match(r"(\d+)$", stem)
    if m:
        return "num", int(m[1])
    return "misc", None


def block_of(kind, n, stem):
    if kind == "frame":
        return f"frame:{n // BLOCK_FRAMES}"
    if kind == "dji":
        return f"dji:{n // BLOCK_DJI}"
    if kind == "num":
        return f"num:{n // 20}"
    return f"misc:{stem}"


def main():
    # ---- 1. pool images -------------------------------------------------------
    items = {}  # stem -> dict
    dup = 0
    for split in ["train", "valid", "test"]:
        for img in sorted((SRC / split / "images").iterdir()):
            stem = img.name.split(".rf.")[0]
            stem = re.sub(r"_(jpg|jpeg|png)$", "", stem)
            if stem in items:
                dup += 1
                continue
            lab = SRC / split / "labels" / (img.stem + ".txt")
            lines = [l.split() for l in lab.read_text().splitlines() if l.strip()] if lab.exists() else []
            kind, n = parse(stem)
            items[stem] = dict(img=img, lab=lab, kind=kind, n=n,
                               cls=collections.Counter(int(l[0]) for l in lines),
                               block=block_of(kind, n, stem), orig_split=split)
    print(f"pooled {len(items)} unique images ({dup} duplicate file names removed)")

    # ---- 3. merge blocks containing near-identical images (union-find) --------
    parent = {}

    def find(x):
        parent.setdefault(x, x)
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a, b):
        parent[find(a)] = find(b)

    try:
        from PIL import Image
        import imagehash
        import numpy as np
        stems, bits = [], []
        for stem, it in items.items():
            with Image.open(it["img"]) as im:
                stems.append(stem)
                bits.append(imagehash.phash(im).hash.flatten())
        bits = np.array(bits, dtype=bool)
        merged = 0
        for i in range(len(stems) - 1):
            d = (bits[i + 1:] != bits[i]).sum(1)
            for j in np.nonzero(d <= PHASH_MAX_DIST)[0] + i + 1:
                a, b = items[stems[i]]["block"], items[stems[j]]["block"]
                if find(a) != find(b):
                    union(a, b)
                    merged += 1
        print(f"perceptual-hash check: merged {merged} block pairs that shared near-identical images")
    except ImportError:
        print("WARNING: Pillow/imagehash not installed, skipping near-duplicate check")

    groups = collections.defaultdict(list)
    for stem, it in items.items():
        groups[find(it["block"])].append(stem)
    print(f"{len(groups)} independent groups")

    # ---- 4. assign groups to splits -------------------------------------------
    total_cls = collections.Counter()
    for it in items.values():
        total_cls.update(it["cls"])
    total_imgs = len(items)
    gkeys = sorted(groups)
    gcls = {g: sum((items[s]["cls"] for s in groups[g]), collections.Counter()) for g in gkeys}

    def score(assign):
        sc = 0.0
        for sp, r in RATIOS.items():
            gs = [g for g in gkeys if assign[g] == sp]
            n = sum(len(groups[g]) for g in gs)
            sc += 4 * abs(n / total_imgs - r) / r          # right size
            c = sum((gcls[g] for g in gs), collections.Counter())
            for k in range(len(NAMES)):                     # every class represented fairly
                sc += abs(c[k] / max(1, total_cls[k]) - r) / r
        return sc

    rng = random.Random(SEED)
    best, best_sc = None, 1e9
    for _ in range(TRIALS):
        order = gkeys[:]
        rng.shuffle(order)
        assign, filled = {}, collections.Counter()
        for g in order:
            # put group where we are furthest below target
            sp = min(RATIOS, key=lambda s: filled[s] / (RATIOS[s] * total_imgs))
            assign[g] = sp
            filled[sp] += len(groups[g])
        sc = score(assign)
        if sc < best_sc:
            best, best_sc = assign, sc

    split_of = {s: best[find(it["block"])] for s, it in items.items()}

    # ---- 5. safety gap ----------------------------------------------------------
    eval_pos = collections.defaultdict(list)
    for s, it in items.items():
        if split_of[s] != "train" and it["n"] is not None:
            eval_pos[it["kind"]].append(it["n"])
    dropped = 0
    for s, it in list(items.items()):
        if split_of[s] == "train" and it["n"] is not None:
            gap = GAP_FRAMES if it["kind"] == "frame" else GAP_DJI if it["kind"] == "dji" else 2
            if any(abs(it["n"] - p) <= gap for p in eval_pos[it["kind"]]):
                split_of[s] = None
                dropped += 1
    print(f"safety gap: dropped {dropped} training images that were too close to valid/test images")

    # ---- 6. write -----------------------------------------------------------------
    if OUT.exists():
        shutil.rmtree(OUT)
    report = {}
    for sp in RATIOS:
        (OUT / sp / "images").mkdir(parents=True)
        (OUT / sp / "labels").mkdir(parents=True)
        stems = [s for s in items if split_of[s] == sp]
        c = collections.Counter()
        for s in stems:
            it = items[s]
            shutil.copy2(it["img"], OUT / sp / "images" / (s + it["img"].suffix))
            dst = OUT / sp / "labels" / (s + ".txt")
            if it["lab"].exists():
                shutil.copy2(it["lab"], dst)
            else:
                dst.write_text("")
            c.update(it["cls"])
        report[sp] = {"images": len(stems), "objects": sum(c.values()),
                      "per_class": {NAMES[k]: c[k] for k in range(len(NAMES))}}
    def yaml_for(folder):
        return (f"path: {folder.as_posix()}\ntrain: train/images\nval: valid/images\ntest: test/images\n"
                + "names:\n" + "".join(f"  {i}: {n}\n" for i, n in enumerate(NAMES)))

    (OUT / "data.yaml").write_text(yaml_for(OUT), encoding="utf-8")
    (OUT / "split_report.json").write_text(json.dumps(report, indent=2), encoding="utf-8")

    # Copy of the official split in an accent-free folder (Ultralytics mangles "augmentée"),
    # with the class-name typo "Cardboar" fixed.
    off = ROOT / "data" / "official"
    for sp in RATIOS:
        for sub in ["images", "labels"]:
            dst = off / sp / sub
            if not dst.exists():
                shutil.copytree(SRC / sp / sub, dst, ignore=shutil.ignore_patterns("*.cache"))
    (off / "data.yaml").write_text(yaml_for(off), encoding="utf-8")

    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    sys.exit(main())
