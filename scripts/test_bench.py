"""
ONE testing tool for every card x design x setting of docs/TESTING_OPTIONS.md.

  python scripts/test_bench.py --list                         # all options
  python scripts/test_bench.py --option D1 D2 D3              # score on the honest test pictures
  python scripts/test_bench.py --card devkit                  # every option of one card
  python scripts/test_bench.py --option D1 --math fast        # chip models: chip | fast | float
  python scripts/test_bench.py --option D1 --tiles 2          # cut each picture in 2x2 (like flying 2x lower)
  python scripts/test_bench.py --option D1 --threshold 0.7    # detection threshold override
  python scripts/test_bench.py --option D2 P1 --input footage/beach.mp4 --tile-px 640
        # detections drawn on your own photos (folder) or video; --tile-px = pixels that show ~1.4 m of beach

Scores (same lenient rule for all, fomo.match): "finds" = litter found, "names" = found + right material,
false alarms per 100 m2 of clean test sand. Chip options use int8 with chip-exact maths by default (--math chip).
Speed and memory come from runs/benchmark/boards.json (estimates for real cards; memory measured in the emulator).
Results are appended to runs/test_bench/results.md.
"""
import argparse
import json
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

F, C, Y = "runs/fomo/", "runs/cls/", "runs/yolo/"
DEVKIT, CAMF, S3F = F + "devkit_mnv4s050_96_stem16_kd", F + "cam_mnv4s_96_kd", F + "s3_mnv4s_128_kd"
SLIM, S3C = C + "devkit_mnv4s050_96_stem16_cut3_kd", C + "s3_mnv4s_96_kd"
OPTIONS = {   # id: (card, label, kind, parts)
    "D1": ("devkit", "DevKit alone", "fomo", dict(det=DEVKIT)),
    "D2": ("devkit", "DevKit two-step on chip", "two", dict(det=DEVKIT, cls=SLIM)),
    "D3": ("devkit", "DevKit finds -> laptop names", "helper", dict(det=DEVKIT)),
    "C1": ("cam", "ESP32-CAM small detector", "fomo", dict(det=DEVKIT)),
    "C2": ("cam", "ESP32-CAM bigger detector (slow memory)", "fomo", dict(det=CAMF)),
    "C3": ("cam", "ESP32-CAM two-step on chip", "two", dict(det=DEVKIT, cls=SLIM)),
    "C4": ("cam", "ESP32-CAM finds -> laptop names", "helper", dict(det=DEVKIT)),
    "S1": ("s3", "ESP32-S3 medium detector", "fomo", dict(det=CAMF)),
    "S2": ("s3", "ESP32-S3 large detector (slow memory)", "fomo", dict(det=S3F)),
    "S3": ("s3", "ESP32-S3 two-step on chip", "two", dict(det=CAMF, cls=SLIM)),
    "S4": ("s3", "ESP32-S3 two-step, bigger classifier", "two", dict(det=CAMF, cls=S3C)),
    "S5": ("s3", "ESP32-S3 finds -> laptop names", "helper", dict(det=CAMF)),
    "P1": ("pi", "Pi Zero YOLO nano (outlines)", "yolo", dict(w=Y + "honest_yolo26n-seg_320_cp", imgsz=320)),
    "P2": ("pi", "Pi Zero large grid detector", "fomo", dict(det=S3F)),
    "L1": ("laptop", "Laptop YOLO small (outlines)", "yolo", dict(w=Y + "honest_yolo26s-seg_640_cp", imgsz=640)),
    "L2": ("laptop", "Ready-made YOLOE (no training)", "yoloe", dict(w="runs/zero_shot/yoloe-26l-seg.pt")),
    "J1": ("jetson", "Jetson tier YOLO medium (outlines)", "yolo", dict(w=Y + "honest_yolo26m-seg_640_cp", imgsz=640)),
    # leakage comparison: the same YOLO11 nano trained on the honest split and on the original (leaky) split.
    # O1 is scored on the original test pictures; 300 of the 368 honest test pictures are in its training set.
    "H1": ("compare", "YOLO11 nano, honest split", "yolo", dict(w=Y + "honest_yolo11n-seg_640", imgsz=640)),
    "O1": ("compare", "YOLO11 nano, original split (leakage)", "yolo",
           dict(w=Y + "official_yolo11n-seg_640", imgsz=640, split="official")),
}
BOARD_NAMES = dict(devkit="ESP32 DevKit V1", cam="ESP32-CAM", s3="ESP32-S3 cam board", pi="Raspberry Pi Zero 2 W",
                   laptop="RTX 5060 (PC GPU)", compare="RTX 5060 (PC GPU)")
RADIO_MS_PER_CROP = 80.0   # helper: one 160x160 RGB close-up (77 KB) over ESP32 WiFi at ~1 MB/s


_BOARDS = []


def board_row(model, card, kind):
    if not _BOARDS:
        _BOARDS.extend(json.loads((ROOT / "runs/benchmark/boards.json").read_text(encoding="utf-8")))
    for r in _BOARDS:
        if r["model"] == Path(model).name and r["board"] == BOARD_NAMES.get(card) and r["kind"] == kind:
            return r
    return None


# ----------------------------------------------------------------------------------------------- predictors
class FomoPred:
    def __init__(self, det, math, thr=None, tiles=1):
        import torch
        import fomo
        ck = torch.load(ROOT / det / "best.pt", map_location="cpu", weights_only=False)
        self.size, self.tiles = ck["size"], tiles
        self.thr = thr or ck.get("thresholds", {}).get("full" if tiles == 1 else "tiles2", 0.85)
        if math == "float":
            self.m, _ = fomo.load(ROOT / det / "best.pt", "cpu")
        else:
            from export_tflite import TFLiteModel
            self.m = TFLiteModel(ROOT / det / "model_int8.tflite")
        self.cell = 640 / (self.size // 8) / tiles

    def __call__(self, img, key=None):
        import cv2
        import numpy as np
        import torch
        import fomo
        h, w = img.shape[:2]
        n = self.tiles
        out = []
        for ty in range(n):
            for tx in range(n):
                y0, y1, x0, x1 = h * ty // n, h * (ty + 1) // n, w * tx // n, w * (tx + 1) // n
                t = cv2.resize(img[y0:y1, x0:x1], (self.size, self.size), interpolation=cv2.INTER_AREA)
                lg = self.m(torch.from_numpy(t.astype(np.float32))[None].permute(0, 3, 1, 2))[0]
                g = self.size // 8
                out += [(c, x0 + gx / g * (x1 - x0), y0 + gy / g * (y1 - y0))
                        for c, gx, gy, _, _ in fomo.decode(lg, self.thr)]
        return out


class TwoStepPred:
    def __init__(self, det, cls, helper=False):
        import two_step as ts
        ts.CHIP_CROP = True
        self.ts = ts
        if helper:
            from laptop_helper import make_pipe, settings
            self.pipe, _ = make_pipe(det)
            self.st = settings(Path(det).name)
        else:
            self.pipe = ts.Pipeline(det, cls)
            self.st = dict(threshold=0.85, crop_factor=1.0, bg_reject=0.4, mode="classifier")
            for row in json.loads((ROOT / "runs/benchmark/two_step.json").read_text(encoding="utf-8")):
                if row["detector"] == Path(det).name and row["classifier"] == Path(cls).name:
                    self.st = row["settings"]
        self.cell = 640 / (self.pipe.dsize // 8)
        self.items = []

    def __call__(self, img, key="x"):
        s = self.st
        prob = self.pipe.det_prob(img)
        n_blobs = len(self.ts.blobs(prob, s["threshold"]))
        self.items.append(n_blobs)
        return self.pipe.predict(key, img, prob, s["threshold"], s["crop_factor"], s["bg_reject"], s["mode"])


class YoloPred:
    def __init__(self, w, imgsz, conf=None, yoloe=False):
        from ultralytics import YOLO, YOLOE
        self.cell = 640 / 12
        if yoloe:
            import zero_shot
            self.m = YOLOE(str(ROOT / w))
            names = list(zero_shot.PROMPTS)
            self.m.set_classes(names, self.m.get_text_pe(names))
            import fomo
            self.map = [fomo.NAMES.index(zero_shot.PROMPTS[n]) for n in names]
            self.conf = conf or json.loads((ROOT / "runs/benchmark/zero_shot.json").read_text())["threshold"]
            self.imgsz = 640
        else:
            self.m = YOLO(str(ROOT / w / "weights" / "best.pt"))
            self.map = None
            self.imgsz = imgsz
            self.conf = conf
            if conf is None:
                self.conf = 0.35
                for r in json.loads((ROOT / "runs/benchmark/yolo_fomo_metric.json").read_text(encoding="utf-8")):
                    if r["model"] == Path(w).name:
                        self.conf = r["threshold"]

    def __call__(self, img, key=None):
        r = self.m.predict(img[:, :, ::-1], imgsz=self.imgsz, conf=self.conf, verbose=False)[0]
        out = []
        for (x0, y0, x1, y1), c in zip(r.boxes.xyxy.tolist(), r.boxes.cls.tolist()):
            c = int(c) if self.map is None else self.map[int(c)]
            out.append((c, (x0 + x1) / 2, (y0 + y1) / 2))
        # outline of each piece (same order as out), simplified to a few dozen points, in image pixels
        self.last_polys = []
        if r.masks is not None:
            import cv2
            import numpy as np
            for xy in r.masks.xy:
                if len(xy) >= 3:
                    xy = cv2.approxPolyDP(np.asarray(xy, np.float32).reshape(-1, 1, 2), 1.5, True).reshape(-1, 2)
                self.last_polys.append(np.round(xy, 1).tolist())
        return out


def make(opt, args):
    card, label, kind, p = OPTIONS[opt]
    if kind == "fomo":
        return FomoPred(p["det"], args.math, args.threshold, args.tiles)
    if kind == "two":
        return TwoStepPred(p["det"], p["cls"])
    if kind == "helper":
        return TwoStepPred(p["det"], None, helper=True)
    if kind == "yolo":
        if not (ROOT / p["w"] / "weights" / "best.pt").exists():
            raise FileNotFoundError(f"{p['w']} is not trained yet")
        return YoloPred(p["w"], p["imgsz"], args.threshold)
    return YoloPred(p["w"], 640, args.threshold, yoloe=True)


# ----------------------------------------------------------------------------------------------- scoring
def score(pred, cell, split="honest"):
    import cv2
    import numpy as np
    import fomo
    fomo.DATA = ROOT / "data" / split      # test pictures of this split (O1: the original split)
    k = fomo.NC - 1
    acc = {ca: [np.zeros(k), np.zeros(k), np.zeros(k)] for ca in (True, False)}
    t0 = time.time()
    files = sorted((fomo.DATA / "test" / "images").iterdir())
    for p in files:
        img = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
        h, w = img.shape[:2]
        objs = fomo.read_labels(fomo.DATA / "test" / "labels" / (p.stem + ".txt"), w, h)
        gts = [(c, *xy.min(0), *xy.max(0)) for c, xy in objs]
        pr = pred(img, p.stem)
        for ca in (True, False):
            for a, b in zip(acc[ca], fomo.match(pr, gts, cell, ca)):
                a += b
    res = {}
    for ca, name in ((True, "names"), (False, "finds")):
        tp, fp, fn = acc[ca]
        res[name] = round(100 * 2 * tp.sum() / max(2 * tp.sum() + fp.sum() + fn.sum(), 1), 1)
        if ca:
            P, R = tp / np.maximum(tp + fp, 1), tp / np.maximum(tp + fn, 1)
            F = 2 * P * R / np.maximum(P + R, 1e-9)
            res["per_material"] = {fomo.NAMES[i]: round(100 * float(F[i])) for i in range(k)}
    # false alarms on clean test sand (2x2 mosaics of litter-free patches, ~1.1 m each)
    g = sorted((ROOT / "data/sim_assets/test/ground").glob("*.jpg"))
    n_fa, area = 0, 0.0
    for i in range(0, len(g) - 3, 4):
        ims = [cv2.cvtColor(cv2.imread(str(x)), cv2.COLOR_BGR2RGB) for x in g[i:i + 4]]
        mos = np.vstack([np.hstack(ims[:2]), np.hstack(ims[2:])])
        n_fa += len(pred(mos, f"fa{i}"))
        area += (mos.shape[0] * 0.0022) ** 2
    res["false_alarms"] = round(100 * n_fa / max(area, 1e-6), 1)
    res["pc_seconds"] = round(time.time() - t0)
    return res


def card_ms(opt, items=0.0, tiles=1):
    """Estimated time per picture on the real card, in ms (None if unknown).
    items = close-ups named in this picture (two-step: classifier runs, helper: WiFi sends)."""
    card, _, kind, p = OPTIONS[opt]
    if kind in ("fomo", "two", "helper"):
        d = board_row(p["det"], card, "fomo")
        if d is None:
            return None
        t = d["time_ms"] * tiles ** 2
        if kind == "two":
            c = board_row(p["cls"], card, "cls")
            t += items * (c["time_ms"] if c else 0)
        if kind == "helper":
            t += items * RADIO_MS_PER_CROP
        return t
    if kind == "yolo":
        d = board_row(p["w"], card, "yolo")
        return d["time_ms"] if d else None
    return None


def speed_memory(opt, pred):
    card, _, kind, p = OPTIONS[opt]
    import numpy as np
    if kind in ("fomo", "two", "helper"):
        d = board_row(p["det"], card, "fomo")
        if d is None:
            return "-", "-"
        mem = d["memory"]["arena_kb"] if d.get("memory") else None
        where = d["memory"]["where"] if d.get("memory") else ""
        items = float(np.mean(pred.items)) if getattr(pred, "items", None) else 0
        t = card_ms(opt, items, getattr(pred, "tiles", 1))
        if kind == "two":
            c = board_row(p["cls"], card, "cls")
            if c and c.get("memory") and mem:
                mem = max(mem, c["memory"]["arena_kb"])
                where += " " + c["memory"]["where"]      # PSRAM if either model needs it
        txt_t = f"~{t:.0f} ms" + (f" ({items:.1f} close-ups)" if kind != "fomo" else "")
        txt_m = f"{mem} KB {'PSRAM' if 'PSRAM' in where else 'fast'}" if mem else "-"
        return txt_t, txt_m
    if kind == "yolo":
        d = board_row(p["w"], card, "yolo")
        return (f"~{d['time_ms']:.0f} ms" if d else ("Jetson: see README" if card == "jetson" else "-")), "-"
    return "GPU", "-"


def run_on_input(opts, args):
    """Draw detections on your own photos / video."""
    import cv2
    import fomo
    src = Path(args.input)
    out_dir = ROOT / "runs" / "test_bench" / "input"
    out_dir.mkdir(parents=True, exist_ok=True)
    colors = [(0, 140, 255), (255, 0, 255), (255, 255, 0), (0, 0, 255), (128, 128, 128), (0, 255, 0), (19, 69, 139)]
    preds = {o: make(o, args) for o in opts}

    def annotate(frame_bgr, tag):
        rgb = cv2.cvtColor(frame_bgr, cv2.COLOR_BGR2RGB)
        h, w = rgb.shape[:2]
        tp = args.tile_px or min(h, w)
        outs = {}
        for o, pred in preds.items():
            im = frame_bgr.copy()
            n = 0
            for y0 in range(0, h - tp + 1, tp):
                for x0 in range(0, w - tp + 1, tp):
                    tile = cv2.resize(rgb[y0:y0 + tp, x0:x0 + tp], (640, 640), interpolation=cv2.INTER_AREA)
                    for c, x, y in pred(tile, f"{tag}_{y0}_{x0}"):
                        px, py = int(x0 + x * tp / 640), int(y0 + y * tp / 640)
                        cv2.circle(im, (px, py), max(6, tp // 40), colors[c], 2)
                        cv2.putText(im, fomo.NAMES[c], (px + 8, py - 8), cv2.FONT_HERSHEY_SIMPLEX, 0.5, colors[c], 1)
                        n += 1
            cv2.putText(im, f"{o}: {OPTIONS[o][1]}  ({n} items)", (10, 25), cv2.FONT_HERSHEY_SIMPLEX, 0.7,
                        (255, 255, 255), 2)
            outs[o] = (im, n)
        return outs

    if src.is_dir():
        for p in sorted(src.iterdir()):
            fr = cv2.imread(str(p))
            if fr is None:
                continue
            for o, (im, n) in annotate(fr, p.stem).items():
                cv2.imwrite(str(out_dir / f"{p.stem}_{o}.jpg"), im)
                print(f"{p.name} {o}: {n} items")
    else:
        cap = cv2.VideoCapture(str(src))
        fps = cap.get(cv2.CAP_PROP_FPS) or 25
        writers, i = {}, 0
        while True:
            ok, fr = cap.read()
            if not ok:
                break
            if i % max(1, args.every) == 0:
                for o, (im, n) in annotate(fr, f"f{i}").items():
                    if o not in writers:
                        writers[o] = cv2.VideoWriter(str(out_dir / f"{src.stem}_{o}.mp4"),
                                                     cv2.VideoWriter_fourcc(*"mp4v"), fps / max(1, args.every),
                                                     (im.shape[1], im.shape[0]))
                    writers[o].write(im)
            i += 1
        for wr in writers.values():
            wr.release()
    print("annotated output in", out_dir)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--option", nargs="*", default=[])
    ap.add_argument("--card", default=None, help="devkit | cam | s3 | pi | laptop | jetson | compare")
    ap.add_argument("--math", default="chip", choices=["chip", "fast", "float"],
                    help="chip models: chip-exact int8 (default), PC fast int8, or float")
    ap.add_argument("--threshold", type=float, default=None)
    ap.add_argument("--tiles", type=int, default=1, choices=[1, 2])
    ap.add_argument("--input", default=None, help="folder of photos or a video file")
    ap.add_argument("--tile-px", type=int, default=None, help="with --input: pixels showing ~1.4 m of beach")
    ap.add_argument("--every", type=int, default=5, help="with a video: use every N-th frame")
    args = ap.parse_args()
    os.environ["TFLITE_REF"] = "1" if args.math == "chip" else "0"
    if args.list:
        for k, (card, label, kind, _) in OPTIONS.items():
            print(f"{k:3s} {card:7s} {label}")
        return
    opts = args.option or [k for k, v in OPTIONS.items() if v[0] == args.card]
    if args.input:
        return run_on_input(opts, args)
    rows = []
    for o in opts:
        try:
            pred = make(o, args)
        except FileNotFoundError as e:
            print(f"{o}: skipped ({e})")
            continue
        split = OPTIONS[o][3].get("split", "honest")
        r = score(pred, pred.cell, split)
        t, m = speed_memory(o, pred)
        setting = f"math={args.math}" + (f", tiles={args.tiles}" if args.tiles > 1 else "") + \
                  (f", threshold={args.threshold}" if args.threshold else "") + \
                  (f", test={split} split" if split != "honest" else "")
        rows.append(f"| {o} | {OPTIONS[o][1]} | {r['finds']} | {r['names']} | {r['false_alarms']} | {t} | {m} | "
                    f"{setting} |")
        print(rows[-1], "|", r["per_material"], flush=True)
    if rows:
        out = ROOT / "runs" / "test_bench"
        out.mkdir(parents=True, exist_ok=True)
        f = out / "results.md"
        head = ("| Option | What | Finds | Names | False alarms /100 m² | Time per picture (card) | Memory | "
                "Settings |\n|---|---|---|---|---|---|---|---|\n")
        old = f.read_text(encoding="utf-8") if f.exists() else head
        f.write_text(old + "\n".join(rows) + "\n", encoding="utf-8")
        print("saved to", f)


if __name__ == "__main__":
    main()
