# Technical guide

Everything needed to reproduce, test and continue the work. For the project overview, see the
[main README](../README.md). All commands are run from the repository root on **Windows**
(PowerShell or Git Bash).

## 1. Folder map

| Path | What |
|---|---|
| `scripts/make_honest_split.py` | Builds `data/honest` (leakage-free split) and `data/official` (copy of the official split in an accent-free folder) |
| `scripts/make_crops.py` | Builds `data/cls` (one crop per object + `Background`, for the classifiers) and `data/sim_assets/{cutouts,ground}` |
| `scripts/fomo.py` | Grid detector ("FOMO"): model, data, training, evaluation, threshold tuning, false-alarm test |
| `scripts/train_classifier.py` | Material classifier (crop → 7 materials or `Background`), incl. `--stem` / `--cut` slim versions for the DevKit |
| `scripts/train_yolo.py` | YOLO segmentation training (Ultralytics) + final test |
| `scripts/export_tflite.py` | PyTorch → ONNX → int8 TFLite (per-channel) + accuracy check of the int8 model (`quant_check.json`) |
| `scripts/make_firmware_assets.py` | Copies a model + a test picture into the firmware as C headers |
| `scripts/esp32_virtual_run.ps1` | Builds the firmware and runs it in Espressif QEMU (memory + detections of the emulated chip) |
| `scripts/benchmark_boards.py` | The per-card table: int8 accuracy + emulated memory + estimated speed/energy → `runs/benchmark/boards.md` |
| `scripts/tflite_macs.py` | Counts multiply-accumulates of a .tflite (used for speed estimates) |
| `scripts/yolo_fomo_metric.py` | Scores YOLO with the same lenient metric as the grid detectors |
| `scripts/two_step.py` | Test of "detector finds → small classifier names" on the chip models |
| `scripts/hybrid_test.py` | Test of "chip finds → laptop ConvNeXt names", and YOLO + ConvNeXt |
| `scripts/zero_shot.py` | Test of a ready-made open-vocabulary model (YOLOE) that was never trained on our data |
| `scripts/make_extra_data.py`, `download_taco.py`, `compare_plus.py`, `baseline.py` | Extra-dataset experiment (TACO / BeachLitter): build, compare, safety copy/restore. **Result: it did not help** |
| `scripts/brain_server.py`, `make_sim_assets.py`, `make_sim_ground.py`, `check_sim_floor.py`, and `live_cards.ps1` (root) | 3D simulation support (see section 9) |
| `scripts/recipes/*.sh` | The exact training sequences we ran (run with Git Bash) |
| `firmware/litter_fomo/` | ESP-IDF project: TensorFlow Lite Micro + ESP-NN, runs one model on a test picture or on pictures sent from the PC |
| `sim/beach_sim/` | Godot 4.7 project of the drone simulation |
| `runs/` | Final models and results (only these are in git, see `.gitignore`) |
| `docs/TESTING_OPTIONS.md` | Every valid card × design × setting, with scores and status |

## 2. Setup

Tested on Windows 10, NVIDIA RTX 5060 8 GB, **16 GB RAM**.

**Python 3.12** (the newer system Python is too new for PyTorch):
```
uv venv --python 3.12 .venv
uv pip install --python .venv\Scripts\python.exe torch==2.11.0 torchvision==0.26.0 --index-url https://download.pytorch.org/whl/cu128
uv pip install --python .venv\Scripts\python.exe -r requirements.txt
.venv\Scripts\python scripts\check_gpu.py
```
RTX 50xx (Blackwell) cards need the CUDA 12.8 (`cu128`) PyTorch builds. Plain `pip` works too.

**ESP-IDF v6.1.1** (only for the firmware and the emulator), installed with the Espressif Installation
Manager. Our installer settings are in `firmware/eim_config.toml` (installs to `C:\esp` and
`C:\Espressif`). The emulator is Espressif's QEMU (`qemu-system-xtensa`, installed by the same tool).
`scripts/esp32_virtual_run.ps1` loads `C:\Espressif\tools\Microsoft.v6.1.1.PowerShell_profile.ps1`, so
adjust that line if you install somewhere else.

**Godot 4.7** (only for the simulation): `winget install GodotEngine.GodotEngine`.

## 3. Dataset → `data/`

The dataset is not in git, because its licence forbids redistribution.
1. Download **TUN-MED-MAR-UAV-LITTER** from Zenodo, version 2: https://zenodo.org/records/23624900
   (also on Kaggle: `moatazharrazi/tun-med-mar-uav-litter`, and Hugging Face).
2. Extract it so that this folder exists:
   `TUN-MED-MAR-UAV-LITTER/base non augmentée/base1/{train,valid,test}/{images,labels}`.
   We only use the **non-augmented** images (3,676 originals). The augmented copies are rotated or
   noisy versions of the same photos.
3. Build everything:
```
.venv\Scripts\python scripts\make_honest_split.py     # data/honest + data/official
.venv\Scripts\python scripts\make_crops.py            # data/cls + data/sim_assets (train)
.venv\Scripts\python scripts\make_sim_assets.py test  # simulation stickers/ground from the TEST split
.venv\Scripts\python scripts\make_sim_ground.py test  # simulation beach floor
```

**Honest split.** The 7 classes are Cardboard, Fabrics, Glass, Metal, Other, Plastic, Wood.
- **The problem:** pictures are patches of video frames (`frame_N_patch_x_y`, `renamed_DJI_N_tile_x_y`).
  About 73 % of official test pictures have a neighbour within ±30 frames in the official train split,
  and 5 are exact duplicates.
- **What `make_honest_split.py` does:**
  - groups frames into blocks of about 10 s;
  - merges visually near-identical blocks (perceptual hash);
  - assigns whole blocks to train/valid/test (75/15/10);
  - removes train pictures within 1.5 s of a test picture.
- **The result:** train 2,537 / valid 547 / test 368 pictures, 0 leaks.

## 4. Models

Each card gets the biggest model that fits its fast memory and runs quickly.

| Card / role | Model (folder in `runs/`) | Kind | Size on chip |
|---|---|---|---|
| ESP32 DevKit, ESP32-CAM | `fomo/devkit_mnv4s050_96_stem16_kd` | grid detector, MobileNetV4-small-0.5, 96 px, 16-filter first layer | 150 KB file, 95 KB RAM |
| ESP32-S3 | `fomo/cam_mnv4s_96_kd` | grid detector, MobileNetV4-small, 96 px | 422 KB file, 183 KB RAM |
| ESP32-S3 (slow memory) / Pi | `fomo/s3_mnv4s_128_kd` | grid detector, 128 px | 297 KB PSRAM |
| DevKit / CAM / S3 namer | `cls/devkit_mnv4s050_96_stem16_cut3_kd` | slim classifier (first 3 stages + small head) | 163 KB file, 95 KB RAM |
| S3 namer (slow memory) / Pi | `cls/s3_mnv4s_96_kd` | classifier, MobileNetV4-small | 258 KB PSRAM |
| Pi Zero 2 W | `yolo/honest_yolo26n-seg_320_cp` | YOLO26 nano segmentation, 320 px | – |
| Laptop | `yolo/honest_yolo26s-seg_640_cp` | YOLO26 small segmentation, 640 px | – |
| Teachers (training only; ConvNeXt is also the laptop "namer") | `fomo/teacher_effb3_96`, `cls/teacher_convnext_tiny_160` | EfficientNet-B3 grid, ConvNeXt-tiny classifier | – |

The ConvNeXt teacher is stored as `best_fp16.pt` (half precision, under GitHub's 100 MB limit).
`train_classifier.load()` uses that copy automatically when `best.pt` is missing.

**Training recipe** (`scripts/recipes/queue_optimize.sh` + `after_queue.sh`):
- **Small models:** pretrained ImageNet backbones, EMA weights, and knowledge distillation from the
  teachers.
- **Grid detectors:** copy-paste of litter cut-outs and clean-beach negatives.
- **YOLO:** copy-paste 0.5, free rotations/flips, 100 epochs.

Image normalisation is folded into the first layer, so the chips feed raw pixels.
- **Chip models:** each one is exported with `export_tflite.py <run>/best.pt` (pass the checkpoint
  file, not the folder).
- **Rough training times (RTX 5060):**

  | Model | Time |
  |---|---|
  | each grid detector | 30–40 min |
  | each classifier | 10–20 min |
  | YOLO nano 320 | 80 min |
  | YOLO small 640 | 100 min |

**Metrics.**
- **Lenient score (grid detectors, and YOLO in comparisons, `fomo.match`):** a prediction counts when
  its centre falls inside the true object's box, enlarged by half a grid cell. "Finds litter" is the F1
  ignoring the material. "Names material" is the F1 requiring the right material.
- **False alarms:** detections on mosaics of litter-free test sand, per 100 m².
- **YOLO's own scores:** box/mask mAP50, which is stricter.
- **Thresholds:** tuned on the validation pictures only. The test is run once.

## 5. Firmware and the emulated chips

`firmware/litter_fomo` (ESP-IDF v6.1.1, `espressif/esp-tflite-micro`):
- **Assets:** `make_firmware_assets.py <run>` writes `main/model_data.h`, `main/model_config.h` and
  `main/test_image.h`. These are generated, not in git.
- **Run it on an emulated chip:**
```
.venv\Scripts\python scripts\make_firmware_assets.py runs\fomo\devkit_mnv4s050_96_stem16_kd
powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1                  # ESP32 DevKit
powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1 -Psram           # ESP32-CAM
powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1 -Target esp32s3  # ESP32-S3
```
- **What it prints:** free memory, model memory (arena), and the detections on the test picture. Speed
  inside QEMU is **not** real; real speed is estimated in `benchmark_boards.py`.

**Important.**
- **ESP-NN is pinned to `>=1.5.0,<1.6.0`** (`main/idf_component.yml`). Version 1.6.0 gave wrong
  convolution results in QEMU (new ESP32 MAC16 path; ESP32-S3 3×3 path). `-NoEspNn` builds with plain
  reference kernels; use it to check correctness. Recheck on real hardware before un-pinning.
- **Always compare** the chip's detections with the PC int8 model on the same test picture.
- **Memory limits:**
  - **DevKit:** the largest free block is about 124 KB, so the arena must be ≲ 116 KB.
  - **Per-channel quantisation data:** sits in the arena, about 8 B per output channel.
- **Flash layout:** `partitions.csv` uses one 4 MB app partition, because bigger models did not fit
  the default 1.5 MB.
- **Antivirus:** it sometimes breaks a build ("BUILD FAILED"). Build again; the benchmark retries 3×.
- **MobileNetV3 can't be used:** it needs the `RELU_0_TO_1` op, which ESP32 TFLM lacks, and it loses a
  lot in int8. That is why all chip models use MobileNetV4 (ReLU only).

**Real board:** the firmware has a PC-link mode. `brain_server.py` can talk to it with `serial:COM5`
(USB), or to QEMU with `tcp:127.0.0.1:5556`.

## 6. Benchmarks and tests (all results in `runs/benchmark/`)

```
.venv\Scripts\python scripts\benchmark_boards.py --qemu   # boards.md / boards.json (add --skip-yolo while training)
.venv\Scripts\python scripts\yolo_fomo_metric.py          # YOLO with the lenient metric
.venv\Scripts\python scripts\two_step.py                  # two-step on chip
.venv\Scripts\python scripts\hybrid_test.py               # chip + laptop helper
.venv\Scripts\python scripts\zero_shot.py                 # ready-made model reference
```
Speed estimates use these figures:
- ESP32: 18.8 MMAC/s
- ESP32-S3: 133 MMAC/s
- Pi Zero 2 W: 6 GMAC/s + 5 ms
- slow external memory (PSRAM): 2–4× slower

## 7. Experiments log (main findings)

| Experiment | Result | Files |
|---|---|---|
| Official vs honest split (YOLO11n) | 82.0 vs 68.2 box mAP50, so leakage is worth ~14 points | `runs/yolo` (not in git) |
| Optimisation (KD, EMA, slim first layer, MobileNetV4, copy-paste) | DevKit material 39→42.5; classifier 58.9→79.7 %; YOLO 68.2→72.1 | `boards.md` |
| Slim DevKit classifier (`--cut 3`) | better than the full-depth one (macro-F1 70.3 vs 60.4), and fits the DevKit | `cls/*cut3*` |
| Extra data: TACO + BeachLitter | more false alarms (20→29); plastic/glass traded for rare classes | `plus_comparison.md`, `*_plus` |
| Extra data: TACO only (detector / classifier) | detector −3.7 material F1; classifier macro-F1 70.3→67.0 (cardboard 45→28) | `*_taco`, `cls/*_plus` |
| Two-step on chip | DevKit 42.5→55.3, false alarms 29→12; S3 53.7→57.4, false alarms 20→7 | `two_step.json` |
| Chip + laptop helper | DevKit 66.5 material, false alarms 12 | `hybrid.json` |
| YOLO + ConvNeXt on the laptop | no gain (78.1 vs 78.0) | `hybrid.json` |
| Ready-made YOLOE-26l (no training) | finds 53.4, names 31.1 | `zero_shot.json` |

## 8. Practical rules

- **16 GB RAM:** run **one GPU job at a time** with 2–3 data workers. Parallel trainings filled the RAM.
- **Windows:** training scripts need the `if __name__ == "__main__"` guard (data-loader workers). Don't
  rely on module-level globals inside dataset workers.
- **Ultralytics paths:** Ultralytics can't read the "é" in `base non augmentée`, which is why we use
  `data/official`.
- **onnx2tf:** it needs its calibration sample `.npy` in the working folder; `export_tflite.py`
  handles this.
- **Ultralytics auto-installs:** it may auto-install packages (e.g. `clip` for YOLOE).

## 9. 3D simulation (prototype, the scenery will be redone)

- **The scenery** is built from the test split. `scripts/make_sim_assets.py` + `make_sim_ground.py`
  write `data/sim_assets/test/`, which the Godot project reads through a relative path (`ASSETS_REL`
  in `sim/beach_sim/main.gd`).
- **The AI** runs in `scripts/brain_server.py` (TCP port 5555). Godot sends the drone camera picture.
  The server cuts it into tiles at the training scale (`footprint_m`, about 1.4 m per tile), runs the
  chosen "brain", and returns detections as normalised x/y, class and score.
  - **Protocol:** `[u32 length][JSON header][raw RGB]` → `[u32 length][JSON reply]` (see the
    docstring). A new scene only has to keep this protocol, plus the camera footprint in metres.
- **Brains:** `fomo:`, `fomo-int8:`, `yolo:`, `serial:` (real ESP32), `tcp:` (QEMU). Adding
  `@devkit|@cam|@s3|@pi` makes a brain answer at that card's estimated speed (from `boards.json`).
- **Launcher:** `live_cards.ps1` starts the server with the 5 current card options, then Godot.

  | Keys | Action |
  |---|---|
  | 1–5 | switch card |
  | WASD / R F / Q E | fly |
  | P | autopilot |
  | M | show the real litter |
  | N | new litter |
  | Tab | big camera view |

## 10. Next tasks (agreed order)

1. **Jetson "best" tier:** train the largest YOLO26-seg on `data/honest`, score it, and estimate its
   speed on a Jetson Orin Nano Super (3–4 h of GPU, runs alone).
2. **Two-step in the firmware:** run detector then classifier, reusing one arena; verify in QEMU on
   DevKit / CAM / S3 against the PC int8 results.
3. **Chip + laptop helper:** the firmware sends crops (PC link now, WiFi on ESP32-CAM later); a laptop
   service names them.
4. **One testing tool:** choose card × option × settings (from `docs/TESTING_OPTIONS.md`); scores on
   the test pictures, or detections on any photo or video.
5. **Raspberry Pi 5 + AI HAT+ estimate.**
6. **Update the README** with the new results.

Later: real ESP32 DevKit test, the new simulation scenery, and the beach-footage showcase.
