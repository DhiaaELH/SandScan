"""
Train a YOLO segmentation model (detection + classification + outlines) on the GPU.

Examples:
  python scripts/train_yolo.py --split honest --model yolo11n-seg.pt
  python scripts/train_yolo.py --split official --model yolo11n-seg.pt
  python scripts/train_yolo.py --split honest --model yolo26n-seg.pt --imgsz 320   # Raspberry Pi Zero 2 W size

Energy/CO2 of training is logged with CodeCarbon into runs/yolo/<name>/emissions.csv
"""
import argparse
from pathlib import Path

from ultralytics import YOLO

ROOT = Path(__file__).resolve().parents[1]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--split", default="honest", choices=["honest", "official", "honest_plus"])
    ap.add_argument("--model", default="yolo11n-seg.pt")
    ap.add_argument("--imgsz", type=int, default=640)
    ap.add_argument("--epochs", type=int, default=100)
    ap.add_argument("--batch", type=int, default=16)
    ap.add_argument("--resume", action="store_true", help="continue an interrupted run")
    ap.add_argument("--workers", type=int, default=2, help="image-loading helpers (each costs ~0.6 GB RAM on Windows)")
    ap.add_argument("--copy-paste", type=float, default=0.0, help="paste objects between pictures (segment models)")
    ap.add_argument("--mixup", type=float, default=0.0)
    ap.add_argument("--distill", default=None, help="teacher weights (same YOLO family) for knowledge distillation")
    ap.add_argument("--tag", default="", help="suffix for the run name")
    args = ap.parse_args()

    name = f"{args.split}_{Path(args.model).stem}_{args.imgsz}{args.tag}"
    out = ROOT / "runs" / "yolo"
    (out / name).mkdir(parents=True, exist_ok=True)

    try:
        from codecarbon import EmissionsTracker
        tracker = EmissionsTracker(project_name=name, output_dir=str(out / name), log_level="error")
        tracker.start()
    except Exception as e:  # never block training because of the energy logger
        print("CodeCarbon not running:", e)
        tracker = None

    last = out / name / "weights" / "last.pt"
    if args.resume and last.exists():
        print("Resuming from", last)
        YOLO(last).train(resume=True, workers=args.workers)
    else:
        model = YOLO(args.model)
        model.train(
            data=str(ROOT / "data" / args.split / "data.yaml"),
            imgsz=args.imgsz, epochs=args.epochs, batch=args.batch,
            project=str(out), name=name, exist_ok=True,
            workers=args.workers, seed=0, patience=40, cos_lr=True,
            degrees=90, flipud=0.5, fliplr=0.5,   # drone images have no "up": rotate/flip freely
            copy_paste=args.copy_paste, mixup=args.mixup,
            plots=True,
            **({"distill_model": args.distill} if args.distill else {}),
        )

    if tracker:
        kg = tracker.stop()
        print(f"Training emissions: {kg * 1000:.1f} g CO2eq")

    # final exam on the test pile
    best = YOLO(out / name / "weights" / "best.pt")
    m = best.val(data=str(ROOT / "data" / args.split / "data.yaml"), split="test", imgsz=args.imgsz,
                 project=str(out), name=name + "_test", exist_ok=True)
    print(f"TEST  box mAP50={m.box.map50:.3f}  box mAP50-95={m.box.map:.3f}  "
          f"mask mAP50={m.seg.map50:.3f}  mask mAP50-95={m.seg.map:.3f}")


if __name__ == "__main__":
    main()
