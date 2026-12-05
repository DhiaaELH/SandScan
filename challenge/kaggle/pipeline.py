"""
Coastal-FoundationSeg (GREENATHON 1.0): the whole training pipeline, run on Kaggle (GPU T4 x2).

  python pipeline.py run main     # data prep + YOLO26n-seg baseline x3 seeds + SAM 2 teacher masks x3 seeds + export
  python pipeline.py run extra    # data prep + RF-DETR-Seg Nano (DINOv2) + YOLO11n-seg + "no balancing" ablation
  python pipeline.py run smoke --src <local YOLO dataset>   # tiny local test on CPU (a few pictures, 1 epoch)

What it does (one part of the grading grid each):
  P1  download Roboflow v1 (YOLO polygons + COCO), class statistics, MANDATORY balancing (repeat-factor
      oversampling of pictures with rare classes + copy-paste), visual mask check, near-duplicate check
      test <-> train (rotated / noisy copies) -> "test_clean" = test pictures with no copy in train/valid.
  P2  baseline: YOLO26n-seg trained on the balanced data, original human masks, no foundation model.
  P3  contribution: SAM 2.1 (foundation model) as a teacher re-draws every training mask from its box;
      the new mask is kept only when it agrees with the human one (IoU >= 0.5). Valid/test stay human.
      Extra: RF-DETR-Seg Nano = DINOv2 foundation backbone (plan "extra"). 3 seeds, ablation.
  P4  test: COCO mask mAP50-95 (pycocotools) + mIoU, on test and test_clean; predictions in COCO JSON (RLE).
  P5  export ONNX / TFLite int8 / NCNN, accuracy after quantization, params + GFLOPs.
Two jobs run at the same time, one per GPU. Every job writes out/runs/<job>/metrics.json.
"""
import gzip
import json
import math
import os
import random
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

SCRIPT = Path(__file__).resolve()
T0 = time.time()
KAGGLE = Path("/kaggle/working").exists()
WORK = Path("/kaggle/working") if KAGGLE else SCRIPT.parent / "_local"
OUT = WORK / "out"
DATA = Path("/tmp/coastal") if KAGGLE else WORK / "data"
RAW = DATA / "raw"
WS = "anas-aouadi-28tuc"
PROJ = "tunisian-mediterranean-coastal-marine-litter-trash-dataset-drone-based-real-world-images"
ULTRA = "ultralytics==8.4.226"     # same version as the laptop / simulation helper
RFDETR = "rfdetr[train,onnx]==1.13.0"

TRAIN_H = 1.8          # hours per YOLO training (Ultralytics adapts the epochs to fit)
RFDETR_EPOCHS = 30
RFDETR_CAP_H = 3.6     # hard stop for the RF-DETR training (best checkpoint is kept)
BUDGET_H = 11.0        # Kaggle stops a session at 12 h
SEEDS = [0, 1, 2]

PLANS = {
    "main": {0: [f"y26_base_s{s}" for s in SEEDS],
             1: ["sam_refine"] + [f"y26_sam_s{s}" for s in SEEDS],
             "after": ["export_best"]},
    "extra": {0: ["rfdetr_n_s0", "rfdetr_eval_s0"],
              1: ["y11_base_s0", "y26_nobal_s0"],
              "after": ["export_rfdetr"]},
    "smoke": {0: ["y26_base_s0"], 1: ["sam_refine", "y26_sam_s0"], "after": ["export_best"]},
}
SMOKE = False


def log(*a):
    print(f"[{(time.time() - T0) / 3600:5.2f} h]", *a, flush=True)


def sh(cmd, **kw):
    log("$", cmd if isinstance(cmd, str) else " ".join(map(str, cmd)))
    return subprocess.run(cmd, shell=isinstance(cmd, str), **kw)


def wjson(p, obj):
    p = Path(p)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(obj, indent=1, default=float))


def rjson(p):
    return json.loads(Path(p).read_text())


# ============================================================================================ P1: data
def find_key():
    for p in list(Path("/kaggle/input").rglob("roboflow_key*")) if KAGGLE else []:
        return p.read_text().strip()
    p = Path.home() / ".roboflow_key"
    return p.read_text().strip() if p.exists() else None


def download(src=None):
    if (RAW / "yolo" / "data.yaml").exists():
        return
    if src:   # local smoke test: a small copy of a local YOLO dataset
        for split, n in (("train", 40), ("valid", 10), ("test", 12)):
            imgs = sorted((Path(src) / split / "images").glob("*.jpg"))[:n]
            for d in ("images", "labels"):
                (RAW / "yolo" / split / d).mkdir(parents=True, exist_ok=True)
            for im in imgs:
                shutil.copy(im, RAW / "yolo" / split / "images" / im.name)
                lb = Path(src) / split / "labels" / (im.stem + ".txt")
                if lb.exists():
                    shutil.copy(lb, RAW / "yolo" / split / "labels" / lb.name)
        shutil.copy(Path(src) / "data.yaml", RAW / "yolo" / "data.yaml")
        return
    from roboflow import Roboflow
    ver = Roboflow(api_key=find_key()).workspace(WS).project(PROJ).version(1)
    ver.download("yolov11", location=str(RAW / "yolo"), overwrite=True)
    try:
        ver.download("coco-segmentation", location=str(RAW / "coco"), overwrite=True)
    except Exception as e:
        log("COCO export failed (ground truth will be built from the YOLO labels):", e)


def class_names():
    import yaml
    return list(yaml.safe_load((RAW / "yolo" / "data.yaml").read_text())["names"])


def read_label(p):
    """-> list of (class, polygon Nx2 normalised)"""
    import numpy as np
    out = []
    if Path(p).exists():
        for line in Path(p).read_text().splitlines():
            v = line.split()
            if len(v) >= 7:
                out.append((int(v[0]), np.array(v[1:], dtype=np.float32).reshape(-1, 2)))
    return out


def write_label(p, objs):
    Path(p).write_text("".join(f"{c} " + " ".join(f"{x:.6f}" for x in poly.reshape(-1)) + "\n" for c, poly in objs))


def split_images(split, root=None):
    root = root or RAW / "yolo"
    return sorted(p for p in (root / split / "images").iterdir() if p.suffix.lower() in (".jpg", ".jpeg", ".png"))


def label_of(img):
    return img.parent.parent / "labels" / (img.stem + ".txt")


def poly_area(poly):
    x, y = poly[:, 0], poly[:, 1]
    return 0.5 * abs(float((x * (list(y[1:]) + [y[0]])).sum() - (y * (list(x[1:]) + [x[0]])).sum()))


def stats_of(imgs, names, label_dir=None):
    import numpy as np
    inst = {n: 0 for n in names}
    with_c = {n: 0 for n in names}
    areas = []
    for im in imgs:
        objs = read_label(label_dir / (im.stem + ".txt") if label_dir else label_of(im))
        for c in {c for c, _ in objs}:
            with_c[names[c]] += 1
        for c, poly in objs:
            inst[names[c]] += 1
            areas.append(poly_area(poly))
    a = np.array(areas) if areas else np.zeros(1)
    return {"images": len(imgs), "instances": inst, "images_with_class": with_c,
            "objects": int(sum(inst.values())),
            "object_area_pct_quantiles": {q: float(np.quantile(a, q / 100) * 100) for q in (10, 25, 50, 75, 90)}}


def dhash(img_gray):
    import cv2
    import numpy as np
    s = cv2.resize(img_gray, (9, 8), interpolation=cv2.INTER_AREA)
    bits = (s[:, 1:] > s[:, :-1]).reshape(-1)
    return int(np.packbits(bits).view(">u8")[0])


def near_duplicates(names):
    """test pictures that have a (rotated / flipped / noisy) copy in train or valid."""
    import cv2
    import numpy as np
    lut = np.array([bin(i).count("1") for i in range(256)], dtype=np.uint8)

    def h8(p):   # hashes of the 8 rotations / flips
        g = cv2.imread(str(p), cv2.IMREAD_GRAYSCALE)
        out = []
        for k in range(4):
            r = np.rot90(g, k)
            out += [dhash(r), dhash(np.fliplr(r))]
        return out

    ref = [(p, h8(p)[0]) for s in ("train", "valid") for p in split_images(s)]
    ref_h = np.array([h for _, h in ref], dtype=np.uint64)
    dup, clean, best = {}, [], []
    for p in split_images("test"):
        d = min(int(lut[(ref_h ^ np.uint64(h)).view(np.uint8)].reshape(-1, 8).sum(1).min()) for h in h8(p))
        best.append(d)
        if d <= 6:
            dup[p.name] = d
        else:
            clean.append(p.name)
    return clean, dup, best


def balance(names, src_label_dir, dst, seed=0):
    """Repeat-factor oversampling (LVIS style): a picture is repeated r = max over its classes of
    clip(sqrt(f_max / f_c), 1, 4) times, f_c = share of training pictures that contain class c."""
    import numpy as np
    rng = np.random.default_rng(seed)
    imgs = split_images("train")
    labels = {im: read_label(src_label_dir / (im.stem + ".txt")) for im in imgs}
    f = np.array([sum(any(c == k for c, _ in labels[im]) for im in imgs) for k in range(len(names))], float)
    f = np.maximum(f / max(len(imgs), 1), 1e-6)
    r_c = np.clip(np.sqrt(f.max() / f), 1, 4)
    if dst.exists():
        shutil.rmtree(dst)
    for s in ("train", "valid", "test"):
        for d in ("images", "labels"):
            (dst / s / d).mkdir(parents=True)
    n_out = 0
    for im in imgs:
        cls = {c for c, _ in labels[im]}
        r = max([r_c[c] for c in cls], default=1.0)
        k = int(r) + (1 if rng.random() < r - int(r) else 0)
        for j in range(k):
            name = im.stem if j == 0 else f"{im.stem}__r{j}"
            link(im, dst / "train" / "images" / (name + im.suffix))
            write_label(dst / "train" / "labels" / (name + ".txt"), labels[im])
            n_out += 1
    for s in ("valid", "test"):   # never balanced, never changed: human ground truth
        for im in split_images(s):
            link(im, dst / s / "images" / im.name)
            if label_of(im).exists():
                link(label_of(im), dst / s / "labels" / label_of(im).name)
    write_yaml(dst, names)
    return {"repeat_factor_per_class": dict(zip(names, map(float, r_c))), "train_images_after": n_out}


def link(src, dst):
    try:
        os.symlink(src, dst)
    except OSError:
        shutil.copy(src, dst)


def write_yaml(root, names):
    import yaml
    (root / "data.yaml").write_text(yaml.safe_dump({
        "path": str(root), "train": "train/images", "val": "valid/images", "test": "test/images",
        "nc": len(names), "names": names}, sort_keys=False))


def raw_plain(names):
    """same layout without balancing (for the ablation)"""
    dst = DATA / "plain"
    if not dst.exists():
        for s in ("train", "valid", "test"):
            for d in ("images", "labels"):
                (dst / s / d).mkdir(parents=True)
            for im in split_images(s):
                link(im, dst / s / "images" / im.name)
                if label_of(im).exists():
                    link(label_of(im), dst / s / "labels" / label_of(im).name)
        write_yaml(dst, names)
    return dst


def mask_grid(names, path, label_dir=None, title="", n=12, seed=0):
    import cv2
    import numpy as np
    rng = random.Random(seed)
    imgs = split_images("train")
    imgs = rng.sample(imgs, min(n, len(imgs)))
    cols = np.array([[255, 128, 0], [0, 183, 235], [0, 255, 206], [254, 0, 86], [255, 255, 0], [134, 34, 255],
                     [199, 252, 0]], np.uint8)
    tiles = []
    for im in imgs:
        a = cv2.imread(str(im))
        a = cv2.resize(a, (320, 320))
        over = a.copy()
        for c, poly in read_label(label_dir / (im.stem + ".txt") if label_dir else label_of(im)):
            pts = (poly * 320).astype(np.int32)
            cv2.fillPoly(over, [pts], cols[c % 7].tolist()[::-1])
            cv2.polylines(a, [pts], True, cols[c % 7].tolist()[::-1], 1)
            cv2.putText(a, names[c][:5], tuple(pts[0]), cv2.FONT_HERSHEY_SIMPLEX, 0.4, (255, 255, 255), 1)
        tiles.append(cv2.addWeighted(over, 0.35, a, 0.65, 0))
    while len(tiles) % 4:
        tiles.append(np.zeros_like(tiles[0]))
    grid = np.vstack([np.hstack(tiles[i:i + 4]) for i in range(0, len(tiles), 4)])
    if title:
        cv2.putText(grid, title, (8, 22), cv2.FONT_HERSHEY_SIMPLEX, 0.7, (255, 255, 255), 2)
    path.parent.mkdir(parents=True, exist_ok=True)
    cv2.imwrite(str(path), grid)


def plot_balance(st, path):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    names = list(st["train_before"]["instances"])
    x = range(len(names))
    fig, ax = plt.subplots(figsize=(9, 4))
    b = [st["train_before"]["instances"][n] for n in names]
    a = [st["train_after"]["instances"][n] for n in names]
    ax.bar([i - 0.2 for i in x], b, 0.4, label="train before balancing")
    ax.bar([i + 0.2 for i in x], a, 0.4, label="train after balancing")
    ax.set_xticks(list(x), names)
    ax.set_ylabel("objects")
    ax.set_title("Objects per class (valid/test unchanged)")
    ax.legend()
    fig.tight_layout()
    fig.savefig(path, dpi=120)


def gt_coco(names):
    """COCO ground truth for test: the official Roboflow COCO export when the file names match,
    otherwise built from the YOLO polygons (same polygons). Returns the path + image/category maps."""
    out = DATA / "gt_test.json"
    test_imgs = split_images("test")
    cj = RAW / "coco" / "test" / "_annotations.coco.json"
    if cj.exists():
        g = rjson(cj)
        by_name = {i["file_name"]: i["id"] for i in g["images"]}
        cat = {c["name"]: c["id"] for c in g["categories"]}
        if all(p.name in by_name for p in test_imgs) and all(n in cat for n in names):
            wjson(out, g)
            return out, {p.name: by_name[p.name] for p in test_imgs}, [cat[n] for n in names], "roboflow-coco"
        log("COCO export does not match the YOLO export, building ground truth from YOLO polygons")
    import cv2
    import numpy as np
    images, anns = [], []
    for i, p in enumerate(test_imgs):
        h, w = cv2.imread(str(p)).shape[:2]
        images.append({"id": i, "file_name": p.name, "width": w, "height": h})
        for c, poly in read_label(label_of(p)):
            pts = poly * [w, h]
            x0, y0 = pts.min(0)
            x1, y1 = pts.max(0)
            anns.append({"id": len(anns) + 1, "image_id": i, "category_id": c + 1, "iscrowd": 0,
                         "segmentation": [pts.reshape(-1).tolist()], "area": poly_area(pts),
                         "bbox": [float(x0), float(y0), float(x1 - x0), float(y1 - y0)]})
    wjson(out, {"images": images, "annotations": anns,
                "categories": [{"id": k + 1, "name": n} for k, n in enumerate(names)]})
    return out, {p.name: i for i, p in enumerate(test_imgs)}, [k + 1 for k in range(len(names))], "from-yolo"


def prep(src=None):
    done = DATA / "prep_done.json"
    if done.exists():
        return rjson(done)
    download(src)
    names = class_names()
    st = {"classes": names}
    for s in ("train", "valid", "test"):
        st[s] = stats_of(split_images(s), names)
    log("dataset:", {s: st[s]["images"] for s in ("train", "valid", "test")}, st["train"]["instances"])
    clean, dup, best = near_duplicates(names)
    st["test_clean"] = {"images": len(clean), "near_duplicates_of_train_or_valid": len(dup),
                        "rule": "dHash over 8 rotations/flips, Hamming <= 6 (of 64)"}
    log("test pictures with a copy in train/valid:", len(dup), "| clean:", len(clean))
    st["balancing"] = balance(names, RAW / "yolo" / "train" / "labels", DATA / "balanced")
    st["train_before"] = st["train"]
    st["train_after"] = stats_of(split_images("train", DATA / "balanced"), names)
    gt, img_ids, cat_ids, gt_src = gt_coco(names)
    meta = {"names": names, "img_ids": img_ids, "cat_ids": cat_ids, "gt": str(gt), "gt_source": gt_src,
            "test_clean": clean, "test_dups": dup}
    wjson(DATA / "meta.json", meta)
    wjson(OUT / "data" / "stats.json", st)
    wjson(OUT / "data" / "test_split.json", {"clean": clean, "near_duplicates": dup})
    plot_balance(st, OUT / "data" / "class_balance.png")
    mask_grid(names, OUT / "data" / "mask_check_train.png", title="human masks (train)")
    wjson(done, st)
    return st


# ============================================================================================ SAM 2 teacher
def sam_refine():
    import cv2
    import numpy as np
    from ultralytics import SAM
    names = rjson(DATA / "meta.json")["names"]
    dst = DATA / "sam_labels"
    dst.mkdir(parents=True, exist_ok=True)
    sam = SAM("mobile_sam.pt" if SMOKE else "sam2.1_b.pt")
    kept = tot = 0
    ious, per_cls = [], {n: [0, 0] for n in names}
    t = time.time()
    imgs = split_images("train")
    for i, im in enumerate(imgs):
        objs = read_label(label_of(im))
        if not objs:
            write_label(dst / (im.stem + ".txt"), objs)
            continue
        img = cv2.imread(str(im))
        h, w = img.shape[:2]
        boxes = []
        for _, poly in objs:
            p = poly * [w, h]
            x0, y0 = p.min(0) - 2
            x1, y1 = p.max(0) + 2
            boxes.append([max(0, x0), max(0, y0), min(w - 1, x1), min(h - 1, y1)])
        try:
            r = sam(img, bboxes=boxes, verbose=False)[0]
            masks = r.masks.data.cpu().numpy() > 0.5 if r.masks is not None else np.zeros((0, h, w), bool)
        except Exception as e:
            log("SAM failed on", im.name, e)
            masks = np.zeros((0, h, w), bool)
        new = []
        for j, (c, poly) in enumerate(objs):
            tot += 1
            per_cls[names[c]][1] += 1
            human = np.zeros((h, w), np.uint8)
            cv2.fillPoly(human, [(poly * [w, h]).astype(np.int32)], 1)
            keep = (c, poly)
            if j < len(masks):
                m = masks[j]
                if m.shape != (h, w):
                    m = cv2.resize(m.astype(np.uint8), (w, h), interpolation=cv2.INTER_NEAREST) > 0
                inter = np.logical_and(m, human).sum()
                union = np.logical_or(m, human).sum()
                iou = inter / union if union else 0.0
                ious.append(iou)
                if iou >= 0.5:
                    cs, _ = cv2.findContours(m.astype(np.uint8), cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
                    if cs:
                        cnt = cv2.approxPolyDP(max(cs, key=cv2.contourArea), 0.8, True).reshape(-1, 2)
                        if len(cnt) >= 3:
                            keep = (c, (cnt / [w, h]).astype(np.float32))
                            kept += 1
                            per_cls[names[c]][0] += 1
            new.append(keep)
        write_label(dst / (im.stem + ".txt"), new)
        if i % 500 == 0:
            log(f"SAM {i}/{len(imgs)} pictures, {time.time() - t:.0f} s")
    st = {"objects": tot, "sam_masks_kept": kept, "kept_pct": 100 * kept / max(tot, 1),
          "iou_sam_vs_human_median": float(np.median(ious)) if ious else None,
          "iou_sam_vs_human_mean": float(np.mean(ious)) if ious else None,
          "kept_per_class": {k: f"{a}/{b}" for k, (a, b) in per_cls.items()},
          "seconds": time.time() - t, "teacher": "mobile_sam" if SMOKE else "sam2.1_b"}
    wjson(OUT / "data" / "sam_refine.json", st)
    log("SAM teacher:", st)
    st2 = balance(names, dst, DATA / "balanced_sam")   # same seed -> same repeats as the baseline
    mask_grid(names, OUT / "data" / "mask_check_sam.png", label_dir=dst, title="SAM 2 teacher masks (train)")
    return st2


# ============================================================================================ evaluation
def coco_eval(preds, meta, img_names=None):
    from pycocotools.coco import COCO
    from pycocotools.cocoeval import COCOeval
    import contextlib
    import io
    gt = COCO(meta["gt"])
    ids = [meta["img_ids"][n] for n in (img_names or meta["img_ids"])]
    res = {}
    for kind in ("segm", "bbox"):
        p = [d for d in preds if d["image_id"] in set(ids)]
        if not p:
            res[kind] = {"mAP50_95": 0.0, "mAP50": 0.0}
            continue
        with contextlib.redirect_stdout(io.StringIO()):
            dt = gt.loadRes(p)
            e = COCOeval(gt, dt, kind)
            e.params.imgIds = ids
            e.params.maxDets = [1, 10, 100]
            e.evaluate()
            e.accumulate()
            e.summarize()
        res[kind] = {"mAP50_95": float(e.stats[0]), "mAP50": float(e.stats[1]), "mAP75": float(e.stats[2]),
                     "mAP_small": float(e.stats[3]), "mAP_medium": float(e.stats[4]), "mAP_large": float(e.stats[5])}
        if kind == "segm":   # per class mask mAP50-95
            pc = {}
            for k, cid in enumerate(e.params.catIds):
                pr = e.eval["precision"][:, :, k, 0, 2]
                pc[cid] = float(pr[pr > -1].mean()) if (pr > -1).any() else None
            name_of = {c: n for n, c in zip(meta["names"], meta["cat_ids"])}
            res[kind]["per_class"] = {name_of.get(c, str(c)): v for c, v in pc.items() if c in name_of}
    return res


def miou(sem_pred, sem_gt, n):
    import numpy as np
    inter = np.zeros(n + 1)
    union = np.zeros(n + 1)
    for p, g in zip(sem_pred, sem_gt):
        for k in range(n + 1):
            a, b = p == k, g == k
            inter[k] += np.logical_and(a, b).sum()
            union[k] += np.logical_or(a, b).sum()
    iou = inter / np.maximum(union, 1)
    return {"mIoU_classes": float(iou[1:].mean()), "IoU_background": float(iou[0]),
            "IoU_per_class": [float(v) for v in iou[1:]]}


def evaluate(predict_fn, job_dir, tag=""):
    """predict_fn(list of paths) -> list of (masks NxHxW bool, classes N, scores N, boxes Nx4 xyxy)."""
    import cv2
    import numpy as np
    from pycocotools import mask as mu
    meta = rjson(DATA / "meta.json")
    names = meta["names"]
    imgs = split_images("test")
    preds, sem_p, sem_g = [], [], []
    t = time.time()
    for i in range(0, len(imgs), 16):
        batch = imgs[i:i + 16]
        for p, (masks, cls, scores, boxes) in zip(batch, predict_fn(batch)):
            iid = meta["img_ids"][p.name]
            h, w = cv2.imread(str(p)).shape[:2]
            sp = np.zeros((h, w), np.uint8)
            for m, c, s, b in sorted(zip(masks, cls, scores, boxes), key=lambda z: z[2]):
                if m.shape != (h, w):
                    m = cv2.resize(m.astype(np.uint8), (w, h), interpolation=cv2.INTER_NEAREST) > 0
                rle = mu.encode(np.asfortranarray(m.astype(np.uint8)))
                rle["counts"] = rle["counts"].decode()
                x0, y0, x1, y1 = [float(v) for v in b]
                preds.append({"image_id": iid, "category_id": meta["cat_ids"][int(c)], "score": round(float(s), 5),
                              "segmentation": rle, "bbox": [round(x0, 2), round(y0, 2), round(x1 - x0, 2), round(y1 - y0, 2)]})
                if s >= 0.25:
                    sp[m] = int(c) + 1
            sg = np.zeros((h, w), np.uint8)
            for c, poly in read_label(label_of(p)):
                cv2.fillPoly(sg, [(poly * [w, h]).astype(np.int32)], int(c) + 1)
            sem_p.append(sp)
            sem_g.append(sg)
    ms_per_img = 1000 * (time.time() - t) / max(len(imgs), 1)
    res = {"test": coco_eval(preds, meta), "test_clean": coco_eval(preds, meta, meta["test_clean"]) if meta["test_clean"] else None,
           "test_miou": miou(sem_p, sem_g, len(names)), "eval_ms_per_image_incl_io": ms_per_img,
           "gt_source": meta["gt_source"], "n_test": len(imgs), "n_test_clean": len(meta["test_clean"])}
    with gzip.open(job_dir / f"predictions_test{tag}.json.gz", "wt") as f:
        json.dump(preds, f)
    return res


# ============================================================================================ jobs
def job_dataset(job):
    if "_sam_" in job:
        return DATA / "balanced_sam"
    if "_nobal_" in job:
        return raw_plain(rjson(DATA / "meta.json")["names"])
    return DATA / "balanced"


def yolo_job(job, hours):
    import numpy as np
    from ultralytics import YOLO
    seed = int(job.rsplit("_s", 1)[1])
    arch = {"y26": "yolo26n-seg.pt", "y11": "yolo11n-seg.pt"}[job.split("_")[0]]
    data = job_dataset(job) / "data.yaml"
    run = OUT / "runs" / job
    t = time.time()
    model = YOLO(arch)
    kw = dict(data=str(data), imgsz=640, batch=32 if KAGGLE else 4, workers=2 if KAGGLE else 0, seed=seed,
              project=str(OUT / "runs"), name=job, exist_ok=True, patience=1000, plots=True,
              degrees=90, flipud=0.5, fliplr=0.5, copy_paste=0.3, cos_lr=True, deterministic=False)
    if SMOKE:
        kw.update(epochs=1, fraction=1.0, device="cpu", batch=4, imgsz=320)
    else:
        kw.update(time=hours, epochs=300)
    model.train(**kw)
    train_s = time.time() - t
    best = run / "weights" / "best.pt"
    (run / "weights" / "last.pt").unlink(missing_ok=True)
    m = YOLO(str(best))
    dev = "cpu" if SMOKE else 0
    vtest = m.val(data=str(DATA / "balanced" / "data.yaml"), split="test", imgsz=kw["imgsz"], batch=16, conf=0.001,
                  device=dev, plots=False, project=str(run), name="val_test", exist_ok=True)
    vval = m.val(data=str(DATA / "balanced" / "data.yaml"), split="val", imgsz=kw["imgsz"], batch=16, conf=0.001,
                 device=dev, plots=False, project=str(run), name="val_valid", exist_ok=True)

    def predict(paths):
        out = []
        for r in m.predict([str(p) for p in paths], imgsz=kw["imgsz"], conf=0.001, iou=0.7, max_det=100,
                           retina_masks=True, device=dev, verbose=False):
            if r.masks is None or len(r.boxes) == 0:
                out.append((np.zeros((0, *r.orig_shape), bool), [], [], []))
                continue
            out.append((r.masks.data.cpu().numpy() > 0.5, r.boxes.cls.cpu().numpy().astype(int),
                        r.boxes.conf.cpu().numpy(), r.boxes.xyxy.cpu().numpy()))
        return out

    res = evaluate(predict, run)
    try:
        info = m.info(verbose=False)
        params, gflops = int(info[1]), float(info[3])
    except Exception:
        params = gflops = None
    met = {"job": job, "arch": arch, "seed": seed, "data": str(data), "train_hours": train_s / 3600,
           "epochs_done": len(open(run / "results.csv").read().splitlines()) - 1 if (run / "results.csv").exists() else None,
           "params": params, "GFLOPs_640": gflops,
           "ultra_valid": {"mask_mAP50_95": float(vval.seg.map), "mask_mAP50": float(vval.seg.map50),
                           "box_mAP50_95": float(vval.box.map)},
           "ultra_test": {"mask_mAP50_95": float(vtest.seg.map), "mask_mAP50": float(vtest.seg.map50),
                          "box_mAP50_95": float(vtest.box.map)},
           **res}
    wjson(run / "metrics.json", met)
    log(job, "done: valid mask mAP50-95", met["ultra_valid"]["mask_mAP50_95"], "| test (COCO)", res["test"]["segm"]["mAP50_95"])


def rfdetr_train(job):
    from rfdetr import RFDETRSegNano
    seed = int(job.rsplit("_s", 1)[1])
    run = OUT / "runs" / job
    run.mkdir(parents=True, exist_ok=True)
    model = RFDETRSegNano(resolution=480)
    model.train(dataset_dir=str(DATA / "balanced"), epochs=1 if SMOKE else RFDETR_EPOCHS, batch_size=8,
                grad_accum_steps=2, output_dir=str(run), seed=seed, num_workers=2, early_stopping=False,
                tensorboard=False, progress_bar=None, checkpoint_interval=5)


def rfdetr_best(run):
    for pat in ("checkpoint_best_total.pth", "checkpoint_best_ema.pth", "checkpoint_best_regular.pth", "*best*.pth",
                "*.pth", "*.ckpt"):
        c = sorted(run.rglob(pat), key=lambda p: p.stat().st_mtime)
        if c:
            return c[-1]
    return None


def rfdetr_eval(job):
    import numpy as np
    from rfdetr import RFDETRSegNano
    from PIL import Image
    run = OUT / "runs" / job.replace("rfdetr_eval", "rfdetr_n")
    ck = rfdetr_best(run)
    if ck is None:
        raise RuntimeError(f"no RF-DETR checkpoint in {run}")
    log("RF-DETR checkpoint:", ck)
    model = RFDETRSegNano.from_checkpoint(str(ck))
    names = rjson(DATA / "meta.json")["names"]

    def predict(paths):
        dets = model.predict([Image.open(p).convert("RGB") for p in paths], threshold=0.01)
        if not isinstance(dets, list):
            dets = [dets]
        out = []
        for d in dets:
            if d.mask is None or len(d) == 0:
                out.append((np.zeros((0, 1, 1), bool), [], [], []))
                continue
            out.append((d.mask.astype(bool), np.asarray(d.class_id).astype(int) % len(names),
                        np.asarray(d.confidence), np.asarray(d.xyxy)))
        return out

    res = evaluate(predict, run)
    params = sum(p.numel() for p in model.model.model.parameters()) if hasattr(model.model, "model") else None
    gfl = None
    try:
        import torch
        from torch.utils.flop_counter import FlopCounterMode
        net = model.model.model.eval()
        x = torch.zeros(1, 3, 480, 480, device=next(net.parameters()).device)
        with FlopCounterMode(display=False) as fc, torch.no_grad():
            net(x)
        gfl = fc.get_total_flops() / 2e9   # multiply-adds -> GFLOPs like Ultralytics (MACs x 2 / 2)
    except Exception as e:
        log("RF-DETR FLOPs failed:", e)
    met = {"job": job, "arch": "rf-detr-seg-nano (DINOv2 backbone) 480px", "seed": int(job.rsplit("_s", 1)[1]),
           "checkpoint": str(ck), "params": params, "GFLOPs_480": gfl, **res}
    wjson(run / "metrics.json", met)
    log(job, "done: test mask mAP50-95 (COCO)", res["test"]["segm"]["mAP50_95"])


def export_best():
    """export the best main-plan model (chosen on VALID, never on test) + accuracy after quantization."""
    from ultralytics import YOLO
    runs = [rjson(p) for p in (OUT / "runs").glob("*/metrics.json") if "ultra_valid" in rjson(p)]
    if not runs:
        return
    best = max(runs, key=lambda r: r["ultra_valid"]["mask_mAP50_95"])
    run = OUT / "runs" / best["job"]
    w = run / "weights" / "best.pt"
    ex = {"chosen_on_valid": best["job"]}
    yaml_ = str(DATA / "balanced" / "data.yaml")
    imgsz = 320 if SMOKE else 640
    for fmt, kw in (("onnx", dict(simplify=True)), ("tflite", dict(int8=True, data=yaml_)), ("ncnn", {})):
        try:
            t = time.time()
            p = YOLO(str(w)).export(format=fmt, imgsz=imgsz, **kw)
            ex[fmt] = {"file": str(p), "export_s": time.time() - t}
            log("exported", fmt, p)
        except Exception as e:
            ex[fmt] = {"error": repr(e)[:500]}
            log("export", fmt, "failed:", e)
    for fmt in ("onnx", "tflite"):
        f = ex.get(fmt, {}).get("file")
        if not f:
            continue
        try:
            v = YOLO(f, task="segment").val(data=yaml_, split="test", imgsz=imgsz, batch=1, conf=0.001, device="cpu",
                                            plots=False, project=str(run), name=f"val_{fmt}", exist_ok=True)
            ex[fmt]["test_mask_mAP50_95"] = float(v.seg.map)
            ex[fmt]["test_mask_mAP50"] = float(v.seg.map50)
        except Exception as e:
            ex[fmt]["val_error"] = repr(e)[:500]
    ex["pytorch_test_mask_mAP50_95"] = best["ultra_test"]["mask_mAP50_95"]
    wjson(OUT / "export" / "export.json", ex)
    for f in run.glob("weights/*"):   # copy the exported files next to the summary
        if f.is_file() or f.is_dir():
            pass
    log("export:", ex)


def export_rfdetr():
    from rfdetr import RFDETRSegNano
    ex = {}
    for run in sorted((OUT / "runs").glob("rfdetr_n_s*")):
        ck = rfdetr_best(run)
        if not ck:
            continue
        try:
            p = RFDETRSegNano.from_checkpoint(str(ck)).export(output_dir=str(run / "export"), format="onnx")
            ex[run.name] = {"onnx": str(p)}
        except Exception as e:
            ex[run.name] = {"error": repr(e)[:500]}
        break
    wjson(OUT / "export" / "export_rfdetr.json", ex)


def summary():
    import numpy as np
    rows = {}
    for p in sorted((OUT / "runs").glob("*/metrics.json")):
        m = rjson(p)
        cfg = m["job"].rsplit("_s", 1)[0].replace("rfdetr_eval", "rfdetr_n")
        rows.setdefault(cfg, []).append(m)
    lines = ["| config | seeds | mask mAP50-95 test (COCO) | mask mAP50 test | test_clean mask mAP50-95 | mIoU | params | GFLOPs |",
             "|---|---|---|---|---|---|---|---|"]

    def ms(v):
        v = [x for x in v if x is not None]
        return f"{100 * np.mean(v):.1f} ± {100 * np.std(v):.1f}" if len(v) > 1 else (f"{100 * v[0]:.1f}" if v else "-")

    for cfg, ms_ in rows.items():
        lines.append(f"| {cfg} | {len(ms_)} | {ms([m['test']['segm']['mAP50_95'] for m in ms_])} | "
                     f"{ms([m['test']['segm']['mAP50'] for m in ms_])} | "
                     f"{ms([(m['test_clean'] or {}).get('segm', {}).get('mAP50_95') for m in ms_])} | "
                     f"{ms([m['test_miou']['mIoU_classes'] for m in ms_])} | {ms_[0].get('params')} | "
                     f"{ms_[0].get('GFLOPs_640') or ms_[0].get('GFLOPs_480')} |")
    (OUT / "summary.md").write_text("\n".join(lines) + "\n")
    log("\n" + "\n".join(lines))


def run_job(job):
    left = BUDGET_H - (time.time() - float(os.environ.get("PIPE_T0", T0))) / 3600
    if job == "sam_refine":
        sam_refine()
    elif job.startswith(("y26_", "y11_")):
        hours = min(TRAIN_H, left - 1.0)
        if hours < 0.4 and not SMOKE:
            log("skip", job, "- not enough time left")
            return
        yolo_job(job, hours)
    elif job.startswith("rfdetr_n_"):
        rfdetr_train(job)
    elif job.startswith("rfdetr_eval_"):
        rfdetr_eval(job)
    elif job == "export_best":
        export_best()
    elif job == "export_rfdetr":
        export_rfdetr()
    else:
        raise ValueError(job)


# ============================================================================================ scheduler
def run_queue(gpu, jobs, plan, results):
    for job in jobs:
        if job.startswith("y26_sam") and not (DATA / "balanced_sam" / "data.yaml").exists():
            log("skip", job, "- SAM teacher masks missing")
            results[job] = "skipped"
            continue
        env = dict(os.environ, CUDA_VISIBLE_DEVICES=str(gpu), PIPE_T0=str(T0), PIPE_PLAN=plan)
        lf = OUT / "logs" / f"{job}.log"
        lf.parent.mkdir(parents=True, exist_ok=True)
        cap = RFDETR_CAP_H * 3600 if job.startswith("rfdetr_n_") else None
        left = BUDGET_H * 3600 - (time.time() - T0)
        timeout = min(cap or left, left)
        t = time.time()
        log(f"GPU{gpu} start {job} (timeout {timeout / 3600:.1f} h)")
        with open(lf, "w") as f:
            try:
                r = subprocess.run([sys.executable, str(SCRIPT), "job", job, plan], env=env, stdout=f,
                                   stderr=subprocess.STDOUT, timeout=timeout)
                results[job] = "ok" if r.returncode == 0 else f"failed ({r.returncode})"
            except subprocess.TimeoutExpired:
                results[job] = "timeout (kept the best checkpoint)"
        log(f"GPU{gpu} {job}: {results[job]} in {(time.time() - t) / 3600:.2f} h")
        if results[job] != "ok":
            print("".join(open(lf, errors="replace").readlines()[-40:]), flush=True)


def main(plan, src=None):
    global SMOKE
    SMOKE = plan == "smoke"
    OUT.mkdir(parents=True, exist_ok=True)
    if KAGGLE:
        pkgs = [ULTRA, "roboflow", "pycocotools"] + ([RFDETR] if plan == "extra" else [])
        sh([sys.executable, "-m", "pip", "install", "-q", *pkgs])
        sh("nvidia-smi --query-gpu=name,memory.total --format=csv")
    st = prep(src)
    log("prep done")
    q = PLANS[plan]
    results = {}
    if SMOKE:   # one queue after the other on the CPU
        run_queue(0, q[0] + q[1], plan, results)
    else:
        ths = [threading.Thread(target=run_queue, args=(g, q[g], plan, results)) for g in (0, 1)]
        for th in ths:
            th.start()
        while any(th.is_alive() for th in ths):
            time.sleep(600)
            log("still running:", {j: s for j, s in results.items()}, "| logs:",
                {p.stem: open(p, errors="replace").read()[-200:].replace("\n", " ") for p in (OUT / "logs").glob("*.log")
                 if p.stem not in results})
    run_queue(0, q["after"], plan, results)
    summary()
    wjson(OUT / f"jobs_{plan}.json", {"results": results, "hours": (time.time() - T0) / 3600,
                                       "versions": versions()})
    log("ALL DONE", results)


def versions():
    v = {"python": sys.version.split()[0]}
    for m in ("torch", "ultralytics", "rfdetr", "numpy", "cv2", "pycocotools"):
        try:
            v[m] = __import__(m).__version__
        except Exception:
            pass
    try:
        import torch
        v["gpu"] = torch.cuda.get_device_name(0) if torch.cuda.is_available() else "cpu"
    except Exception:
        pass
    return v


if __name__ == "__main__":
    a = sys.argv[1:]
    if a and a[0] == "run":
        src = a[a.index("--src") + 1] if "--src" in a else None
        main(a[1], src)
    elif a and a[0] == "job":
        SMOKE = (a[2] if len(a) > 2 else os.environ.get("PIPE_PLAN")) == "smoke"
        run_job(a[1])
    else:
        print(__doc__)
