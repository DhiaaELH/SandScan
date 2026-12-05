"""
Copy a converted FOMO model into the ESP32 firmware project, plus one test picture and settings.

Usage:  python scripts/make_firmware_assets.py runs/fomo/<name>  [firmware/litter_fomo]
        python scripts/make_firmware_assets.py runs/fomo/<name> --cls runs/cls/<name>     # TWO-STEP build
        python scripts/make_firmware_assets.py runs/fomo/<name> --helper                  # LAPTOP-HELPER build
Writes: main/model_data.h, main/test_image.h, main/model_config.h
        (two-step also: main/cls_model_data.h, main/test_image_full.h = the full 640 px test picture in flash,
         and the PC int8 answer for that picture so the chip can be checked against it)
"""
import json
import sys
from pathlib import Path

import cv2
import numpy as np
import torch

ROOT = Path(__file__).resolve().parents[1]
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]


def two_step_assets(run, cls_run, main_dir, img_full, thr):
    """Second model + full-resolution test picture + settings (from runs/benchmark/two_step.json) + PC answer."""
    sys.path.insert(0, str(ROOT / "scripts"))
    import two_step as ts
    ck = torch.load(cls_run / "best.pt", map_location="cpu", weights_only=False)
    st = dict(threshold=thr, crop_factor=1.0, bg_reject=0.4, mode="classifier")
    for row in json.loads((ROOT / "runs" / "benchmark" / "two_step.json").read_text(encoding="utf-8")):
        if row["detector"] == run.name and row["classifier"] == cls_run.name:
            st = row["settings"]
    txt = (cls_run / "model_int8.h").read_text(encoding="utf-8")
    txt = txt.replace("g_model_len", "g_cls_model_len").replace("g_model[]", "g_cls_model[]")
    (main_dir / "cls_model_data.h").write_text(txt, encoding="utf-8")
    data = img_full.astype(np.uint8).tobytes()
    lines = ["#pragma once", "#include <cstdint>", f"// full-resolution test picture {img_full.shape[1]}x{img_full.shape[0]} RGB",
             "const uint8_t g_test_full[] = {"]
    lines += ["  " + ",".join(str(b) for b in data[i:i + 32]) + "," for i in range(0, len(data), 32)]
    lines.append("};")
    (main_dir / "test_image_full.h").write_text("\n".join(lines) + "\n", encoding="utf-8")
    # what the PC computes (int8 models, firmware crop method) for this picture
    ts.CHIP_CROP = True
    pipe = ts.Pipeline(str(run.relative_to(ROOT)), str(cls_run.relative_to(ROOT)))
    prob = pipe.det_prob(img_full)
    preds = pipe.predict("fw", img_full, prob, st["threshold"], st["crop_factor"], st["bg_reject"], st["mode"])
    expect = "; ".join(f"{NAMES[c]} at cell ({x / (640 / (prob.shape[1])):.1f},{y / (640 / (prob.shape[1])):.1f})"
                       for c, x, y in preds) or "nothing"
    cfg = ["#define TWO_STEP 1", f"#define CLS_NAME \"{cls_run.name}\"", f"#define CLS_SIZE {ck['size']}",
           f"#define FULL_SIZE {img_full.shape[0]}", f"#define CROP_F {st['crop_factor']:.2f}f",
           f"#define BG_REJECT {st['bg_reject']:.2f}f", f"#define CLS_MODE_PRODUCT {int(st['mode'] == 'product')}",
           f'#define TWO_STEP_PC_EXPECT "{expect}"']
    print("two-step:", cls_run.name, st, "| PC int8 answer:", expect)
    return cfg, st["threshold"]


def helper_config(run, thr):
    """Laptop-helper build: the chip only finds litter; settings from runs/benchmark/hybrid.json."""
    key = {"devkit_mnv4s050_96_stem16_kd": "A DevKit finds, laptop names",
           "cam_mnv4s_96_kd": "B ESP32-S3 finds, laptop names"}.get(run.name)
    st = dict(threshold=thr, crop_factor=1.0)
    hy = json.loads((ROOT / "runs" / "benchmark" / "hybrid.json").read_text(encoding="utf-8"))
    if key in hy:
        st = hy[key]["settings"]
    print("helper build:", run.name, st)
    return ["#define TWO_STEP 0", "#define HELPER 1", f"#define CROP_F {st['crop_factor']:.2f}f",
            "#define HELPER_CROP 160   // close-up size sent to the laptop = input size of its ConvNeXt namer"], st["threshold"]


def main():
    args = [a for a in sys.argv[1:]]
    helper = "--helper" in args
    if helper:
        args.remove("--helper")
    cls_run = None
    if "--cls" in args:
        i = args.index("--cls")
        cls_run = Path(args[i + 1]).resolve()
        del args[i:i + 2]
    run = Path(args[0]).resolve()
    fw = Path(args[1]) if len(args) > 1 else ROOT / "firmware" / "litter_fomo"
    main_dir = fw / "main"
    ck = torch.load(run / "best.pt", map_location="cpu", weights_only=False)
    size = ck["size"]
    thr = ck.get("thresholds", {}).get("full", 0.85)

    (main_dir / "model_data.h").write_text((run / "model_int8.h").read_text(encoding="utf-8"), encoding="utf-8")

    if "classes" in ck:   # classifier: test picture = one cropped test object
        p = sorted((ROOT / "data" / "cls" / "test" / "Glass").glob("*.jpg"))[0]
        img = cv2.resize(cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB), (size, size), interpolation=cv2.INTER_AREA)
        data = img.astype(np.uint8).tobytes()
        lines = [f"// {p.name} (classifier test crop) {size}x{size} RGB", "#pragma once", "#include <cstdint>",
                 "const uint8_t g_test_image[] = {"]
        lines += ["  " + ", ".join(str(b) for b in data[i:i + 24]) + "," for i in range(0, len(data), 24)]
        lines += ["};", 'const char* g_test_truth = "Glass (one cropped object)";']
        (main_dir / "test_image.h").write_text("\n".join(lines) + "\n", encoding="utf-8")
        cfg = ["#pragma once", f"#define MODEL_NAME \"{run.name}\"", f"#define IMG_SIZE {size}", "#define GRID 1",
               f"#define NUM_CLASSES {len(ck['classes'])}", "#define DETECT_THRESHOLD 0.5f",
               "static const char* kClassNames[] = {" + ", ".join(f'"{n}"' for n in ck["classes"]) + "};",
               "#define TWO_STEP 0", "#define HELPER 0"]
        (main_dir / "model_config.h").write_text("\n".join(cfg) + "\n", encoding="utf-8")
        print(f"firmware assets written to {main_dir} (classifier {run.name}, {size}px)")
        return

    # a test picture that contains litter, shrunk to the model size
    test_dir = ROOT / "data" / "honest" / "test"
    for p in sorted((test_dir / "images").iterdir()):
        lab = (test_dir / "labels" / (p.stem + ".txt")).read_text().split("\n")
        if len([l for l in lab if l.strip()]) >= 3:
            break
    img_full = cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB)
    img = cv2.resize(img_full, (size, size), interpolation=cv2.INTER_AREA)
    extra = ["#define TWO_STEP 0", "#define HELPER 0"]
    if cls_run is not None:
        extra, thr = two_step_assets(run, cls_run, main_dir, img_full, thr)
        extra.append("#define HELPER 0")
    elif helper:
        extra, thr = helper_config(run, thr)
    gt = []
    for l in lab:
        if l.strip():
            v = l.split()
            xy = np.array(list(map(float, v[1:]))).reshape(-1, 2).mean(0) * size / 8
            gt.append(f"{NAMES[int(v[0])]} at cell ({xy[0]:.1f},{xy[1]:.1f})")
    data = img.astype(np.uint8).tobytes()
    lines = [f"// {p.name} resized to {size}x{size} RGB",
             "// ground truth: " + "; ".join(gt),
             "#pragma once", "#include <cstdint>", "const uint8_t g_test_image[] = {"]
    for i in range(0, len(data), 24):
        lines.append("  " + ", ".join(str(b) for b in data[i:i + 24]) + ",")
    lines.append("};")
    lines.append(f'const char* g_test_truth = "{"; ".join(gt)}";')
    (main_dir / "test_image.h").write_text("\n".join(lines) + "\n", encoding="utf-8")

    cfg = [
        "#pragma once",
        f"#define MODEL_NAME \"{run.name}\"",
        f"#define IMG_SIZE {size}",
        f"#define GRID {size // 8}",
        f"#define NUM_CLASSES {len(NAMES) + 1}   // background + 7",
        f"#define DETECT_THRESHOLD {thr:.2f}f",
        "static const char* kClassNames[] = {\"Background\", " + ", ".join(f'"{n}"' for n in NAMES) + "};",
    ] + extra
    (main_dir / "model_config.h").write_text("\n".join(cfg) + "\n", encoding="utf-8")
    print(f"firmware assets written to {main_dir} (model {run.name}, {size}px, threshold {thr})")
    print("test image:", p.name, "| truth:", "; ".join(gt))


if __name__ == "__main__":
    main()
