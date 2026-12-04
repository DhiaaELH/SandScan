"""
Safety copy of today's models ("baseline") so we can always go back.

  python scripts/baseline.py save       copy the current models + firmware model files to runs/baseline_2026-12-04/
  python scripts/baseline.py list       show what is in the safety copy
  python scripts/baseline.py restore    put the saved models + firmware model files back (overwrites the live ones)

New models trained on the extra data get NEW names (ending in _plus), so they never overwrite these anyway;
the copy also protects against accidental deletion and keeps the firmware's model files.
"""
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SNAP = ROOT / "runs" / "baseline_2026-12-04"
MODELS = [
    "runs/fomo/teacher_effb3_96", "runs/fomo/devkit_mnv4s050_96_stem16_kd", "runs/fomo/cam_mnv4s_96_kd",
    "runs/fomo/s3_mnv4s_128_kd",
    "runs/cls/teacher_convnext_tiny_160", "runs/cls/devkit_mnv4s050_96_stem16_kd",
    "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd", "runs/cls/s3_mnv4s_96_kd",
    "runs/yolo/honest_yolo26n-seg_320_cp", "runs/yolo/honest_yolo26s-seg_640_cp",
    "runs/benchmark",
]
FIRMWARE = ["firmware/litter_fomo/main"]          # model_data / settings the chip program is built with
SKIP = shutil.ignore_patterns("tf", "*.onnx", "last.pt", "calib*.npy", "build*")   # re-creatable, large


def save():
    SNAP.mkdir(parents=True, exist_ok=True)
    for rel in MODELS + FIRMWARE:
        src, dst = ROOT / rel, SNAP / rel
        if not src.exists():
            print("  (not found, skipped)", rel)
            continue
        if dst.exists():
            shutil.rmtree(dst)
        shutil.copytree(src, dst, ignore=SKIP)
        print("  saved", rel)
    print("safety copy in", SNAP)


def restore():
    for rel in MODELS + FIRMWARE:
        src, dst = SNAP / rel, ROOT / rel
        if src.exists():
            shutil.copytree(src, dst, dirs_exist_ok=True)
            print("  restored", rel)
    print("restored from", SNAP, "- rebuild the firmware to use them on a chip")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
    if cmd == "save":
        save()
    elif cmd == "restore":
        restore()
    else:
        for p in sorted(SNAP.rglob("*")) if SNAP.exists() else []:
            if p.is_file() and p.suffix in (".pt", ".tflite", ".json"):
                print(p.relative_to(SNAP))
