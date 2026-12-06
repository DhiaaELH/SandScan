"""SandScan final model for GREENATHON Coastal-FoundationSeg: YOLO26s-seg, 640x640, one desktop GPU, one night.

Reuses pipeline.py (data prep + balancing, SAM 2.1 teacher, COCO mask mAP / mIoU evaluation, exports) and
run_desktop.py (single-GPU settings, quantization check, F1 table, final folder) without changing them.
Only the experiment plan is new: a baseline with default Ultralytics settings, then two contributions measured
one at a time (ablation):

  s_base  P2 baseline   YOLO26s-seg, balanced data, human masks, DEFAULT Ultralytics augmentation
  s_aug   + nadir aug   drone pictures are taken straight down: no "up" direction -> random rotation
                        (+-90 deg) + vertical flips (the default only flips left-right)
  s_sam   + SAM 2       same, trained on the SAM 2.1 teacher masks (box prompt, kept when IoU with the
                        human mask >= 0.5); valid / test keep the human masks -> FINAL recipe, 3 seeds
  y11s_sam              YOLO11s-seg with the final recipe (multi-architecture comparison, same conditions)

  .venv\\Scripts\\python challenge\\kaggle\\opus.py --team TEAMNAME [--hours 0.8] [--budget 6.5] [--jobs a,b]
The final model is chosen on VALID only. Results: challenge/kaggle/_local/out/ (opus.log, summary.md, f1.md, final/).
"""
import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import pipeline as P  # noqa: E402
import run_desktop as R  # noqa: E402

QUEUE = ["sam_refine", "s_sam_s0", "s_base_s0", "s_aug_s0", "s_sam_s1", "s_sam_s2", "y11s_sam_s0", "export_best"]
ARCH = {"s": "yolo26s-seg.pt", "y11s": "yolo11s-seg.pt"}
DEFAULT_AUG = dict(degrees=0.0, flipud=0.0, fliplr=0.5, copy_paste=0.0)     # Ultralytics defaults
NADIR_AUG = dict(degrees=90.0, flipud=0.5, fliplr=0.5, copy_paste=0.0)      # copy-paste: no gain in our earlier runs
T0 = time.time()


def log(*a):
    msg = time.strftime("%H:%M:%S") + f" [{(time.time() - T0) / 3600:4.2f} h] " + " ".join(map(str, a))
    print(msg, flush=True)
    with open(P.OUT / "opus.log", "a", encoding="utf-8") as f:
        f.write(msg + "\n")


def is_training(job):
    return job.startswith(("s_", "y11s_"))


def train_job(job):
    """same steps as pipeline.yolo_job (train, valid + test scores, COCO evaluation), with the recipe of `job`"""
    import numpy as np
    from ultralytics import YOLO
    arch_key, recipe, seed = job.split("_")[0], job.split("_")[1], int(job.rsplit("_s", 1)[1])
    # samdef = SAM 2 masks with the default augmentation (after s_sam_s0: nadir rotation slowed 9-epoch training)
    data = (P.DATA / "balanced_sam" if recipe.startswith("sam") else P.DATA / "balanced") / "data.yaml"
    aug = DEFAULT_AUG if recipe in ("base", "samdef") else NADIR_AUG
    run = P.OUT / "runs" / job
    t = time.time()
    last = run / "weights" / "last.pt"
    if os.environ.get("OPUS_RESUME") == "1" and last.exists():     # after a crash (16 GB RAM): continue, same schedule
        YOLO(str(last)).train(resume=True)
    else:
        YOLO(ARCH[arch_key]).train(data=str(data), imgsz=640, seed=seed, project=str(P.OUT / "runs"), name=job,
                                   exist_ok=True, patience=1000, plots=True, cos_lr=True, deterministic=False,
                                   warmup_epochs=1,   # short runs: the default 3 warm-up epochs would waste a third of them
                                   epochs=int(os.environ.get("OPUS_EPOCHS", "9")), **aug)
    train_s = time.time() - t
    (run / "weights" / "last.pt").unlink(missing_ok=True)
    m = YOLO(str(run / "weights" / "best.pt"))
    human = str(P.DATA / "balanced" / "data.yaml")          # scores always against the human masks
    vtest = m.val(data=human, split="test", imgsz=640, batch=16, conf=0.001, device=0, plots=False,
                  project=str(run), name="val_test", exist_ok=True)
    vval = m.val(data=human, split="val", imgsz=640, batch=16, conf=0.001, device=0, plots=False,
                 project=str(run), name="val_valid", exist_ok=True)

    def predict(paths):
        out = []
        for r in m.predict([str(p) for p in paths], imgsz=640, conf=0.001, iou=0.7, max_det=100,
                           retina_masks=True, device=0, verbose=False):
            if r.masks is None or len(r.boxes) == 0:
                out.append((np.zeros((0, *r.orig_shape), bool), [], [], []))
                continue
            out.append((r.masks.data.cpu().numpy() > 0.5, r.boxes.cls.cpu().numpy().astype(int),
                        r.boxes.conf.cpu().numpy(), r.boxes.xyxy.cpu().numpy()))
        return out

    res = P.evaluate(predict, run)
    try:
        info = m.info(verbose=True)
        params, gflops = int(info[1]), float(info[3])
    except Exception:
        params = gflops = None
    met = {"job": job, "arch": ARCH[arch_key], "recipe": recipe, "augmentation": aug, "seed": seed, "data": str(data),
           "train_hours": train_s / 3600,
           "epochs_done": len(open(run / "results.csv").read().splitlines()) - 1 if (run / "results.csv").exists() else None,
           "params": params, "GFLOPs_640": gflops,
           "ultra_valid": {"mask_mAP50_95": float(vval.seg.map), "mask_mAP50": float(vval.seg.map50),
                           "box_mAP50_95": float(vval.box.map)},
           "ultra_test": {"mask_mAP50_95": float(vtest.seg.map), "mask_mAP50": float(vtest.seg.map50),
                          "box_mAP50_95": float(vtest.box.map)},
           **res}
    P.wjson(run / "metrics.json", met)


def child(job):
    R.apply_settings()
    R.gpu_train_settings()
    if is_training(job):
        train_job(job)
    else:
        P.run_job(job)


def done(job):
    if is_training(job):
        return (P.OUT / "runs" / job / "metrics.json").exists()
    if job == "sam_refine":
        return (P.DATA / "balanced_sam" / "data.yaml").exists()
    return False


def run(job, results, budget_h):
    if done(job):
        results[job] = "already done (kept)"
        log(job, "already done, skipped")
        return
    if "_sam_" in job and not (P.DATA / "balanced_sam" / "data.yaml").exists():
        results[job] = "skipped: SAM 2 teacher masks missing"
        log(job, results[job])
        return
    left = budget_h - (time.time() - T0) / 3600
    need = P.TRAIN_H * (0.5 if job.startswith("y11s") else 1.0)
    if is_training(job) and left < need:
        results[job] = f"skipped: time budget ({left:.2f} h left)"
        log(job, results[job])
        return
    lf = P.OUT / "logs" / f"{job}.log"
    lf.parent.mkdir(parents=True, exist_ok=True)
    resume_first = is_training(job) and (P.OUT / "runs" / job / "weights" / "last.pt").exists()
    if is_training(job) and (P.OUT / "runs" / job).exists() and not resume_first:   # leftovers without a checkpoint
        import shutil
        shutil.rmtree(P.OUT / "runs" / job)
    t = time.time()
    log("start", job, "| log:", lf, "| resuming an interrupted run" if resume_first else "")
    rc = None
    for attempt in range(4):
        env = os.environ.copy()
        if attempt or resume_first:   # crashed (RAM): resume from the last finished epoch with one data worker
            env.update(OPUS_RESUME="1", GA_WORKERS="1")
            log(job, f"crashed (exit {rc}), resuming from the last epoch, attempt {attempt + 1}")
        with open(lf, "a", encoding="utf-8") as f:
            rc = subprocess.run([sys.executable, str(Path(__file__).resolve()), "job", job], stdout=f,
                                stderr=subprocess.STDOUT, env=env).returncode
        if rc == 0 or not is_training(job) or not (P.OUT / "runs" / job / "weights" / "last.pt").exists():
            break
    results[job] = "ok" if rc == 0 else f"FAILED (exit {rc})"
    log(job, results[job], f"in {(time.time() - t) / 60:.0f} min")
    if rc != 0:
        print("".join(open(lf, encoding="utf-8", errors="replace").readlines()[-30:]), flush=True)
    m = P.OUT / "runs" / job / "metrics.json"
    if is_training(job) and m.exists():
        r = json.loads(m.read_text())
        log(f"   {job}: valid mask mAP50-95 {100 * r['ultra_valid']['mask_mAP50_95']:.1f} | test mask mAP50-95 (COCO) "
            f"{100 * r['test']['segm']['mAP50_95']:.1f} | test_clean {100 * ((r.get('test_clean') or {}).get('segm', {}).get('mAP50_95') or 0):.1f}"
            f" | test mIoU {100 * r['test_miou']['mIoU_classes']:.1f} | epochs {r.get('epochs_done')}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--team", default="TEAM")
    ap.add_argument("--hours", type=float, default=0.8)   # expected hours per YOLO26s training (budget check only)
    ap.add_argument("--epochs", type=int, default=9)
    ap.add_argument("--budget", type=float, default=6.5)
    ap.add_argument("--batch", type=int, default=16)
    ap.add_argument("--workers", type=int, default=2)    # 4 ran the 16 GB PC out of RAM at the first validation
    ap.add_argument("--jobs", default=None)
    a = ap.parse_args()
    os.environ.update(OPUS_EPOCHS=str(a.epochs), GA_TRAIN_H=str(a.hours), GA_BUDGET_H="99", GA_BATCH=str(a.batch), GA_WORKERS=str(a.workers),
                      GA_SMOKE="0", PIPE_T0=str(T0))
    R.apply_settings()
    P.OUT.mkdir(parents=True, exist_ok=True)
    import torch
    if not torch.cuda.is_available():
        sys.exit("No CUDA GPU visible to PyTorch")
    log("GPU:", torch.cuda.get_device_name(0), "| hours per training", a.hours, "| budget", a.budget)
    st = P.prep()
    log("dataset:", {s: st[s]["images"] for s in ("train", "valid", "test")}, "| train after balancing:",
        st["balancing"]["train_images_after"], "| test_clean:", st["test_clean"]["images"])
    results = {}
    for job in (a.jobs.split(",") if a.jobs else QUEUE):
        run(job, results, a.budget)
    for step, fn in (("quantization check", R.quant_check), ("summary", P.summary), ("F1 table", R.f1_table),
                     ("final folder", lambda: R.finalize(a.team))):
        try:
            fn()
        except Exception as e:  # noqa
            log(step, "failed:", repr(e)[:300])
    P.wjson(P.OUT / "jobs_opus.json", {"results": results, "hours": (time.time() - T0) / 3600,
                                       "settings": vars(a), "versions": P.versions()})
    log("ALL DONE", json.dumps(results, indent=1))


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "job":
        child(sys.argv[2])
    else:
        main()
