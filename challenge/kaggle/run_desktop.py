"""Run challenge/kaggle/pipeline.py on ONE local NVIDIA GPU (team desktop: RTX 5060 8 GB, 16 GB RAM, Windows).

pipeline.py is written for Kaggle (2 GPUs, Linux). This file imports it UNCHANGED and only adapts it to one local GPU:
  - the jobs run one after the other, in priority order (a complete result first, then seeds, then extras);
  - batch 16 and 2 data workers (outside Kaggle, pipeline.py would use batch 4 / 0 workers, meant for a CPU test);
  - a time budget for the whole night; finished jobs are skipped when the run is restarted (resume after a crash);
  - at the end: summary.md (mean +- std over seeds), f1.md (precision / recall / F1), final/ (best model chosen on
    VALID, never on test, + <TEAM>_predictions.json in COCO format for the jury).

  1. dataset (once):  uv run --no-project --python 3.12 --with roboflow python challenge\\kaggle\\download_rf1.py
  2. everything:      .venv\\Scripts\\python challenge\\kaggle\\run_desktop.py --team TEAMNAME
     options:         --hours 1.0   hours per training (Ultralytics fits the epochs into it)
                      --budget 9.0  hours for the whole run (no training starts after budget - 0.5 h)
                      --jobs a,b,c  custom queue (job names below)
  CPU check:          python run_desktop.py --smoke-src <local YOLO dataset folder>   (a few pictures, 1 epoch)

Results: challenge/kaggle/_local/out/
"""
import argparse
import gzip
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import pipeline as P  # noqa: E402

QUEUE = ["y26_base_s0", "sam_refine", "y26_sam_s0", "export_best",   # P2 baseline + P3 SAM 2 teacher: complete result early
         "y26_base_s1", "y26_sam_s1", "y26_base_s2", "y26_sam_s2",   # 3 seeds each -> mean +- std
         "y26_nobal_s0", "y11_base_s0"]                               # ablation without balancing; 2nd family (YOLO11)
SMOKE_QUEUE = ["y26_base_s0", "sam_refine", "y26_sam_s0", "y26_nobal_s0", "y11_base_s0", "export_best"]
T0 = time.time()

def log(*a):
    msg = time.strftime("%H:%M:%S") + f" [{(time.time() - T0) / 3600:4.2f} h] " + " ".join(map(str, a))
    print(msg, flush=True)
    try:
        with open(P.OUT / "run_desktop.log", "a", encoding="utf-8") as f:
            f.write(msg + "\n")
    except OSError:
        pass

def class_names():
    """pipeline.class_names() does list(names): wrong when data.yaml writes the names as a mapping {0: Cardboard, ...}"""
    import yaml
    n = yaml.safe_load((P.RAW / "yolo" / "data.yaml").read_text())["names"]
    return [str(n[k]) for k in sorted(n)] if isinstance(n, dict) else [str(x) for x in n]

def apply_settings():
    """called in every process: the module settings pipeline.py reads at run time"""
    P.SMOKE = os.environ.get("GA_SMOKE") == "1"
    P.TRAIN_H = float(os.environ.get("GA_TRAIN_H", "1.0"))
    P.BUDGET_H = float(os.environ.get("GA_BUDGET_H", "9.0"))
    P.class_names = class_names

def gpu_train_settings():
    from ultralytics import YOLO
    orig = YOLO.train
    orig_info = YOLO.info

    def train(self, *a, **kw):
        if not P.SMOKE:
            kw.update(batch=int(os.environ.get("GA_BATCH", "16")), workers=int(os.environ.get("GA_WORKERS", "2")), device=0)
        return orig(self, *a, **kw)

    def info(self, detailed=False, verbose=True):
        # pipeline.py calls info(verbose=False), which returns None in Ultralytics 8.4.226 -> params / GFLOPs missing
        return orig_info(self, detailed=detailed, verbose=True)
    YOLO.train = train
    YOLO.info = info

def child(job):
    apply_settings()
    gpu_train_settings()
    P.run_job(job)

def is_training(job):
    return job.startswith(("y26_", "y11_"))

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
    if job.startswith("y26_sam") and not (P.DATA / "balanced_sam" / "data.yaml").exists():
        results[job] = "skipped: SAM 2 teacher labels missing (see logs/sam_refine.log)"
        log(job, results[job])
        return
    if is_training(job) and not P.SMOKE and (time.time() - T0) / 3600 > budget_h - 0.5:
        results[job] = "skipped: time budget"
        log(job, results[job])
        return
    lf = P.OUT / "logs" / f"{job}.log"
    lf.parent.mkdir(parents=True, exist_ok=True)
    t = time.time()
    log("start", job, "| log:", lf)
    with open(lf, "w", encoding="utf-8") as f:
        rc = subprocess.run([sys.executable, str(Path(__file__).resolve()), "job", job], stdout=f,
                            stderr=subprocess.STDOUT, env=os.environ.copy()).returncode
    took = (time.time() - t) / 60
    if rc != 0:
        results[job] = f"FAILED (exit {rc})"
    elif is_training(job) and not done(job):
        results[job] = "skipped by the pipeline (not enough time left)"
    else:
        results[job] = "ok"
    log(job, results[job], f"in {took:.0f} min")
    if results[job].startswith(("FAILED", "skipped by")):
        print("".join(open(lf, encoding="utf-8", errors="replace").readlines()[-30:]), flush=True)
    m = P.OUT / "runs" / job / "metrics.json"
    if is_training(job) and m.exists():
        r = json.loads(m.read_text())
        log(f"   {job}: valid mask mAP50-95 {100 * r['ultra_valid']['mask_mAP50_95']:.1f} | test mask mAP50-95 (COCO) "
            f"{100 * r['test']['segm']['mAP50_95']:.1f} | test mIoU {100 * r['test_miou']['mIoU_classes']:.1f} | "
            f"epochs {r.get('epochs_done')}")

def f1_table():
    """precision / recall / F1 on the test split (Ultralytics, at the confidence that maximises F1)"""
    from ultralytics import YOLO
    yaml_ = P.DATA / "balanced" / "data.yaml"
    rows = ["| run | mask P | mask R | mask F1 | box P | box R | box F1 | mask mAP50 | mask mAP50-95 (COCO) | test_clean mask mAP50-95 |",
            "|---|---|---|---|---|---|---|---|---|---|"]
    out = {}
    for mj in sorted((P.OUT / "runs").glob("*/metrics.json")):
        best = mj.parent / "weights" / "best.pt"
        if not best.exists():
            continue
        m = json.loads(mj.read_text())
        v = YOLO(str(best)).val(data=str(yaml_), split="test", imgsz=320 if P.SMOKE else 640, batch=4 if P.SMOKE else 16,
                                device="cpu" if P.SMOKE else 0, plots=False, verbose=False, project=str(mj.parent),
                                name="val_f1", exist_ok=True)

        def f1(p, r):
            return 2 * p * r / (p + r) if p + r else 0.0
        s = dict(mask_p=float(v.seg.mp), mask_r=float(v.seg.mr), box_p=float(v.box.mp), box_r=float(v.box.mr))
        s.update(mask_f1=f1(s["mask_p"], s["mask_r"]), box_f1=f1(s["box_p"], s["box_r"]))
        out[mj.parent.name] = s
        clean = (m.get("test_clean") or {}).get("segm", {}).get("mAP50_95")
        rows.append(f"| {mj.parent.name} | {100 * s['mask_p']:.1f} | {100 * s['mask_r']:.1f} | {100 * s['mask_f1']:.1f} | "
                    f"{100 * s['box_p']:.1f} | {100 * s['box_r']:.1f} | {100 * s['box_f1']:.1f} | "
                    f"{100 * m['test']['segm']['mAP50']:.1f} | {100 * m['test']['segm']['mAP50_95']:.1f} | "
                    f"{'-' if clean is None else f'{100 * clean:.1f}'} |")
    (P.OUT / "f1.md").write_text("# Test split: precision, recall, F1\n\n" + "\n".join(rows) + "\n")
    P.wjson(P.OUT / "f1.json", out)
    log("\n" + "\n".join(rows))

def quant_check():
    """PDF P5 'precision kept after quantization (FP16 or INT8)'. Ultralytics 8.4.226 exports TFLite only on
    Linux / macOS, so on Windows: NCNN FP16 (the Android phone format) and OpenVINO INT8, both scored on test
    against the PyTorch model, same settings (batch 1, conf 0.001)."""
    from ultralytics import YOLO
    ex = P.OUT / "export" / "export.json"
    if not ex.exists():
        return
    job = json.loads(ex.read_text())["chosen_on_valid"]
    src = P.OUT / "runs" / job / "weights" / "best.pt"
    qd = P.OUT / "runs" / job / "weights" / "quant"      # own folder: export_best's FP32 NCNN stays untouched
    if qd.exists():
        shutil.rmtree(qd)
    qd.mkdir(parents=True)
    w = qd / "best.pt"
    shutil.copy(src, w)
    yaml_ = str(P.DATA / "balanced" / "data.yaml")
    imgsz = 320 if P.SMOKE else 640

    def score(path):
        v = YOLO(str(path), task="segment").val(data=yaml_, split="test", imgsz=imgsz, batch=1, conf=0.001, device="cpu",
                                                plots=False, verbose=False, project=str(qd), name="val", exist_ok=True)
        return {"test_mask_mAP50_95": float(v.seg.map), "test_mask_mAP50": float(v.seg.map50)}

    res = {"chosen_on_valid": job, "imgsz": imgsz, "pytorch_fp32": score(w)}
    for name, kw in (("ncnn_fp16", dict(format="ncnn", half=True)),
                     ("openvino_int8", dict(format="openvino", int8=True, data=yaml_))):
        try:
            t = time.time()
            p = YOLO(str(w)).export(imgsz=imgsz, **kw)
            r = {"file": str(p), "export_s": round(time.time() - t, 1), **score(p)}
            r["loss_mask_mAP50_95_points"] = round(100 * (res["pytorch_fp32"]["test_mask_mAP50_95"] - r["test_mask_mAP50_95"]), 2)
            res[name] = r
            log("quantization:", name, f"test mask mAP50-95 {100 * r['test_mask_mAP50_95']:.1f} "
                f"(PyTorch {100 * res['pytorch_fp32']['test_mask_mAP50_95']:.1f}, loss {r['loss_mask_mAP50_95_points']} pts)")
        except Exception as e:  # noqa
            res[name] = {"error": repr(e)[:500]}
            log("quantization:", name, "failed:", repr(e)[:300])
    P.wjson(P.OUT / "export" / "quant_check.json", res)

def finalize(team):
    runs = [json.loads(p.read_text()) for p in (P.OUT / "runs").glob("*/metrics.json")]
    runs = [r for r in runs if "ultra_valid" in r]
    if not runs:
        log("no finished training: nothing to finalize")
        return
    best = max(runs, key=lambda r: r["ultra_valid"]["mask_mAP50_95"])
    rd = P.OUT / "runs" / best["job"]
    fd = P.OUT / "final"
    if fd.exists():
        shutil.rmtree(fd)
    fd.mkdir(parents=True)
    shutil.copy(rd / "weights" / "best.pt", fd / f"{best['job']}.pt")
    gz = rd / "predictions_test.json.gz"
    if gz.exists():
        with gzip.open(gz, "rt") as f:
            (fd / f"{team}_predictions.json").write_text(f.read())
    if (P.DATA / "gt_test.json").exists():
        shutil.copy(P.DATA / "gt_test.json", fd / "test_ground_truth_coco.json")
    exported = {}
    for jf, fmts, tag in ((P.OUT / "export" / "export.json", ("onnx", "tflite", "ncnn"), "fp32"),
                          (P.OUT / "export" / "quant_check.json", ("ncnn_fp16", "openvino_int8"), "")):
        if not jf.exists():
            continue
        e = json.loads(jf.read_text())
        if e.get("chosen_on_valid") != best["job"]:
            continue
        for fmt in fmts:
            f = e.get(fmt, {}).get("file")
            if f and Path(f).exists():
                name = fmt if not tag else f"{fmt}_{tag}" if fmt != "tflite" else "tflite_int8"
                dst = fd / (name + ("" if Path(f).is_dir() else Path(f).suffix))
                (shutil.copytree if Path(f).is_dir() else shutil.copy)(f, dst)
                exported[name] = {"file": dst.name, **{k: v for k, v in e[fmt].items() if k != "file"}}
    P.wjson(fd / "final_model.json", {"chosen_on_valid": best["job"], "arch": best["arch"], "seed": best["seed"],
                                       "params": best.get("params"), "GFLOPs_640": best.get("GFLOPs_640"),
                                       "valid": best["ultra_valid"], "test_coco": best["test"],
                                       "test_clean_coco": best.get("test_clean"), "test_miou": best["test_miou"],
                                       "gt_source": best.get("gt_source"), "exported": exported})
    log("final model (best on valid):", best["job"], "->", fd)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--team", default="TEAM")
    ap.add_argument("--hours", type=float, default=1.0)
    ap.add_argument("--budget", type=float, default=9.0)
    ap.add_argument("--batch", type=int, default=16)
    ap.add_argument("--workers", type=int, default=2)
    ap.add_argument("--jobs", default=None)
    ap.add_argument("--smoke-src", default=None)
    a = ap.parse_args()
    os.environ.update(GA_TRAIN_H=str(a.hours), GA_BUDGET_H=str(a.budget), GA_BATCH=str(a.batch),
                      GA_WORKERS=str(a.workers), GA_SMOKE="1" if a.smoke_src else "0", PIPE_T0=str(T0))
    apply_settings()
    P.OUT.mkdir(parents=True, exist_ok=True)
    if not a.smoke_src:
        import torch
        if not torch.cuda.is_available():
            sys.exit("No CUDA GPU visible to PyTorch: run scripts\\check_gpu.py (RTX 50xx needs the cu128 torch build)")
        if not (P.RAW / "yolo" / "data.yaml").exists():
            sys.exit(f"Dataset missing: {P.RAW / 'yolo'}\nDownload it first: "
                     "uv run --no-project --python 3.12 --with roboflow python challenge\\kaggle\\download_rf1.py")
        log("GPU:", torch.cuda.get_device_name(0))
    log("prep (statistics, near-duplicate check, balancing, COCO ground truth)...")
    st = P.prep(a.smoke_src)
    log("dataset:", {s: st[s]["images"] for s in ("train", "valid", "test")}, "| test_clean:", st["test_clean"]["images"],
        "| near-duplicates of train/valid in test:", st["test_clean"]["near_duplicates_of_train_or_valid"])
    queue = a.jobs.split(",") if a.jobs else (SMOKE_QUEUE if a.smoke_src else QUEUE)
    results = {}
    exported_after = None
    for job in queue:
        run(job, results, a.budget)
        if job == "export_best":
            exported_after = len(list((P.OUT / "runs").glob("*/metrics.json")))
    if exported_after is not None and len(list((P.OUT / "runs").glob("*/metrics.json"))) > exported_after:
        run("export_best", results, a.budget)   # more runs finished since the first export: export the best again
    try:
        quant_check()
    except Exception as e:  # noqa
        log("quant_check failed:", repr(e)[:300])
    P.summary()
    f1_table()
    finalize(a.team)
    P.wjson(P.OUT / "jobs_desktop.json", {"results": results, "hours": (time.time() - T0) / 3600,
                                          "settings": {k: v for k, v in vars(a).items()}, "versions": P.versions()})
    log("ALL DONE", json.dumps(results, indent=1))

if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "job":
        child(sys.argv[2])
    else:
        main()
