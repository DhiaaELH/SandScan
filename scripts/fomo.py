"""
FOMO-style tiny detector for microcontrollers (ESP32 family).

The image is divided into a grid (one cell = 8x8 input pixels). For every cell the model
says "background" or one of the 7 litter classes. Neighbouring cells of the same class are
grouped into one object, whose centre is the detection. Cells covered by an object also give
a rough area estimate (coarse segmentation).

Model: pretrained tiny backbone (timm) cut at 1/16 resolution + a mini feature pyramid that
brings the deep information back to the 1/8 grid. Input = raw RGB pixels 0..255 (the
normalisation is inside the model, so the ESP32 can feed camera pixels directly).

Train:     python scripts/fomo.py train --backbone mobilenetv3_small_100.lamb_in1k --size 96
Profile:   python scripts/fomo.py profile --backbone lcnet_050.ra2_in1k --size 96
Evaluate:  python scripts/fomo.py eval --ckpt runs/fomo/<name>/best.pt --split test
"""
import argparse
import json
import math
import random
import time
from pathlib import Path

import cv2
import numpy as np
import timm
import torch
import torch.nn as nn
import torch.nn.functional as F

ROOT = Path(__file__).resolve().parents[1]
DATA = ROOT / "data" / "honest"
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
NC = len(NAMES) + 1  # + background (index 0)
UNKNOWN = 255        # label class for "litter, material unknown" (extra BeachLitter data); grid target value NC


# ----------------------------------------------------------------------------- model
def slim_stem(conv, bn, next_conv, n):
    """Keep only the n most important first-layer filters (largest weights) to save memory on tiny chips.
    The next layer keeps the matching input channels, so pretrained knowledge is mostly preserved."""
    keep = conv.weight.detach().abs().sum((1, 2, 3)).argsort(descending=True)[:n].sort().values
    new = nn.Conv2d(conv.in_channels, n, conv.kernel_size, conv.stride, conv.padding, bias=conv.bias is not None)
    new.weight.data = conv.weight.data[keep].clone()
    bn.num_features = n
    for name in ("weight", "bias", "running_mean", "running_var"):
        getattr(bn, name).data = getattr(bn, name).data[keep].clone()
    assert next_conv.groups == 1, "slim_stem needs a normal (not depthwise) second layer"
    next_conv.weight.data = next_conv.weight.data[:, keep].clone()
    next_conv.in_channels = n
    return new


def fold_normalization(conv, bn, mean, std):
    """(x - mean) / std followed by conv+BN  ==  conv' + BN'  on raw pixels (no extra picture copies on the chip).
    Exact except at the image border (zero padding), which fine for our purpose."""
    with torch.no_grad():
        w = conv.weight / std.view(1, -1, 1, 1)
        shift = (conv.weight * (mean / std).view(1, -1, 1, 1)).sum((1, 2, 3))
        conv.weight.copy_(w)
        bn.running_mean.add_(shift)


class FomoNet(nn.Module):
    def __init__(self, backbone, head_ch=32, deep=True, pretrained=True, stem=None):
        super().__init__()
        full = timm.create_model(backbone, pretrained=pretrained)
        if stem:
            first = next(m for m in full.blocks.modules() if isinstance(m, nn.Conv2d))
            full.conv_stem = slim_stem(full.conv_stem, full.bn1, first, stem)
        fi = timm.create_model(backbone, pretrained=False, features_only=True).feature_info
        names, red, chs = fi.module_name(), fi.reduction(), fi.channels()
        k8 = int(names[red.index(8)].split(".")[1]) + 1
        self.deep = deep
        self.stem = nn.Sequential(full.conv_stem, full.bn1)
        self.b8 = nn.Sequential(*full.blocks[:k8])
        self.lat8 = nn.Conv2d(chs[red.index(8)], head_ch, 1)
        if deep:
            k16 = int(names[red.index(16)].split(".")[1]) + 1
            self.b16 = nn.Sequential(*full.blocks[k8:k16])
            self.lat16 = nn.Conv2d(chs[red.index(16)], head_ch, 1)
        self.head = nn.Sequential(nn.ReLU(), nn.Conv2d(head_ch, head_ch, 1), nn.ReLU(),
                                  nn.Conv2d(head_ch, NC, 1))
        self.register_buffer("mean", torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1) * 255)
        self.register_buffer("std", torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1) * 255)
        self.cfg = dict(backbone=backbone, head_ch=head_ch, deep=deep, stem=stem)
        self.folded = False

    def fold(self):
        """Put the colour normalisation inside the first layer (done before training for new models)."""
        if not self.folded:
            fold_normalization(self.stem[0], self.stem[1], self.mean.view(-1), self.std.view(-1))
            self.folded = True
            self.cfg["folded"] = True
        return self

    def forward(self, x):  # x: (B,3,H,W) raw pixels 0..255
        if not self.folded:
            x = (x - self.mean) / self.std
        f8 = self.b8(self.stem(x))
        y = self.lat8(f8)
        if self.deep:
            y = y + F.interpolate(self.lat16(self.b16(f8)), scale_factor=2.0, mode="nearest")
        return self.head(y)  # (B, NC, H/8, W/8) logits


def profile(model, size):
    """Weights, peak activation memory (int8 bytes, rough) and multiply-accumulates."""
    peak, macs = [0], [0]

    def hook(mod, inp, out):
        a = out.numel() + sum(t.numel() for t in inp if isinstance(t, torch.Tensor))
        peak[0] = max(peak[0], a)
        if isinstance(mod, nn.Conv2d):
            macs[0] += out.numel() * mod.in_channels // mod.groups * mod.kernel_size[0] * mod.kernel_size[1]

    hs = [m.register_forward_hook(hook) for m in model.modules() if len(list(m.children())) == 0]
    model.eval()
    with torch.no_grad():
        model(torch.zeros(1, 3, size, size))
    for h in hs:
        h.remove()
    params = sum(p.numel() for p in model.parameters())
    return dict(weights_kb=params / 1e3, peak_act_kb=peak[0] / 1e3, mmacs=macs[0] / 1e6)


# ----------------------------------------------------------------------------- data
def read_labels(path, w, h):
    objs = []
    if path.exists():
        for line in path.read_text().splitlines():
            p = line.split()
            if len(p) >= 7:
                xy = (np.array(list(map(float, p[1:])), np.float32).reshape(-1, 2)
                      * np.array([w, h], np.float32))
                objs.append((int(p[0]), xy))
    return objs


def class_map(objs, h, w):
    m = np.zeros((h, w), np.uint8)
    for c, xy in sorted(objs, key=lambda o: -cv2.contourArea(o[1])):  # small objects drawn last (on top)
        cv2.fillPoly(m, [xy.astype(np.int32)], NC if c == UNKNOWN else c + 1)
    return m


def make_target(cmap, centers, grid, min_cover=0.2):
    """Grid label: class with most coverage in each cell (if >= min_cover), plus every object's centre cell."""
    h, w = cmap.shape
    cover = np.stack([cv2.resize((cmap == k).astype(np.float32), (grid, grid), interpolation=cv2.INTER_AREA)
                      for k in range(1, NC)])
    t = np.where(cover.max(0) >= min_cover, cover.argmax(0) + 1, 0).astype(np.int64)
    if (cmap == NC).any():   # litter of unknown material: target NC = "some litter class, don't know which"
        unk = cv2.resize((cmap == NC).astype(np.float32), (grid, grid), interpolation=cv2.INTER_AREA)
        t[(t == 0) & (unk >= min_cover)] = NC
    for c, (cx, cy) in centers:
        gx, gy = int(cx / w * grid), int(cy / h * grid)
        if 0 <= gx < grid and 0 <= gy < grid and t[gy, gx] == 0:
            t[gy, gx] = NC if c == UNKNOWN else c + 1
    return t


class FomoData(torch.utils.data.Dataset):
    def __init__(self, split, size, train, crops_per_image=2, negatives=True, paste=0.0, extra=None):
        self.root = DATA          # remembered here: Windows data-loader workers re-import this file
        self.imgs = sorted((DATA / split / "images").iterdir())
        # extra "litter, material unknown" squares (BeachLitter, built by make_extra_data.py), training only
        self.extra = sorted((Path(extra) / "images").iterdir()) if (train and extra) else []
        self.split, self.size, self.train = split, size, train
        self.grid = size // 8
        self.n = crops_per_image if train else 1
        # extra CLEAN-BEACH examples (litter-free patches cut from the TRAIN pictures by make_crops.py):
        # a real beach is mostly empty, the dataset almost never is -> without these the model over-detects
        self.neg = sorted((ROOT / "data" / "sim_assets" / "ground").glob("*.jpg")) if (train and negatives) else []
        # COPY-PASTE: real litter cut-outs from TRAIN pictures, pasted at their true scale, rare classes as often
        # as common ones (class-balanced, like AD-Det's dynamic class-balanced copy-paste)
        self.paste = paste if train else 0.0
        cut = ROOT / "data" / "sim_assets" / "cutouts"
        self.stickers = [sorted((cut / n).glob("*.png")) for n in NAMES] if self.paste > 0 else []

    def _paste(self, img, cmap, centers, k):
        img = img.copy()
        cmap = cmap.copy()
        s = img.shape[0]
        for _ in range(k):
            c = random.randrange(len(NAMES))
            if not self.stickers[c]:
                continue
            st = cv2.imread(str(random.choice(self.stickers[c])), cv2.IMREAD_UNCHANGED)
            if st is None or st.ndim != 3 or st.shape[2] != 4:
                continue
            st = np.ascontiguousarray(np.rot90(st, random.randint(0, 3)))
            if random.random() < 0.5:
                st = np.ascontiguousarray(st[:, ::-1])
            sc = random.uniform(0.8, 1.2)
            st = cv2.resize(st, None, fx=sc, fy=sc, interpolation=cv2.INTER_AREA)
            h, w = st.shape[:2]
            if h < 6 or w < 6 or h >= s or w >= s:
                continue
            y0, x0 = random.randint(0, s - h), random.randint(0, s - w)
            a = st[:, :, 3:4].astype(np.float32) / 255.0
            rgb = st[:, :, 2::-1].astype(np.float32)                   # BGR -> RGB
            roi = img[y0:y0 + h, x0:x0 + w].astype(np.float32)
            img[y0:y0 + h, x0:x0 + w] = (rgb * a + roi * (1 - a)).astype(np.uint8)
            cmap[y0:y0 + h, x0:x0 + w][st[:, :, 3] > 127] = c + 1
            centers = centers + [(c, (x0 + w / 2, y0 + h / 2))]
        return img, cmap, centers

    def __len__(self):
        return len(self.imgs) * self.n + len(self.extra) + len(self.neg)

    def __getitem__(self, i):
        n_own = len(self.imgs) * self.n
        if i >= n_own + len(self.extra):
            return self._negative(self.neg[i - n_own - len(self.extra)])
        if i >= n_own:
            p = self.extra[i - n_own]
            lab, zoom = p.parent.parent / "labels" / (p.stem + ".txt"), 0.75   # already zoomed in: crop less
        else:
            p = self.imgs[i % len(self.imgs)]
            lab, zoom = self.root / self.split / "labels" / (p.stem + ".txt"), 0.35
        img = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        h, w = img.shape[:2]
        objs = read_labels(lab, w, h)
        cmap = class_map(objs, h, w)
        centers = [(c, xy.mean(0)) for c, xy in objs]
        if self.train:
            s = random.randint(int(zoom * w), w)          # random zoom: crop 35%..100% of the tile
            x0, y0 = random.randint(0, w - s), random.randint(0, h - s)
            img, cmap = img[y0:y0 + s, x0:x0 + s], cmap[y0:y0 + s, x0:x0 + s]
            centers = [(c, (cx - x0, cy - y0)) for c, (cx, cy) in centers]
            h = w = s
            if self.paste and random.random() < self.paste:
                img, cmap, centers = self._paste(img, cmap, centers, random.randint(1, 3))
        img = cv2.resize(img, (self.size, self.size), interpolation=cv2.INTER_AREA)
        t = make_target(cmap, centers, self.grid)
        return self._augment(img, t)

    def _negative(self, p):
        img = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        h, w = img.shape[:2]
        s = random.randint(int(0.6 * w), w)
        x0, y0 = random.randint(0, w - s), random.randint(0, h - s)
        img = img[y0:y0 + s, x0:x0 + s]
        if self.paste and random.random() < self.paste:      # synthetic litter on clean beach
            cmap = np.zeros(img.shape[:2], np.uint8)
            img, cmap, centers = self._paste(img, cmap, [], random.randint(1, 3))
            img = cv2.resize(img, (self.size, self.size), interpolation=cv2.INTER_AREA)
            return self._augment(img, make_target(cmap, centers, self.grid))
        img = cv2.resize(img, (self.size, self.size), interpolation=cv2.INTER_AREA)
        return self._augment(img, np.zeros((self.grid, self.grid), np.int64))

    def _augment(self, img, t):
        if self.train:
            k = random.randint(0, 3)                        # drone images have no "up"
            img, t = np.rot90(img, k), np.rot90(t, k)
            if random.random() < 0.5:
                img, t = img[:, ::-1], t[:, ::-1]
            img = img.astype(np.float32)
            img = img * random.uniform(0.7, 1.3) + random.uniform(-25, 25)          # brightness/contrast
            img = img * np.random.uniform(0.9, 1.1, (1, 1, 3))                      # colour cast
            img = np.clip(img, 0, 255)
        x = torch.from_numpy(np.ascontiguousarray(img, dtype=np.float32)).permute(2, 0, 1)
        return x, torch.from_numpy(np.ascontiguousarray(t))


# ----------------------------------------------------------------------------- decoding + metrics
def decode(logits, thr=0.5):
    """logits (NC,G,G) -> list of (class, gx, gy, n_cells, score) blobs, grid coordinates."""
    # 1) group neighbouring "litter" cells into one object, whatever their class
    # 2) name the object by the class with the highest summed probability over its cells
    prob = torch.softmax(logits.float(), 0).cpu().numpy()
    obj = 1 - prob[0]
    m = (obj >= thr).astype(np.uint8)
    out = []
    if not m.any():
        return out
    n, lab, stats, cents = cv2.connectedComponentsWithStats(m, connectivity=8)
    for j in range(1, n):
        sel = lab == j
        c = int(prob[1:, sel].sum(1).argmax())
        out.append((c, cents[j][0] + 0.5, cents[j][1] + 0.5, int(stats[j, 4]), float(obj[sel].max())))
    return out


def match(preds, gts, cell_px, class_aware=True):
    """preds: [(c, x, y)] in pixels; gts: [(c, x0, y0, x1, y1)]. Greedy match: prediction centre inside
    the GT box (enlarged by half a grid cell). Returns tp, fp, fn per class arrays."""
    k = NC - 1
    tp, fp, fn = np.zeros(k), np.zeros(k), np.zeros(k)
    used = [False] * len(gts)
    m = cell_px / 2
    for c, x, y in preds:
        best, bd = -1, 1e9
        for j, (gc, x0, y0, x1, y1) in enumerate(gts):
            if used[j] or (class_aware and gc != c):
                continue
            if x0 - m <= x <= x1 + m and y0 - m <= y <= y1 + m:
                d = (x - (x0 + x1) / 2) ** 2 + (y - (y0 + y1) / 2) ** 2
                if d < bd:
                    best, bd = j, d
        if best >= 0:
            used[best] = True
            tp[gts[best][0] if not class_aware else c] += 1
        else:
            fp[c] += 1
    for j, u in enumerate(used):
        if not u:
            fn[gts[j][0]] += 1
    return tp, fp, fn


@torch.no_grad()
def evaluate(model, split, size, device, mode="full", thr=0.5):
    """mode 'full': whole 640 tile shrunk to size. mode 'tiles2': tile cut in 2x2, each shrunk to size."""
    model.eval()
    k = NC - 1
    acc = {ca: [np.zeros(k), np.zeros(k), np.zeros(k)] for ca in (True, False)}
    count_err = []
    for p in sorted((DATA / split / "images").iterdir()):
        img = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        h, w = img.shape[:2]
        objs = read_labels(DATA / split / "labels" / (p.stem + ".txt"), w, h)
        gts = [(c, *xy.min(0), *xy.max(0)) for c, xy in objs]
        parts = [(0, 0, w)] if mode == "full" else [(x, y, w // 2) for y in (0, h // 2) for x in (0, w // 2)]
        batch = np.stack([cv2.resize(img[y:y + s, x:x + s], (size, size), interpolation=cv2.INTER_AREA)
                          for x, y, s in parts]).astype(np.float32)
        logits = model(torch.from_numpy(batch).permute(0, 3, 1, 2).to(device))
        preds = []
        for (x, y, s), lg in zip(parts, logits):
            cell = s / (size // 8)
            preds += [(c, x + gx * cell, y + gy * cell) for c, gx, gy, _, _ in decode(lg, thr)]
        count_err.append(abs(len(preds) - len(gts)))
        for ca in (True, False):
            r = match(preds, gts, s / (size // 8), ca)
            for a, b in zip(acc[ca], r):
                a += b

    def prf(tp, fp, fn):
        P = tp / np.maximum(tp + fp, 1)
        R = tp / np.maximum(tp + fn, 1)
        return P, R, 2 * P * R / np.maximum(P + R, 1e-9)

    res = {}
    for ca, name in ((True, "class"), (False, "litter")):
        tp, fp, fn = acc[ca]
        P, R, F1 = prf(tp.sum(), fp.sum(), fn.sum())
        res[name] = dict(precision=float(P), recall=float(R), f1=float(F1))
        if ca:
            Pc, Rc, Fc = prf(tp, fp, fn)
            res["per_class_f1"] = {NAMES[i]: round(float(Fc[i]), 3) for i in range(k)}
    res["count_mae"] = float(np.mean(count_err))
    return res


# ----------------------------------------------------------------------------- training
def partial_ce(logits, t, w):
    """Weighted cross-entropy (same as nn.CrossEntropyLoss(weight=w)) where cells with target NC
    ("litter, material unknown") are only pushed towards 'some litter class': loss -log P(not background)."""
    logp = F.log_softmax(logits.float(), 1)
    unk = t == NC
    tt = t.clamp(max=NC - 1)
    wt = w[tt]
    loss = -logp.gather(1, tt[:, None])[:, 0] * wt
    if unk.any():
        wl = w[1:].mean()
        loss = torch.where(unk, -torch.logsumexp(logp[:, 1:], 1) * wl, loss)
        wt = torch.where(unk, wl, wt)
    return loss.sum() / wt.sum()


def class_weights(size):
    counts = np.ones(NC)
    for t in (DATA / "train" / "labels").glob("*.txt"):
        for line in t.read_text().splitlines():
            if line.strip():
                counts[int(line.split()[0]) + 1] += 1
    w = np.ones(NC)
    w[1:] = (counts[1:].sum() / counts[1:]) ** 0.5   # rarer class -> bigger weight
    w[1:] = w[1:] / w[1:].mean() * 10                # objects matter ~10x more than background cells
    return torch.tensor(w, dtype=torch.float32)


def train(args):
    global DATA
    DATA = ROOT / "data" / args.data
    torch.manual_seed(0)
    random.seed(0)
    np.random.seed(0)
    dev = "cuda"
    model = FomoNet(args.backbone, args.head, not args.shallow, stem=args.stem).fold().to(dev)
    prof = profile(FomoNet(args.backbone, args.head, not args.shallow, pretrained=False, stem=args.stem).fold(),
                   args.size)
    name = args.name or (f"{args.backbone.split('.')[0]}_{args.size}{'_shallow' if args.shallow else ''}"
                         f"{f'_stem{args.stem}' if args.stem else ''}")
    out = ROOT / "runs" / "fomo" / name
    out.mkdir(parents=True, exist_ok=True)
    print(f"[{name}] profile: {prof}")

    ds = FomoData("train", args.size, True, negatives=not args.no_negatives, paste=args.paste,
                  extra=args.extra_litter)
    print(f"training samples per epoch: {len(ds)} (own data {DATA.name}, extra litter squares {len(ds.extra)})")
    dl = torch.utils.data.DataLoader(ds, batch_size=args.batch, shuffle=True, num_workers=3,
                                     persistent_workers=True, drop_last=True)
    opt = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-4)
    steps = args.epochs * len(dl)
    sched = torch.optim.lr_scheduler.OneCycleLR(opt, args.lr, total_steps=steps, pct_start=0.1)
    cw = class_weights(args.size).to(dev)
    crit = (lambda o, t: partial_ce(o, t, cw)) if args.extra_litter else nn.CrossEntropyLoss(weight=cw)
    scaler = torch.amp.GradScaler()
    # EMA: a smoothed running average of the weights, usually a bit more accurate and stable
    from timm.utils import ModelEmaV3
    ema = ModelEmaV3(model, decay=args.ema) if args.ema > 0 else None
    # DISTILLATION: a big trained FOMO "teacher" gives soft answers per grid cell for the student to imitate
    teacher = None
    if args.teacher:
        teacher, _ = load(args.teacher, dev)
        teacher.eval()
        print("distilling from teacher", args.teacher)
    best, log = -1, []
    t0 = time.time()
    for ep in range(args.epochs):
        model.train()
        tot = 0
        for x, t in dl:
            x, t = x.to(dev, non_blocking=True), t.to(dev, non_blocking=True)
            with torch.autocast("cuda", dtype=torch.bfloat16):
                out_s = model(x)
                loss = crit(out_s, t)
                if teacher is not None:
                    with torch.no_grad():
                        out_t = teacher(x)
                    T = args.kd_temp
                    kd = F.kl_div(F.log_softmax(out_s.float() / T, 1), F.softmax(out_t.float() / T, 1),
                                  reduction="none").sum(1).mean() * T * T
                    loss = loss + args.kd_alpha * kd
            opt.zero_grad(set_to_none=True)
            scaler.scale(loss).backward()
            scaler.step(opt)
            scaler.update()
            sched.step()
            if ema is not None:
                ema.update(model)
            tot += loss.item()
        if ep % 5 == 4 or ep == args.epochs - 1:
            em = ema.module if ema is not None else model
            r = evaluate(em, "valid", args.size, dev, thr=0.85)
            f1 = r["class"]["f1"]
            log.append(dict(epoch=ep + 1, loss=tot / len(dl), **{f"val_{k}": v for k, v in r.items()}))
            print(f"ep {ep + 1:3d} loss {tot / len(dl):.3f} | val F1 class {f1:.3f} litter {r['litter']['f1']:.3f} "
                  f"| {time.time() - t0:.0f}s", flush=True)
            if f1 > best:
                best = f1
                torch.save(dict(state=em.state_dict(), cfg=model.cfg, size=args.size, profile=prof,
                                recipe=dict(paste=args.paste, ema=args.ema, teacher=args.teacher,
                                            negatives=not args.no_negatives, epochs=args.epochs,
                                            data=args.data, extra_litter=args.extra_litter)),
                           out / "best.pt")
    (out / "log.json").write_text(json.dumps(log, indent=1), encoding="utf-8")

    ck = torch.load(out / "best.pt", weights_only=False)
    model.load_state_dict(ck["state"])
    final = finalize(model, out / "best.pt", args.size, dev)
    final.update(name=name, profile=prof, best_val_f1=best, minutes=(time.time() - t0) / 60)
    (out / "results.json").write_text(json.dumps(final, indent=1), encoding="utf-8")
    print(json.dumps(final, indent=1))


THRESHOLDS = (0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.93, 0.96)


@torch.no_grad()
def false_alarms_clean_beach(model, size, dev, thr, split="test"):
    """False alarms per 100 m2 of litter-free beach: 2x2 mosaics of clean TEST patches (each mosaic ~1.4 m,
    the training tile scale)."""
    files = sorted((ROOT / "data" / "sim_assets" / split / "ground").glob("*.jpg"))
    model.eval()
    n_fa, area = 0, 0.0
    for i in range(0, len(files) - 3, 4):
        ims = [cv2.cvtColor(cv2.imread(str(f)), cv2.COLOR_BGR2RGB) for f in files[i:i + 4]]
        mos = np.vstack([np.hstack(ims[:2]), np.hstack(ims[2:])])
        x = cv2.resize(mos, (size, size), interpolation=cv2.INTER_AREA).astype(np.float32)
        lg = model(torch.from_numpy(x)[None].permute(0, 3, 1, 2).to(dev))[0]
        n_fa += len(decode(lg, thr))
        area += (mos.shape[0] * 0.0022) ** 2
    return 100.0 * n_fa / max(area, 1e-6)


def tune_threshold(model, size, dev, mode):
    """Pick the detection threshold that gives the best class F1 on the VALIDATION pile."""
    scores = {t: evaluate(model, "valid", size, dev, mode, t)["class"]["f1"] for t in THRESHOLDS}
    return max(scores, key=scores.get)


def finalize(model, ckpt_path, size, dev):
    """Tune thresholds on valid, then take the final exam on test; store thresholds in the checkpoint."""
    res, thr = dict(size=size), {}
    for mode in ("full", "tiles2"):
        thr[mode] = tune_threshold(model, size, dev, mode)
        res[f"test_{mode}"] = dict(threshold=thr[mode], **evaluate(model, "test", size, dev, mode, thr[mode]))
    res["false_alarms_per_100m2_clean_beach"] = false_alarms_clean_beach(model, size, dev, thr["full"])
    ck = torch.load(ckpt_path, weights_only=False)
    ck["thresholds"] = thr
    torch.save(ck, ckpt_path)
    return res


def load(ckpt, device="cpu"):
    ck = torch.load(ckpt, map_location=device, weights_only=False)
    m = FomoNet(ck["cfg"]["backbone"], ck["cfg"]["head_ch"], ck["cfg"]["deep"], pretrained=False,
                stem=ck["cfg"].get("stem"))
    if ck["cfg"].get("folded"):          # weights were trained with normalisation already folded in
        m.folded, m.cfg["folded"] = True, True
    m.load_state_dict(ck["state"])
    return m.to(device).eval(), ck


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["train", "profile", "eval"])
    ap.add_argument("--backbone", default="mobilenetv3_small_100.lamb_in1k")
    ap.add_argument("--size", type=int, default=96)
    ap.add_argument("--head", type=int, default=32)
    ap.add_argument("--shallow", action="store_true", help="no deep (1/16) branch")
    ap.add_argument("--stem", type=int, default=None, help="slim the first layer to this many filters (saves RAM)")
    ap.add_argument("--no-negatives", action="store_true", help="do not add clean-beach examples")
    ap.add_argument("--epochs", type=int, default=100)
    ap.add_argument("--paste", type=float, default=0.5, help="probability of copy-pasting extra litter into a sample")
    ap.add_argument("--ema", type=float, default=0.998, help="EMA decay (0 = off)")
    ap.add_argument("--teacher", default=None, help="checkpoint of a trained big FOMO model to distill from")
    ap.add_argument("--kd-alpha", type=float, default=1.0)
    ap.add_argument("--kd-temp", type=float, default=2.0)
    ap.add_argument("--batch", type=int, default=64)
    ap.add_argument("--lr", type=float, default=3e-3)
    ap.add_argument("--name", default=None)
    ap.add_argument("--data", default="honest", help="training data folder under data/ (e.g. honest_plus)")
    ap.add_argument("--extra-litter", default=None,
                    help="folder of extra 'litter, material unknown' squares (e.g. data/extra/beachlitter_tiles)")
    ap.add_argument("--ckpt", default=None)
    ap.add_argument("--split", default="test")
    ap.add_argument("--mode", default="full", choices=["full", "tiles2"])
    ap.add_argument("--finalize", action="store_true", help="with eval: tune thresholds + test, update results.json")
    args = ap.parse_args()
    if args.cmd == "profile":
        for s in (96, 128, 160, 192):
            print(s, profile(FomoNet(args.backbone, args.head, not args.shallow, pretrained=False,
                                     stem=args.stem).fold(), s))
    elif args.cmd == "train":
        train(args)
    else:
        m, ck = load(args.ckpt, "cuda")
        if args.finalize:
            res = finalize(m, args.ckpt, ck["size"], "cuda")
            rp = Path(args.ckpt).parent / "results.json"
            old = json.loads(rp.read_text(encoding="utf-8")) if rp.exists() else {}
            old.update(res, profile=ck.get("profile"))
            rp.write_text(json.dumps(old, indent=1), encoding="utf-8")
            print(json.dumps(old, indent=1))
        else:
            thr = ck.get("thresholds", {}).get(args.mode, 0.85)
            print(json.dumps(evaluate(m, args.split, ck["size"], "cuda", args.mode, thr), indent=1))


if __name__ == "__main__":
    main()
