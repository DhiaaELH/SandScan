"""
Convert a trained tiny model (FOMO detector or classifier) into an int8 TensorFlow Lite file for
microcontrollers, then check how much accuracy the 8-bit rounding costs.

  PyTorch (.pt) -> ONNX -> onnx2tf -> TFLite int8 (input int8 pixels, output int8)

Usage:
  python scripts/export_tflite.py runs/fomo/mobilenetv3_small_100_96/best.pt
  python scripts/export_tflite.py runs/cls/mobilenetv3_small_050_64/best.pt

Outputs next to the checkpoint: model.onnx, model_int8.tflite, model_int8.h (C array for the ESP32),
quant_check.json
"""
import json
import random
import shutil
import subprocess
import sys
from pathlib import Path

import cv2
import numpy as np
import torch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))


def load_any(ckpt_path):
    ck = torch.load(ckpt_path, map_location="cpu", weights_only=False)
    if "classes" in ck:  # classifier
        from train_classifier import load as load_cls
        m, ck = load_cls(ckpt_path)
        return m.fold(), ck, "cls"
    else:
        import fomo
        m, ck = fomo.load(ckpt_path)
        return m.fold(), ck, "fomo"


def calibration_images(kind, size, n=300):
    random.seed(0)
    if kind == "fomo":
        files = sorted((ROOT / "data" / "honest" / "train" / "images").iterdir())
    else:
        files = sorted((ROOT / "data" / "cls" / "train").rglob("*.jpg"))
    files = random.sample(files, min(n, len(files)))
    arr = [cv2.resize(cv2.cvtColor(cv2.imread(str(f)), cv2.COLOR_BGR2RGB), (size, size),
                      interpolation=cv2.INTER_AREA) for f in files]
    return np.stack(arr).astype(np.float32)  # NHWC 0..255


class TFLiteModel(torch.nn.Module):
    """Wraps an int8 .tflite so the normal evaluate() functions can score it."""

    def __init__(self, path):
        super().__init__()
        import os
        from ai_edge_litert.interpreter import Interpreter, OpResolverType
        # TFLITE_REF=1: plain reference kernels = bit-exact with TensorFlow Lite Micro on the ESP32 (slower);
        # default: the PC's fast XNNPACK kernels, which round slightly differently at a few edge cells
        kind = OpResolverType.BUILTIN_REF if os.environ.get("TFLITE_REF") == "1" else OpResolverType.AUTO
        self.it = Interpreter(model_path=str(path), experimental_op_resolver_type=kind)
        self.it.allocate_tensors()
        self.inp = self.it.get_input_details()[0]
        self.out = self.it.get_output_details()[0]

    def forward(self, x):  # x: (B,3,H,W) float pixels -> logits-like float, NCHW for fomo / (B,C) for cls
        x = x.permute(0, 2, 3, 1).cpu().numpy()
        s, z = self.inp["quantization"]
        outs = []
        for xi in x:
            q = np.clip(np.round(xi / s + z), -128, 127).astype(np.int8)[None]
            self.it.set_tensor(self.inp["index"], q)
            self.it.invoke()
            o = self.it.get_tensor(self.out["index"]).astype(np.float32)
            os_, oz = self.out["quantization"]
            outs.append((o - oz) * os_)
        y = torch.from_numpy(np.concatenate(outs))
        return y.permute(0, 3, 1, 2) if y.ndim == 4 else y


def main():
    ckpt = Path(sys.argv[1])
    out = ckpt.parent
    model, ck, kind = load_any(ckpt)
    size = ck["size"]

    # 1) ONNX
    onnx_path = out / "model.onnx"
    torch.onnx.export(model, torch.zeros(1, 3, size, size), onnx_path, input_names=["pixels"],
                      output_names=["out"], opset_version=17, dynamo=False)
    print("ONNX written:", onnx_path)

    # 2) onnx2tf with int8 calibration (normalisation is inside the model -> mean 0, std 1)
    calib = calibration_images(kind, size)
    np.save(out / "calib.npy", calib)
    tfdir = out / "tf"
    if tfdir.exists():
        shutil.rmtree(tfdir)
    # onnx2tf also wants a 20x128x128x3 sample file (values 0..1) for its own sanity check; it tries to
    # download one, which fails here, so we provide it from our own images.
    sample = np.stack([cv2.resize(c, (128, 128)) for c in calib[:20]]) / 255.0
    np.save(out / "calibration_image_sample_data_20x128x128x3_float32.npy", sample.astype(np.float32))
    cmd = [sys.executable, "-m", "onnx2tf", "-i", str(onnx_path.resolve()), "-o", str(tfdir.resolve()), "-oiqt",
           "-qt", "per-channel", "-cind", "pixels", str((out / "calib.npy").resolve()), "[[[[0,0,0]]]]",
           "[[[[1,1,1]]]]"]
    print(" ".join(cmd))
    import os
    env = dict(os.environ, PATH=str(Path(sys.executable).parent) + os.pathsep + os.environ["PATH"],
               CUDA_VISIBLE_DEVICES="")
    subprocess.run(cmd, check=True, env=env, cwd=out)
    tfl = next(tfdir.glob("*_full_integer_quant.tflite"))
    final = out / "model_int8.tflite"
    shutil.copy(tfl, final)
    data = final.read_bytes()
    print(f"int8 TFLite: {final} ({len(data) / 1024:.1f} KB)")

    # 3) C array for the ESP32 firmware
    name = "g_model"
    lines = [f"// {final.name}  ({len(data)} bytes)  input {size}x{size}x3 int8",
             "#pragma once", "#include <cstdint>", f"alignas(16) const unsigned char {name}[] = {{"]
    for i in range(0, len(data), 16):
        lines.append("  " + ", ".join(f"0x{b:02x}" for b in data[i:i + 16]) + ",")
    lines += ["};", f"const unsigned int {name}_len = {len(data)};"]
    (out / "model_int8.h").write_text("\n".join(lines) + "\n", encoding="utf-8")

    if "--no-check" in sys.argv:
        return
    # 4) accuracy check: float PyTorch vs int8 TFLite on the test set
    q = TFLiteModel(final)
    print("int8 input quant:", q.inp["quantization"], q.inp["shape"], "| output:", q.out["shape"])
    res = {}
    if kind == "fomo":
        import fomo
        thr = ck.get("thresholds", {}).get("full", 0.85)
        res["float"] = fomo.evaluate(model, "test", size, "cpu", "full", thr)
        res["int8"] = fomo.evaluate(q, "test", size, "cpu", "full", thr)
        for k in ("float", "int8"):
            print(f"{k:5s}: litter F1 {res[k]['litter']['f1']:.3f}  class F1 {res[k]['class']['f1']:.3f}  "
                  f"count err {res[k]['count_mae']:.2f}")
    else:
        from torchvision import datasets
        from torchvision.transforms import v2 as T
        from train_classifier import evaluate, to_pixels
        te = datasets.ImageFolder(ROOT / "data" / "cls" / "test",
                                  T.Compose([T.Resize((size, size)), T.Lambda(to_pixels)]))
        dl = torch.utils.data.DataLoader(te, 64)
        res["float"] = evaluate(model, dl, len(te.classes), "cpu")
        res["int8"] = evaluate(q, dl, len(te.classes), "cpu")
        for k in ("float", "int8"):
            print(f"{k:5s}: accuracy {res[k]['accuracy']:.3f}  macro-F1 {res[k]['macro_f1']:.3f}")
    res["tflite_kb"] = len(data) / 1024
    (out / "quant_check.json").write_text(json.dumps(res, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
