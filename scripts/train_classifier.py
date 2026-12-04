"""
Tiny litter CLASSIFIER: looks at one cropped object picture and says which material it is
(7 classes) or "Background" (no litter).  Trained on data/cls (built by make_crops.py).

Input = raw RGB pixels 0..255 (normalisation is folded into the first layer, so the chip can feed pixels directly).

Improvements (see README "optimisation"): EMA weights, longer training, knowledge distillation from a big
teacher (the teacher sees a sharper version of the same picture), slim first layer for the ESP32 DevKit.

Examples:
  teacher (GPU only):  python scripts/train_classifier.py --backbone convnext_tiny.fb_in22k_ft_in1k --size 160 --epochs 30
  ESP32 DevKit V1:     python scripts/train_classifier.py --backbone mobilenetv4_conv_small_050.e3000_r224_in1k --size 96 --stem 16 --teacher runs/cls/convnext_tiny_160/best.pt
  ESP32-CAM / S3 / Pi: python scripts/train_classifier.py --backbone mobilenetv4_conv_small.e2400_r224_in1k --size 96 --teacher runs/cls/convnext_tiny_160/best.pt
"""
import argparse
import json
import time
from pathlib import Path

import numpy as np
import timm
import torch
import torch.nn as nn
import torch.nn.functional as F
from torchvision import datasets
from torchvision.transforms import v2 as T

ROOT = Path(__file__).resolve().parents[1]
DATA = ROOT / "data" / "cls"


class Classifier(nn.Module):
    def __init__(self, backbone, n_classes, pretrained=True, stem=None, cut=None, head=256):
        super().__init__()
        self.net = timm.create_model(backbone, pretrained=pretrained, num_classes=n_classes, drop_rate=0.2)
        if stem:
            from fomo import slim_stem
            first = next(m for m in self.net.blocks.modules() if isinstance(m, nn.Conv2d))
            self.net.conv_stem = slim_stem(self.net.conv_stem, self.net.bn1, first, stem)
        if cut:
            # ESP32 DevKit: keep only the first `cut` stages (the deep, wide stages cost ~40 KB of chip RAM for
            # their per-channel scaling numbers and ~1 MB of flash), then a small head:
            # average over the picture -> 1x1 layer of `head` channels -> answer
            self.net.blocks = self.net.blocks[:cut]
            with torch.no_grad():
                c = self.net.blocks(self.net.bn1(self.net.conv_stem(torch.zeros(1, 3, 64, 64)))).shape[1]
            self.net.conv_head = nn.Conv2d(c, head, 1)
            self.net.norm_head = nn.Identity()
            self.net.act2 = nn.ReLU()
            self.net.classifier = nn.Linear(head, n_classes)
        self.register_buffer("mean", torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1) * 255)
        self.register_buffer("std", torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1) * 255)
        self.cfg = dict(backbone=backbone, n_classes=n_classes, stem=stem, cut=cut, head=head)
        self.folded = False

    def fold(self):
        """Put the colour normalisation inside the first layer (only for MobileNet/EfficientNet-style nets)."""
        if not self.folded and hasattr(self.net, "conv_stem"):
            from fomo import fold_normalization
            fold_normalization(self.net.conv_stem, self.net.bn1, self.mean.view(-1), self.std.view(-1))
            self.folded = True
            self.cfg["folded"] = True
        return self

    def forward(self, x):  # raw pixels 0..255
        return self.net(x if self.folded else (x - self.mean) / self.std)


def load(ckpt, device="cpu"):
    ckpt = Path(ckpt)
    if not ckpt.exists() and ckpt.with_name("best_fp16.pt").exists():
        ckpt = ckpt.with_name("best_fp16.pt")   # GitHub copy of a big model, stored in half precision (<100 MB)
    ck = torch.load(ckpt, map_location=device, weights_only=False)
    c = ck["cfg"]
    m = Classifier(c["backbone"], c["n_classes"], pretrained=False, stem=c.get("stem"), cut=c.get("cut"),
                   head=c.get("head", 256))
    if ck["cfg"].get("folded"):
        m.folded, m.cfg["folded"] = True, True
    m.load_state_dict(ck["state"])
    return m.to(device).eval(), ck


def profile(model, size):
    peak, macs = [0], [0]

    def hook(mod, inp, out):
        if isinstance(out, torch.Tensor):
            peak[0] = max(peak[0], out.numel() + sum(t.numel() for t in inp if isinstance(t, torch.Tensor)))
        if isinstance(mod, nn.Conv2d):
            macs[0] += out.numel() * mod.in_channels // mod.groups * mod.kernel_size[0] * mod.kernel_size[1]
        if isinstance(mod, nn.Linear):
            macs[0] += mod.in_features * mod.out_features

    hs = [m.register_forward_hook(hook) for m in model.modules() if len(list(m.children())) == 0]
    model.eval()
    with torch.no_grad():
        model(torch.zeros(1, 3, size, size))
    for h in hs:
        h.remove()
    return dict(weights_kb=sum(p.numel() for p in model.parameters()) / 1e3,
                peak_act_kb=peak[0] / 1e3, mmacs=macs[0] / 1e6)


def to_pixels(img):  # PIL -> float tensor 0..255
    return T.functional.pil_to_tensor(img).float()


@torch.no_grad()
def evaluate(model, loader, n, dev, size=None):
    model.eval()
    cm = np.zeros((n, n), int)
    for x, y in loader:
        x = x.to(dev)
        if size and x.shape[-1] != size:
            x = F.interpolate(x, size=(size, size), mode="area")
        p = model(x).argmax(1).cpu().numpy()
        for a, b in zip(y.numpy(), p):
            cm[a, b] += 1
    tp = np.diag(cm)
    P = tp / np.maximum(cm.sum(0), 1)
    R = tp / np.maximum(cm.sum(1), 1)
    Fs = 2 * P * R / np.maximum(P + R, 1e-9)
    return dict(accuracy=float(tp.sum() / cm.sum()), macro_f1=float(Fs.mean()), per_class_f1=Fs.round(3).tolist(),
                confusion=cm.tolist())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backbone", default="mobilenetv4_conv_small.e2400_r224_in1k")
    ap.add_argument("--size", type=int, default=96)
    ap.add_argument("--stem", type=int, default=None, help="slim the first layer to this many filters (ESP32 DevKit)")
    ap.add_argument("--cut", type=int, default=None, help="keep only the first N stages + small head (ESP32 DevKit)")
    ap.add_argument("--head", type=int, default=256, help="width of the small head used with --cut")
    ap.add_argument("--epochs", type=int, default=60)
    ap.add_argument("--batch", type=int, default=128)
    ap.add_argument("--lr", type=float, default=2e-3)
    ap.add_argument("--workers", type=int, default=2)
    ap.add_argument("--ema", type=float, default=0.999)
    ap.add_argument("--teacher", default=None)
    ap.add_argument("--kd-alpha", type=float, default=0.7, help="weight of the teacher's soft answers")
    ap.add_argument("--kd-temp", type=float, default=3.0)
    ap.add_argument("--name", default=None)
    ap.add_argument("--data", default="cls", help="crops folder under data/ (cls_plus = with extra TACO data)")
    args = ap.parse_args()
    global DATA
    DATA = ROOT / "data" / args.data
    torch.manual_seed(0)
    dev = "cuda"

    teacher, tsize = None, None
    if args.teacher:
        teacher, tck = load(args.teacher, dev)
        tsize = tck["size"]
    load_size = max(args.size, tsize or 0)          # load at the larger size, shrink for the student

    train_tf = T.Compose([T.RandomResizedCrop(load_size, scale=(0.6, 1.0), ratio=(0.8, 1.25)),
                          T.RandomHorizontalFlip(), T.RandomVerticalFlip(),
                          T.RandomChoice([T.RandomRotation((a, a)) for a in (0, 90, 180, 270)]),
                          T.ColorJitter(0.3, 0.3, 0.2, 0.03), T.Lambda(to_pixels)])
    eval_tf = T.Compose([T.Resize((args.size, args.size)), T.Lambda(to_pixels)])
    tr = datasets.ImageFolder(DATA / "train", train_tf)
    va = datasets.ImageFolder(DATA / "valid", eval_tf)
    te = datasets.ImageFolder(DATA / "test", eval_tf)
    names = tr.classes
    n = len(names)

    counts = np.bincount(tr.targets, minlength=n)
    w = torch.tensor((counts.sum() / counts) ** 0.5, dtype=torch.float32)
    w = w / w.mean()
    kw = dict(num_workers=args.workers, persistent_workers=True)
    dl = torch.utils.data.DataLoader(tr, args.batch, shuffle=True, drop_last=True, **kw)
    dv = torch.utils.data.DataLoader(va, 256, **kw)
    dt = torch.utils.data.DataLoader(te, 256, **kw)

    model = Classifier(args.backbone, n, stem=args.stem, cut=args.cut, head=args.head).fold().to(dev)
    prof = profile(Classifier(args.backbone, n, pretrained=False, stem=args.stem, cut=args.cut, head=args.head).fold(),
                   args.size)
    name = args.name or (f"{args.backbone.split('.')[0]}_{args.size}{f'_stem{args.stem}' if args.stem else ''}"
                         f"{f'_cut{args.cut}' if args.cut else ''}"
                         f"{'_kd' if teacher is not None else ''}")
    out = ROOT / "runs" / "cls" / name
    out.mkdir(parents=True, exist_ok=True)
    print(f"[{name}] classes {names} | profile {prof} | teacher {args.teacher}")

    from timm.utils import ModelEmaV3
    ema = ModelEmaV3(model, decay=args.ema) if args.ema > 0 else None
    opt = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=0.05)
    sched = torch.optim.lr_scheduler.OneCycleLR(opt, args.lr, total_steps=args.epochs * len(dl), pct_start=0.1)
    crit = nn.CrossEntropyLoss(weight=w.to(dev), label_smoothing=0.1)
    best, t0 = -1, time.time()
    for ep in range(args.epochs):
        model.train()
        for x, y in dl:
            x, y = x.to(dev, non_blocking=True), y.to(dev, non_blocking=True)
            xs = F.interpolate(x, size=(args.size, args.size), mode="area") if load_size != args.size else x
            with torch.autocast("cuda", dtype=torch.bfloat16):
                out_s = model(xs)
                loss = crit(out_s, y)
                if teacher is not None:
                    with torch.no_grad():
                        xt = x if load_size == tsize else F.interpolate(x, size=(tsize, tsize), mode="area")
                        out_t = teacher(xt)
                    Tt = args.kd_temp
                    kd = F.kl_div(F.log_softmax(out_s.float() / Tt, 1), F.softmax(out_t.float() / Tt, 1),
                                  reduction="batchmean") * Tt * Tt
                    loss = (1 - args.kd_alpha) * loss + args.kd_alpha * kd
            opt.zero_grad(set_to_none=True)
            loss.backward()
            opt.step()
            sched.step()
            if ema is not None:
                ema.update(model)
        em = ema.module if ema is not None else model
        r = evaluate(em, dv, n, dev)
        print(f"ep {ep + 1:3d} val acc {r['accuracy']:.3f} macro-F1 {r['macro_f1']:.3f} | {time.time() - t0:.0f}s",
              flush=True)
        if r["macro_f1"] > best:
            best = r["macro_f1"]
            torch.save(dict(state=em.state_dict(), cfg=model.cfg, size=args.size, classes=names, profile=prof,
                            recipe=dict(ema=args.ema, teacher=args.teacher, epochs=args.epochs, data=args.data)),
                       out / "best.pt")
    m, ck = load(out / "best.pt", dev)
    res = dict(name=name, size=args.size, classes=names, profile=prof, best_val_macro_f1=best,
               test=evaluate(m, dt, n, dev), minutes=(time.time() - t0) / 60, recipe=ck.get("recipe"))
    (out / "results.json").write_text(json.dumps(res, indent=1), encoding="utf-8")
    print(f"TEST accuracy {res['test']['accuracy']:.3f} macro-F1 {res['test']['macro_f1']:.3f}")
    print(dict(zip(names, res["test"]["per_class_f1"])))


if __name__ == "__main__":
    main()
