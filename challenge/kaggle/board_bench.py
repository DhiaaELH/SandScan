"""PDF part P5 on the board itself: speed, latency, RAM, power, energy, temperature at 640x640, plus accuracy kept.

Made for an NVIDIA Jetson (Orin Nano / Orin NX, JetPack 6, `pip install ultralytics`), but runs on any machine
(a PC GPU or a CPU: then power / temperature are simply missing).

  python board_bench.py --model final/s_sam_s0.pt --images test_images/ [--format engine] [--int8] [--n 300]

  --format engine   TensorRT (Jetson / NVIDIA GPU), FP16 by default, --int8 for INT8 (calibrated on --data)
  --format onnx     ONNX Runtime; --format ncnn  NCNN; --format pt  PyTorch (reference)
  --data data.yaml  also scores mask mAP50-95 on that dataset's test split (accuracy kept after quantization)

What it measures (same picture size as the jury, 640x640, batch 1, after 30 warm-up pictures):
  latency p50 / p95 / mean (ms, whole predict call: pre-processing + network + post-processing), FPS = 1000 / mean,
  process RAM (MB), model file size (MB), board power (W, Jetson INA3221 sensors: total input power when the board
  exposes it), energy per picture (J) = mean power x mean latency, FPS/W, temperatures (all thermal zones, max),
  and whether the GPU clock dropped during the run (thermal throttling).
The jury's USB wattmeter reading stays the official energy figure; the on-board sensor is the cross-check.
Writes bench_<model>_<format>.json next to the model.
"""
import argparse
import glob
import json
import os
import statistics
import threading
import time
from pathlib import Path


def read_int(p):
    try:
        return int(Path(p).read_text().strip())
    except (OSError, ValueError):
        return None


def jetson_power_mw():
    """sum of the INA3221 'in' channels that measure the board input (VDD_IN), else all channels"""
    best = None
    for d in glob.glob("/sys/bus/i2c/drivers/ina3221/*/hwmon/hwmon*"):
        for lab in glob.glob(d + "/in*_label"):
            name = Path(lab).read_text().strip()
            i = lab.split("in")[-1].split("_")[0]
            v, c = read_int(f"{d}/in{i}_input"), read_int(f"{d}/curr{i}_input")
            if v is None or c is None:
                continue
            mw = v * c / 1000
            if "VDD_IN" in name:
                return mw
            best = (best or 0) + mw
    return best


def temps_c():
    out = {}
    for z in glob.glob("/sys/class/thermal/thermal_zone*"):
        t = read_int(z + "/temp")
        if t is not None:
            try:
                out[Path(z + "/type").read_text().strip()] = t / 1000
            except OSError:
                pass
    return out


def gpu_freq():
    for p in glob.glob("/sys/devices/platform/*gpu*/devfreq/*/cur_freq") + glob.glob("/sys/class/devfreq/*gpu*/cur_freq"):
        f = read_int(p)
        if f:
            return f
    return None


class Sampler(threading.Thread):
    """reads power / temperature / GPU clock every 50 ms while the benchmark runs"""
    def __init__(self):
        super().__init__(daemon=True)
        self.power, self.temp, self.freq, self.stop = [], [], [], False

    def run(self):
        while not self.stop:
            p = jetson_power_mw()
            if p is not None:
                self.power.append(p / 1000)
            t = temps_c()
            if t:
                self.temp.append(max(t.values()))
            f = gpu_freq()
            if f:
                self.freq.append(f)
            time.sleep(0.05)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help=".pt file (exported here) or an already exported model")
    ap.add_argument("--images", required=True, help="folder of test pictures")
    ap.add_argument("--format", default="engine", choices=["engine", "onnx", "ncnn", "openvino", "pt"])
    ap.add_argument("--int8", action="store_true")
    ap.add_argument("--data", default=None, help="data.yaml: also score mask mAP on its test split")
    ap.add_argument("--n", type=int, default=300)
    ap.add_argument("--device", default=None, help="0 for the GPU, cpu, ... (default: GPU when there is one)")
    a = ap.parse_args()

    import psutil
    from ultralytics import YOLO
    model_path = a.model
    if a.format != "pt" and model_path.endswith(".pt"):
        kw = dict(format=a.format, imgsz=640)
        if a.int8:
            kw.update(int8=True, data=a.data)
        elif a.format == "engine":
            kw.update(half=True)
        t = time.time()
        model_path = YOLO(a.model).export(**kw)
        print(f"exported {a.format}{' int8' if a.int8 else ''} in {time.time() - t:.0f} s: {model_path}")
    m = YOLO(model_path, task="segment")
    pics = sorted(p for p in Path(a.images).iterdir() if p.suffix.lower() in (".jpg", ".jpeg", ".png"))
    if not pics:
        raise SystemExit(f"no pictures in {a.images}")
    import cv2
    imgs = [cv2.imread(str(p)) for p in pics[:min(len(pics), a.n)]]
    kw = dict(imgsz=640, conf=0.25, verbose=False)
    if a.device is not None:
        kw["device"] = a.device
    for im in imgs[:30]:                       # warm-up (TensorRT / CUDA kernels, clocks)
        m.predict(im, **kw)
    proc = psutil.Process(os.getpid())
    s = Sampler()
    s.start()
    lat = []
    t_all = time.time()
    for i in range(a.n):
        t = time.perf_counter()
        m.predict(imgs[i % len(imgs)], **kw)
        lat.append(1000 * (time.perf_counter() - t))
    wall = time.time() - t_all
    s.stop = True
    s.join()
    lat_sorted = sorted(lat)
    mean = statistics.mean(lat)
    size = sum(f.stat().st_size for f in Path(model_path).rglob("*") if f.is_file()) if Path(model_path).is_dir() \
        else Path(model_path).stat().st_size
    res = {"model": str(model_path), "format": a.format + (" int8" if a.int8 else " fp16" if a.format == "engine" else ""),
           "imgsz": 640, "pictures": a.n, "wall_s": round(wall, 1),
           "latency_ms": {"p50": round(lat_sorted[len(lat) // 2], 2), "p95": round(lat_sorted[int(0.95 * len(lat)) - 1], 2),
                          "mean": round(mean, 2)},
           "fps": round(1000 / mean, 1), "ram_mb": round(proc.memory_info().rss / 2**20),
           "model_size_mb": round(size / 2**20, 2)}
    if s.power:
        w = statistics.mean(s.power)
        res["power_w"] = round(w, 2)
        res["energy_j_per_image"] = round(w * mean / 1000, 4)
        res["fps_per_w"] = round(res["fps"] / w, 2)
    if s.temp:
        res["temp_c"] = {"start": s.temp[0], "max": max(s.temp), "end": s.temp[-1]}
    if s.freq:
        res["gpu_clock"] = {"max": max(s.freq), "min": min(s.freq),
                            "throttled": min(s.freq[len(s.freq) // 2:]) < 0.9 * max(s.freq)}
    if a.data:
        v = m.val(data=a.data, split="test", imgsz=640, batch=1, conf=0.001, plots=False, verbose=False,
                  **({"device": a.device} if a.device is not None else {}))
        res["test_mask_mAP50_95"] = round(float(v.seg.map), 4)
        res["test_mask_mAP50"] = round(float(v.seg.map50), 4)
    out = Path(a.model).with_name(f"bench_{Path(a.model).stem}_{a.format}{'_int8' if a.int8 else ''}.json")
    out.write_text(json.dumps(res, indent=1))
    print(json.dumps(res, indent=1))
    print("saved", out)


if __name__ == "__main__":
    main()
