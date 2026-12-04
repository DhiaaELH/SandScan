"""
Old model (our data only) vs new model (+ extra TACO / BeachLitter data), on the SAME honest test pictures.
Writes runs/plus_comparison.md and says, per model, which one to keep. Nothing is deleted or replaced.

  python scripts/compare_plus.py            (YOLO models are re-tested on the GPU, ~1 min each)
"""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MIN_GAIN = 0.5   # points; smaller differences are within run-to-run noise -> keep the old model

# (kind, board, old run, new run)
PAIRS = [
    ("fomo", "ESP32 DevKit", "runs/fomo/devkit_mnv4s050_96_stem16_kd", "runs/fomo/devkit_mnv4s050_96_stem16_kd_plus"),
    ("fomo", "ESP32-CAM", "runs/fomo/cam_mnv4s_96_kd", "runs/fomo/cam_mnv4s_96_kd_plus"),
    ("fomo", "ESP32-S3 / Pi", "runs/fomo/s3_mnv4s_128_kd", "runs/fomo/s3_mnv4s_128_kd_plus"),
    ("fomo", "teacher (PC)", "runs/fomo/teacher_effb3_96", "runs/fomo/teacher_effb3_96_plus"),
    ("cls", "ESP32 DevKit + CAM", "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd", "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd_plus"),
    ("cls", "ESP32-S3 / Pi", "runs/cls/s3_mnv4s_96_kd", "runs/cls/s3_mnv4s_96_kd_plus"),
    ("cls", "teacher (PC)", "runs/cls/teacher_convnext_tiny_160", "runs/cls/teacher_convnext_tiny_160_plus"),
    ("yolo", "Pi Zero 2 W", "runs/yolo/honest_yolo26n-seg_320_cp", "runs/yolo/honest_plus_yolo26n-seg_320_cp"),
    ("yolo", "laptop GPU", "runs/yolo/honest_yolo26s-seg_640_cp", "runs/yolo/honest_plus_yolo26s-seg_640_cp"),
]


def load(p):
    p = ROOT / p
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() else None


def fomo_scores(run):
    """int8 (what the chip runs) when exported, else float. Returns dict of points or None."""
    q = load(f"{run}/quant_check.json")
    if q:
        r = q["int8"]
        return dict(main=100 * r["class"]["f1"], litter=100 * r["litter"]["f1"],
                    false_alarms=q.get("int8_false_alarms_per_100m2"), per_class=r["per_class_f1"], kind="int8")
    r = load(f"{run}/results.json")
    if r:
        t = r["test_full"]
        return dict(main=100 * t["class"]["f1"], litter=100 * t["litter"]["f1"],
                    false_alarms=r.get("false_alarms_per_100m2_clean_beach"), per_class=t["per_class_f1"],
                    kind="float")
    return None


def cls_scores(run):
    q = load(f"{run}/quant_check.json")
    if q:
        r, kind = q["int8"], "int8"
    else:
        r = (load(f"{run}/results.json") or {}).get("test")
        kind = "float"
        if not r:
            return None
    names = ["Background", "Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
    return dict(main=100 * r["macro_f1"], litter=100 * r["accuracy"], false_alarms=None,
                per_class=dict(zip(names, r["per_class_f1"])), kind=kind)


def yolo_scores(run):
    w = ROOT / run / "weights" / "best.pt"
    if not w.exists():
        return None
    from ultralytics import YOLO
    imgsz = 640                      # read the training picture size from the run's args.yaml
    y = ROOT / run / "args.yaml"
    if y.exists():
        for line in y.read_text(encoding="utf-8").splitlines():
            if line.startswith("imgsz:"):
                imgsz = int(line.split(":")[1])
    m = YOLO(w).val(data=str(ROOT / "data" / "honest" / "data.yaml"), split="test", imgsz=imgsz, plots=False,
                    verbose=False, project=str(ROOT / "runs" / "yolo"), name="_compare_tmp", exist_ok=True)
    return dict(main=100 * m.box.map50, litter=100 * m.seg.map50, false_alarms=None, per_class=None, kind="float")


def main():
    get = dict(fomo=fomo_scores, cls=cls_scores, yolo=yolo_scores)
    head = dict(fomo=("class F1", "litter F1"), cls=("macro-F1", "accuracy"), yolo=("box mAP50", "mask mAP50"))
    rows = ["| Model | Board | Score | Old | New | Change | Keep |", "|---|---|---|---|---|---|---|"]
    detail = []
    for kind, board, old, new in PAIRS:
        a, b = get[kind](old), get[kind](new)
        if a is None:
            continue
        name = Path(old).name
        if b is None:
            rows.append(f"| {kind} {name} | {board} | {head[kind][0]} | {a['main']:.1f} | not trained | | old |")
            continue
        d = b["main"] - a["main"]
        keep = "**new**" if d >= MIN_GAIN else "old"
        rows.append(f"| {kind} {name} | {board} | {head[kind][0]} | {a['main']:.1f} | {b['main']:.1f} | "
                    f"{d:+.1f} | {keep} |")
        rows.append(f"| | | {head[kind][1]} | {a['litter']:.1f} | {b['litter']:.1f} | {b['litter'] - a['litter']:+.1f} | |")
        if a["false_alarms"] is not None and b["false_alarms"] is not None:
            rows.append(f"| | | false alarms /100 m² | {a['false_alarms']:.1f} | {b['false_alarms']:.1f} | "
                        f"{b['false_alarms'] - a['false_alarms']:+.1f} | |")
        if a["per_class"] and b["per_class"]:
            detail.append(f"- {kind} {name} ({b['kind']}): " + ", ".join(
                f"{k} {100 * a['per_class'][k]:.0f}→{100 * b['per_class'][k]:.0f}" for k in a["per_class"]))
    md = ("# Extra data: old vs new on the same honest test pictures\n\n"
          f"'Keep new' only when the main score rises by at least {MIN_GAIN} points.\n"
          "Old models are never deleted; see scripts/baseline.py to restore them.\n\n"
          + "\n".join(rows) + "\n\n## Per material (F1 %, old→new)\n\n" + "\n".join(detail) + "\n")
    (ROOT / "runs" / "plus_comparison.md").write_text(md, encoding="utf-8")
    print(md)


if __name__ == "__main__":
    main()
