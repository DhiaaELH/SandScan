> Copy in git of `challenge/kaggle/_local/out/` (desktop): tables, scores of every run (`runs/`), statistics and
> the exported final model (`final/`). Paths below that start with `final/`, `data/`, `export/` refer to that folder;
> here those files sit directly in `challenge/results/`. The predictions file is not in git (submitted separately).

# SandScan: GREENATHON Coastal-FoundationSeg results (night of 5–6 Dec 2026)

Final model: **YOLO26s-seg** (family 2), 640×640, trained on the jury's dataset
(Roboflow `anas-aouadi-28tuc/...` version 1: 7,624 train / 475 valid / 1,440 test pictures).
Every test score below uses the dataset's official COCO answer key (`raw/coco/test/_annotations.coco.json`)
and pycocotools, the way the jury computes it. Choices were made on **valid** only; test was never used to choose.

## Headline

| | Value |
|---|---|
| **Test mask mAP50-95** (4 seeds, mean ± std) | **75.3 ± 0.1** |
| Test mask mAP50 | 92.0 ± 0.3 |
| **Test mIoU** (7 classes) | **82.6 ± 0.1** |
| Test pictures with no copy in train/valid (587 of 1,440, "généralisation") | 74.6 ± 0.1 mask mAP50-95 |
| Mask F1 on test (best model) | 89.3 (precision 91.1, recall 87.6) |
| Params / GFLOPs at 640 | 11.4 M / 37.3 GFLOPs (≈ 18.7 G MACs) |
| Accuracy after INT8 (OpenVINO) / FP16 (NCNN) | no loss: 77.2 / 77.0 vs 76.6 PyTorch (Ultralytics scorer) |

## P1: data

- **Balancing (mandatory):** repeat-factor oversampling (LVIS, Gupta et al. 2019): a training picture is repeated
  r = max over its classes of clip(√(f_max / f_c), 1, 4) times, f_c = share of training pictures containing class c.
  7,624 → 13,268 training pictures. Valid and test are never changed.

  | class | Cardboard | Fabrics | Glass | Metal | Other | Plastic | Wood |
  |---|---|---|---|---|---|---|---|
  | objects before | 1,153 | 2,014 | 1,607 | 1,080 | 1,648 | 8,018 | 842 |
  | objects after | 2,554 | 4,853 | 3,247 | 2,397 | 4,024 | 13,718 | 2,204 |
  | repeat factor | 2.14 | 2.24 | 1.88 | 2.16 | 2.36 | 1.00 | 2.58 |

  Plastic goes from 49 % to 42 % of the objects. Plastic lies next to almost every other object, so picture-level
  resampling cannot go much lower without dropping the rare classes too. Chart: `data/class_balance.png`.
- **Test never seen:** the official test split is used as is. A near-duplicate check (difference hash over the 8
  rotations/flips, Hamming ≤ 6 of 64) finds 853 test pictures that have a rotated/flipped/noisy copy in train or
  valid: the dataset's augmented copies were spread over the three splits. We report the 587 others separately as
  `test_clean` (`data/test_split.json`).
- **Visual mask check:** `data/mask_check_train.png` (human masks), `data/mask_check_sam.png` (SAM 2 masks).

## P2: baseline

YOLO26s-seg, COCO-pretrained public weights, balanced data, human masks, default Ultralytics augmentation,
9 epochs, batch 16, SGD/auto, cosine LR, 1 warm-up epoch, seed 0 → **valid mask mAP50-95 75.0**.
Why s: n is lighter but less accurate (P4 is a ranking), m doubled the training time for +0.9 pt in our earlier
tests. Why 9 epochs: the night's time budget (≈ 40 min per training on an RTX 5060), the same for every run.

## P3: foundation model (SAM 2.1) and ablation

**Method:** SAM 2.1-B (public weights) as a teacher re-draws every training mask from its box (box prompt + 2 px).
The SAM mask replaces the human one when they agree (IoU ≥ 0.5): 16,300 of 16,362 objects (99.6 %),
median IoU SAM vs human 0.88. Valid and test keep the human masks. Statistics: `data/sam_refine.json`.

**Ablation (same model, data, epochs; test, official COCO answer key):**

| configuration | seeds | test mask mAP50-95 | test mask mAP50 | test_clean | mIoU | mask F1 |
|---|---|---|---|---|---|---|
| **baseline: human masks, default augmentation** | 4 | **75.3 ± 0.1** | **92.0 ± 0.3** | **74.6 ± 0.1** | **82.6 ± 0.1** | 89.3–89.5 |
| + SAM 2 teacher masks | 1 | 66.5 | 91.6 | 66.9 | 80.8 | 89.5 |
| + SAM 2 masks + nadir augmentation (rotation ±90°, vertical flip) | 1 | 63.8 | 88.5 | 64.3 | 78.4 | 85.6 |

**Finding (the honest result):** the SAM 2 teacher makes the model find and name the litter exactly as well
(mask mAP50 91.6 vs 91.8, F1 89.5 vs 89.3), but its masks follow SAM's contour style rather than the annotators'
polygons. The jury's mask mAP50-95 averages IoU thresholds up to 0.95 against the *human* polygons, so a model
that copies SAM's style loses 9 points at the strict thresholds. This is a label-style shift between teacher and
ground truth, measured here and not visible at IoU 0.5. Conclusion: on a dataset whose ground truth is human
polygons, SAM 2 is better used as a **quality check** of the human masks (it disagrees on only 62 objects, 0.4 %)
than as a replacement. The final model therefore keeps the human masks.
Nadir augmentation (drone pictures have no "up") slowed the 9-epoch training: it is expected to help with much
longer training, which the time budget did not allow.

**Seeds:** 4 seeds of the final recipe: 75.5 / 75.2 / 75.3 / 75.3 (std 0.1).

## P4: test submission

`final/TEAM_predictions.json` (rename to `<official team name>_predictions.json`): COCO JSON, RLE masks,
18,231 detections (confidence ≥ 0.001, max 100 per picture), image ids and category ids of the official
Roboflow COCO test file. Model: `s_base_s0`, chosen on valid.
Per class test mask AP: Cardboard 80.1, Fabrics 65.7, Glass 86.8, Metal 86.7, Other 58.0, Plastic 81.1, Wood 70.0.

## P5: embedded

- Exports: `final/onnx_fp32.onnx` (Jetson: TensorRT builds from it), `final/ncnn_fp16/` (Android phone),
  `final/ncnn_fp32/`, `final/openvino_int8/`. TFLite cannot be exported on Windows with Ultralytics 8.4.226.
- Accuracy kept after quantization (`export/quant_check.json`, test, batch 1, Ultralytics scorer):
  PyTorch FP32 76.6 · NCNN FP16 77.0 · OpenVINO INT8 77.2 → no loss.
- Complexity: 11.44 M parameters, 37.3 GFLOPs at 640×640 (≈ 18.7 G multiply-adds).
- Measurement on the board: `python board_bench.py --model s_base_s0.pt --images <test pictures> --format engine`
  (Jetson, TensorRT FP16; add `--int8 --data data.yaml` for INT8 and the mAP after quantization). It prints FPS,
  latency p50/p95, RAM, model size, power, J/picture, FPS/W, temperature and throttling.
  Reference on the training PC (RTX 5060, PyTorch FP32, not a board): 51.8 FPS, p50 18.9 ms, p95 22.5 ms.

## Multi-architecture comparison (bonus)

| model (same data, same recipe, 9 epochs) | test mask mAP50-95 | mIoU | params | GFLOPs |
|---|---|---|---|---|
| **YOLO26s-seg** | **75.3 ± 0.1** (4 seeds) | **82.6** | 11.4 M | 37.3 |
| YOLO11s-seg | 73.9 (1 seed) | 80.4 | 10.1 M | 33.2 |

## Reproducibility (P7)

Code: `challenge/kaggle/pipeline.py` (data, balancing, SAM 2 teacher, COCO evaluation, export),
`run_desktop.py` (single-GPU settings, quantization check, F1, final folder), `opus.py` (this experiment plan),
`board_bench.py` (board measurements), `download_rf1.py` (dataset). Every run: `runs/<job>/args.yaml`
(all hyper-parameters), `results.csv` (curves), `metrics.json` (scores, per-class AP), `jobs_opus.json` (versions:
Python 3.12, torch 2.11.0+cu128, ultralytics 8.4.226, GPU RTX 5060 8 GB). Seeds 0–3.

## Files

| file | content |
|---|---|
| `summary.md`, `f1.md` | the two tables above for every run |
| `final/` | final model `.pt` + `.onnx`, NCNN / OpenVINO exports, predictions JSON, `final_model.json` |
| `runs/<job>/` | every training: weights, curves, confusion matrix, metrics |
| `data/` | balancing statistics and chart, near-duplicate split, mask check pictures, SAM 2 statistics |
| `export/` | export results and quantization check |
