"""
Benchmark every final model on every board ("virtual lab").

MEASURED
  - accuracy exactly as the chip computes it (int8 TFLite = same integer arithmetic as TFLite Micro on the ESP32)
  - memory on the emulated chip (Espressif QEMU, real firmware, real memory map)       [--qemu]
  - YOLO accuracy with the exact model file the Raspberry Pi would run
ESTIMATED (clearly labelled)
  - speed = operations / board throughput, calibrated on published timings:
      ESP32    : 7.16 M MACs person-detection model = 380 ms with ESP-NN  -> 18.8 M MACs/s  (Espressif esp-tflite-micro README)
      ESP32-S3 : same model = 54 ms                                        -> 133 M MACs/s   (same source)
      Pi Zero 2 W: YOLOv8n (4.35 G MACs @640, NCNN) ~ 730 ms               -> ~6 G MACs/s    (Hackster.io BuzzTech)
      model working memory in external PSRAM instead of internal RAM: 2-4x slower (range, not measured)
  - energy = typical board power x time (ESP32 ~0.25-0.35 W while computing, Pi Zero 2 W ~2 W under load)

Usage: python scripts/benchmark_boards.py [--qemu]
Output: runs/benchmark/boards.md and boards.json
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from tflite_macs import count_macs  # noqa: E402

TILE_M2 = 1.96  # one FOMO tile = 1.4 m x 1.4 m of beach

BOARDS = {
    "devkit": dict(name="ESP32 DevKit V1", price="$4-6", chip="esp32", psram=False, power_w=0.25, mmacs=18.8),
    "cam": dict(name="ESP32-CAM", price="$6-10", chip="esp32", psram=True, power_w=0.35, mmacs=18.8),
    "s3": dict(name="ESP32-S3 cam board", price="$10-15", chip="esp32s3", psram=True, power_w=0.3, mmacs=133.0),
    "pi": dict(name="Raspberry Pi Zero 2 W", price="$15 (+cam)", chip="pi", psram=False, power_w=2.0, mmacs=6000.0),
}

# which model goes on which board (run folder, kind)
ESP_MODELS = [
    ("fomo", "runs/fomo/devkit_mnv4s050_96_stem16_kd", ["devkit", "cam", "s3", "pi"]),
    ("fomo", "runs/fomo/cam_mnv4s_96_kd", ["cam", "s3", "pi"]),
    ("fomo", "runs/fomo/s3_mnv4s_128_kd", ["s3", "pi"]),
    ("cls", "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd", ["devkit", "cam", "s3", "pi"]),
    ("cls", "runs/cls/devkit_mnv4s050_96_stem16_kd", ["cam", "s3", "pi"]),   # full-depth version: too big for DevKit
    ("cls", "runs/cls/s3_mnv4s_96_kd", ["s3", "pi"]),
]
YOLO_MODELS = [
    ("runs/yolo/honest_yolo26n-seg_320", 320, ["pi"]),
    ("runs/yolo/honest_yolo26n-seg_320_cp", 320, ["pi"]),
    ("runs/yolo/honest_yolo11n-seg_640", 640, ["gpu"]),
    ("runs/yolo/honest_yolo26s-seg_640_cp", 640, ["gpu"]),
]


def qemu_memory(run, board):
    """Build the firmware with this model for this board, run it in QEMU, return (arena bytes, where) or error."""
    b = BOARDS[board]
    if b["chip"] == "pi":
        return None
    log = Path(run) / f"qemu_{board}.txt"
    if log.exists() and "arena used" not in log.read_text(encoding="utf-8", errors="ignore")             and "does not fit" not in log.read_text(encoding="utf-8", errors="ignore"):
        log.unlink()                      # an old failed attempt: measure again
    if not log.exists():
        subprocess.run([sys.executable, str(ROOT / "scripts" / "make_firmware_assets.py"), str(run)],
                       capture_output=True)
        cmd = ["powershell", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "esp32_virtual_run.ps1"),
               "-Target", b["chip"], "-Seconds", "400"] + (["-Psram"] if b["psram"] else [])
        for _ in range(3):   # the antivirus sometimes disturbs the compiler: just build again
            out = subprocess.run(cmd, capture_output=True, text=True, errors="ignore").stdout
            if "BUILD FAILED" not in out:
                log.write_text(out, encoding="utf-8")
                break
        else:
            return dict(arena_kb=None, where="build failed 3x")
    txt = log.read_text(encoding="utf-8", errors="ignore")
    m = re.search(r"arena used (\d+) bytes in (.+?) \(of", txt)
    if m:
        return dict(arena_kb=round(int(m[1]) / 1024, 1), where=m[2])
    if "does not fit" in txt or "Requested" in txt:
        return dict(arena_kb=None, where="DOES NOT FIT")
    return dict(arena_kb=None, where="emulator run failed (see " + log.name + ")")


def esp_row(kind, run, board, macs, quant, mem):
    b = BOARDS[board]
    psram = bool(mem and "PSRAM" in str(mem.get("where", "")))
    if board == "pi":
        t_ms = macs / 1e6 / b["mmacs"] * 1000 + 5   # + ~5 ms fixed framework overhead (tiny models can't use the full throughput)
        t_txt = f"~{t_ms:.0f} ms"
    else:
        t_ms = macs / 1e6 / b["mmacs"] * 1000
        t_txt = f"~{t_ms * 2:.0f}-{t_ms * 4:.0f} ms (PSRAM)" if psram else f"~{t_ms:.0f} ms"
        if psram:
            t_ms *= 3
    row = dict(board=b["name"], price=b["price"], model=Path(run).name, kind=kind, mmacs=round(macs / 1e6, 2),
               time=t_txt, time_ms=round(t_ms, 1), memory=mem)
    if kind == "fomo":
        q = quant["int8"]
        row.update(litter_f1=round(q["litter"]["f1"] * 100, 1), class_f1=round(q["class"]["f1"] * 100, 1),
                   count_err=round(q["count_mae"], 2),
                   fa_100m2=round(quant.get("int8_false_alarms_per_100m2", float("nan")), 1),
                   m2_per_s=round(TILE_M2 / (t_ms / 1000), 1),
                   energy_mj_per_m2=round(b["power_w"] * t_ms / TILE_M2, 1))
    else:
        q = quant["int8"]
        row.update(accuracy=round(q["accuracy"] * 100, 1), macro_f1=round(q["macro_f1"] * 100, 1),
                   crops_per_s=round(1000 / t_ms, 1), energy_mj=round(b["power_w"] * t_ms, 2))
    return row


def fomo_int8_false_alarms(run):
    import fomo
    from export_tflite import TFLiteModel
    import torch
    ck = torch.load(Path(run) / "best.pt", map_location="cpu", weights_only=False)
    q = TFLiteModel(Path(run) / "model_int8.tflite")
    return fomo.false_alarms_clean_beach(q, ck["size"], "cpu", ck.get("thresholds", {}).get("full", 0.85))


def yolo_rows(path, imgsz, boards):
    from ultralytics import YOLO
    w = ROOT / path / "weights" / "best.pt"
    if not w.exists():
        return []
    model = YOLO(str(w))
    m = model.val(data=str(ROOT / "data" / "honest" / "data.yaml"), split="test", imgsz=imgsz, verbose=False,
                  plots=False, project=str(ROOT / "runs" / "benchmark" / "yolo_val"), name=Path(path).name,
                  exist_ok=True)
    from ultralytics.utils.torch_utils import get_flops
    gflops = get_flops(YOLO(str(w)).model, imgsz)     # GFLOPs at the model's own picture size (fresh copy)
    if not gflops:
        raise RuntimeError(f"could not count the operations of {w}")
    gmacs = gflops / 2
    rows = []
    for b in boards:
        if b == "gpu":
            t_ms = m.speed["inference"]
            rows.append(dict(board="RTX 5060 (PC GPU)", price="-", model=Path(path).name, kind="yolo",
                             box_map50=round(m.box.map50 * 100, 1), mask_map50=round(m.seg.map50 * 100, 1),
                             time=f"{t_ms:.1f} ms (measured)", time_ms=round(t_ms, 1), gmacs=round(gmacs, 2)))
        else:
            t_ms = gmacs * 1e3 / BOARDS["pi"]["mmacs"] * 1000
            rows.append(dict(board=BOARDS["pi"]["name"], price=BOARDS["pi"]["price"], model=Path(path).name,
                             kind="yolo", box_map50=round(m.box.map50 * 100, 1), mask_map50=round(m.seg.map50 * 100, 1),
                             time=f"~{t_ms:.0f} ms", time_ms=round(t_ms, 1), gmacs=round(gmacs, 2),
                             m2_per_s=round(TILE_M2 / (t_ms / 1000), 2),
                             energy_mj_per_m2=round(BOARDS["pi"]["power_w"] * t_ms / TILE_M2, 1)))
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--qemu", action="store_true", help="also measure memory in the ESP32 emulator (slow)")
    ap.add_argument("--skip-yolo", action="store_true", help="don't touch the GPU (e.g. while training runs)")
    args = ap.parse_args()
    rows = []
    for kind, run, boards in ESP_MODELS:
        run_p = ROOT / run
        qc = run_p / "quant_check.json"
        if not qc.exists():
            print("skip (not trained/exported yet):", run)
            continue
        quant = json.loads(qc.read_text(encoding="utf-8"))
        if kind == "fomo" and "int8_false_alarms_per_100m2" not in quant:
            quant["int8_false_alarms_per_100m2"] = fomo_int8_false_alarms(run_p)
            qc.write_text(json.dumps(quant, indent=1), encoding="utf-8")
        macs = count_macs(run_p / "model_int8.tflite")["total"]
        for b in boards:
            mem = qemu_memory(run_p, b) if (args.qemu and b != "pi") else None
            rows.append(esp_row(kind, run, b, macs, quant, mem))
            print(rows[-1])
    for path, imgsz, boards in ([] if args.skip_yolo else YOLO_MODELS):
        for r in yolo_rows(path, imgsz, boards):
            rows.append(r)
            print(r)
    out = ROOT / "runs" / "benchmark"
    out.mkdir(parents=True, exist_ok=True)
    (out / "boards.json").write_text(json.dumps(rows, indent=1), encoding="utf-8")

    def mem_txt(r):
        m = r.get("memory")
        if not m:
            return "-"
        return f"{m['arena_kb']} KB {'(PSRAM)' if 'PSRAM' in m['where'] else ''}" if m["arena_kb"] else m["where"]

    lines = ["# Results per board (honest test split)", "",
             "Accuracy = measured (int8 = what the chip computes). Memory = measured in Espressif QEMU. "
             "Speed/energy = ESTIMATED from published calibrations (see benchmark_boards.py).", "",
             "## Detection (FOMO, find + classify litter)", "",
             "| Board | Model | Litter F1 | Material F1 | Count error/img | False alarms /100 m² clean beach | "
             "Memory (emulated chip) | Time/tile | Beach m²/s | Energy mJ/m² |", "|" + "---|" * 10]
    for r in rows:
        if r["kind"] == "fomo":
            lines.append(f"| {r['board']} | {r['model']} | {r['litter_f1']}% | {r['class_f1']}% | {r['count_err']} | "
                         f"{r['fa_100m2']} | {mem_txt(r)} | {r['time']} | {r['m2_per_s']} | {r['energy_mj_per_m2']} |")
    lines += ["", "## Classification (one cropped object -> material or background)", "",
              "| Board | Model | Accuracy | Macro-F1 | Memory (emulated chip) | Time/crop | Energy mJ/crop |",
              "|" + "---|" * 7]
    for r in rows:
        if r["kind"] == "cls":
            lines.append(f"| {r['board']} | {r['model']} | {r['accuracy']}% | {r['macro_f1']}% | {mem_txt(r)} | "
                         f"{r['time']} | {r['energy_mj']} |")
    lines += ["", "## YOLO (boxes + outlines)", "",
              "| Board | Model | Box mAP50 | Mask mAP50 | Time/image | Beach m²/s | Energy mJ/m² |", "|" + "---|" * 7]
    for r in rows:
        if r["kind"] == "yolo":
            lines.append(f"| {r['board']} | {r['model']} | {r['box_map50']}% | {r['mask_map50']}% | {r['time']} | "
                         f"{r.get('m2_per_s', '-')} | {r.get('energy_mj_per_m2', '-')} |")
    (out / "boards.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(lines))


if __name__ == "__main__":
    main()
