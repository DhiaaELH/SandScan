"""
Copy a converted FOMO model into the ESP32 firmware project, plus one test picture and settings.

Usage:  python scripts/make_firmware_assets.py runs/fomo/<name>  [firmware/litter_fomo]
Writes: main/model_data.h, main/test_image.h, main/model_config.h
"""
import sys
from pathlib import Path

import cv2
import numpy as np
import torch

ROOT = Path(__file__).resolve().parents[1]
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]


def main():
    run = Path(sys.argv[1])
    fw = Path(sys.argv[2]) if len(sys.argv) > 2 else ROOT / "firmware" / "litter_fomo"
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
               "static const char* kClassNames[] = {" + ", ".join(f'"{n}"' for n in ck["classes"]) + "};"]
        (main_dir / "model_config.h").write_text("\n".join(cfg) + "\n", encoding="utf-8")
        print(f"firmware assets written to {main_dir} (classifier {run.name}, {size}px)")
        return

    # a test picture that contains litter, shrunk to the model size
    test_dir = ROOT / "data" / "honest" / "test"
    for p in sorted((test_dir / "images").iterdir()):
        lab = (test_dir / "labels" / (p.stem + ".txt")).read_text().split("\n")
        if len([l for l in lab if l.strip()]) >= 3:
            break
    img = cv2.resize(cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB), (size, size), interpolation=cv2.INTER_AREA)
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
    ]
    (main_dir / "model_config.h").write_text("\n".join(cfg) + "\n", encoding="utf-8")
    print(f"firmware assets written to {main_dir} (model {run.name}, {size}px, threshold {thr})")
    print("test image:", p.name, "| truth:", "; ".join(gt))


if __name__ == "__main__":
    main()
