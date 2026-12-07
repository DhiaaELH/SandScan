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
| `scripts/test_bench.py` | **The testing tool:** every card × design × setting of `docs/TESTING_OPTIONS.md`, scored on the test pictures, or drawn on your own photos/videos |
| `scripts/setup_laptop.ps1`, `requirements-laptop.txt` | Quick testing-only setup on another PC (section 2) |
| `scripts/chip_link_test.py` | Drives the ESP32 program over its serial link (emulator or real board) and checks it gives the PC's exact answers (two-step builds) |
| `scripts/laptop_helper.py` | The laptop side of "chip finds → laptop names": talks to a helper-build chip, names the close-ups, checks against the PC |
| `scripts/make_extra_data.py`, `download_taco.py`, `compare_plus.py`, `baseline.py` | Extra-dataset experiment (TACO / BeachLitter): build, compare, safety copy/restore. **Result: it did not help** |
| `scripts/brain_server.py`, `make_sim_assets.py`, `make_sim_ground.py`, `check_sim_floor.py`, `check_sim_link.py`, and `live_cards.ps1` (root) | 3D simulation support (see section 9 and `SIM_SCENERY_BRIEF.md`) |
| `scripts/recipes/*.sh` | The exact training sequences we ran (run with Git Bash) |
| `firmware/litter_fomo/` | ESP-IDF project: TensorFlow Lite Micro + ESP-NN. Three builds: detector alone, **two-step** (detector + classifier sharing one memory block), **laptop helper** (detector, close-ups go to the laptop) |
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

**Quick setup on another PC (testing only, no training), ~15–25 min:**
1. Install `uv` (`winget install astral-sh.uv`) and 7-Zip; get this repo (clone or ZIP).
2. Download `TUN-MED-MAR-UAV-LITTER.rar` (1.2 GB) from https://zenodo.org/records/23624900 and extract
   it into the repo folder (section 3).
3. `powershell -ExecutionPolicy Bypass -File scripts\setup_laptop.ps1` (add `-Gpu` for the CUDA 12.6
   PyTorch build). It installs the CPU PyTorch and `requirements-laptop.txt` (~3 min), rebuilds the
   honest split (~35 s, identical files to ours thanks to fixed seeds), and runs one check (P1).

Every `test_bench.py` option works on the CPU, and the chip options give the same numbers there. The
emulator (ESP-IDF + QEMU) and Godot are not part of the quick setup: the ESP-IDF install alone takes
longer than 30 min.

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

**Tested on a real ESP32 DevKit V1 (2026-12-05).** `firmware\test_devkit.ps1` flashes the three prebuilt
programs (`firmware/prebuilt/*.bin`, see `firmware/PREBUILT_FOR_LAPTOP.md`) one after the other and
checks each one. Results are saved in `runs/devkit_real/`.

| Build | Real speed | Chip vs PC on 25 test pictures |
|---|---|---|
| Detector alone | 447 ms per picture (2.2 pictures/s) | self-test: same 2 spots as the PC int8 model |
| Two-step | 1059 ms per picture on average (detector + one close-up per spot) | 25 of 25 identical (same spots, same names) |
| Laptop helper | 447 ms per picture on the chip | 25 of 25 identical (same spots, same names) |

- **Live showcase page:** `powershell -ExecutionPolicy Bypass -File chip_showcase.ps1` opens a page
  (`scripts/chip_showcase.py` + `.html`, at http://127.0.0.1:8765) that sends the test pictures to the
  board and draws the chip's answers: green = right material, amber = wrong material, red = false alarm,
  dashed = missed. Arrow keys or Previous / Next change the picture, Space plays them in a loop. It shows
  the speed measured live, the official test-set scores of the program on the card, the chip's memory
  and the chip-vs-PC check. It can also write another of the three programs to the card. The page
  works out by itself which program is on the card.
- **USB driver:** the board's USB chip is a CP2102. Windows needs the Silicon Labs CP210x driver; it is
  also in the Microsoft Update Catalog (search `VID_10C4&PID_EA60`).
- **Opening the port restarts the board.** The USB chip can also still hold an old `READY` from the
  last session. `chip_link_test.py` therefore restarts the board itself and waits for a fresh start-up
  before it sends a picture.
- **Laptop helper on the DevKit:** only the `img` link works (the chip sends spot positions and the
  laptop cuts the close-ups). The `ful` link needs PSRAM, which the DevKit does not have.
- **Self-test text:** the self-test still says "emulator, not real speed" next to the two-step time;
  on the real board, the numbers it prints are the real ones.

**Three builds** (`make_firmware_assets.py` writes `TWO_STEP` / `HELPER` into `model_config.h`):

| Build | Command | What the chip does |
|---|---|---|
| Detector alone | `make_firmware_assets.py runs/fomo/<det>` | finds and names with the grid detector |
| **Two-step** | `... runs/fomo/<det> --cls runs/cls/devkit_mnv4s050_96_stem16_cut3_kd` | detector, then the slim classifier names each spot or drops it as sand |
| **Laptop helper** | `... runs/fomo/<det> --helper` | finds only; the laptop names (`scripts/laptop_helper.py`) |

**How the two-step build works:**
- **Shared memory:** both models share **one memory block**; the interpreter is rebuilt when switching,
  which takes about 20 ms.
- **No extra copy:** each close-up is shrunk straight from the full picture into the classifier input.
- **Settings:** taken from `runs/benchmark/two_step.json`.
- **Self-test:** the built-in self-test uses a 640 px test picture stored in flash. It prints the chip's
  answer next to the PC's.

| Card | Detector | Classifier | Memory needed (same block) |
|---|---|---|---|
| DevKit | 96.9 KB | 97.7 KB | 97.7 KB |
| ESP32-CAM | 96.8 KB | 97.7 KB | 97.7 KB |
| S3 | 187.0 KB | 97.8 KB | 187.0 KB |

All fit in fast internal RAM.

**Link protocol additions** (see the comment at the top of `main.cc`):
- **Two-step builds:** the chip asks `CROP <i> <cx> <cy> <side>`, the PC answers `CRP!` + RGB, and the
  chip replies `NAME <i> <class> <p_sand>`.
- **Helper builds:** `SPOT ...` lines tell the laptop where to look (the laptop holds the picture). With
  `FUL!` + size + RGB, sent in 4 KB pieces each confirmed by `ACK`, the chip keeps the whole picture in
  PSRAM like a camera frame and sends `CROPDATA <i> <n>` + n×n×3 bytes per spot.

**Checking the chip against the PC.** `-Tcp 5556` keeps the emulated chip running with its serial port on
TCP. The emulator waits for the PC to connect.
```
powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1 -Tcp 5556
.venv\Scripts\python scripts\chip_link_test.py --detector runs\fomo\devkit_mnv4s050_96_stem16_kd --classifier runs\cls\devkit_mnv4s050_96_stem16_cut3_kd --n 25
.venv\Scripts\python scripts\laptop_helper.py --detector runs\fomo\devkit_mnv4s050_96_stem16_kd --link img --n 25
```

| Build / path | Card | Result on 25 test pictures |
|---|---|---|
| Two-step | DevKit | identical items and names on 25/25 |
| Two-step | S3 | identical on 25/25 |
| Helper, `img` path | DevKit | identical on 25/25 |
| Helper, `full` camera-card path | ESP32-CAM | the chip shrinks the picture itself, which rounds slightly differently: 22/25 same items and names (positions within half a grid cell); ~63 KB of close-ups per picture |

**Chip-exact maths on the PC.** With `TFLITE_REF=1`, the PC uses TFLite's reference kernels. These are
bit-exact with TFLM on the chip, verified cell by cell. The default fast XNNPACK kernels round differently
at a few edge cells, which changes scores by up to ±2 points. `test_bench.py` uses chip-exact maths by
default.

## 6. Benchmarks and tests (all results in `runs/benchmark/`)

```
.venv\Scripts\python scripts\benchmark_boards.py --qemu   # boards.md / boards.json (add --skip-yolo while training)
.venv\Scripts\python scripts\yolo_fomo_metric.py          # YOLO with the lenient metric
.venv\Scripts\python scripts\two_step.py                  # two-step on chip
.venv\Scripts\python scripts\hybrid_test.py               # chip + laptop helper
.venv\Scripts\python scripts\zero_shot.py                 # ready-made model reference
.venv\Scripts\python scripts\test_bench.py --list         # THE testing tool: every option of docs/TESTING_OPTIONS.md
.venv\Scripts\python scripts\test_bench.py --option D1 D2 D3 --math chip      # -> runs/test_bench/results.md
.venv\Scripts\python scripts\test_bench.py --card s3 --tiles 2
.venv\Scripts\python scripts\test_bench.py --option D2 P1 --input footage\beach.mp4 --tile-px 640
```
`--input` draws the detections on your own photos (a folder) or a video. Set `--tile-px` to how many pixels
show about 1.4 m of beach. Annotated files go to `runs/test_bench/input/`.

Estimates for cards above $20 (Jetson, Pi 5 + AI HAT+) are in `runs/benchmark/upper_tiers.md`.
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
- **Surroundings** (`sim/beach_sim/scenery.gd`, CC0 assets in `sim/beach_sim/assets/`): sky photo + sun,
  sea (depth-based colour and foam, breaking waves, waves that run up a 4.5 m sand strip in front of the
  survey), dunes with grass, cliff headlands, ridged mountains with haze, rocks, driftwood, sand fence,
  seagulls, and a FPS / memory readout with a laptop / desktop quality switch (G).
  - **What the AI camera sees is unchanged.** Its pictures over the survey are byte-identical to the
    prototype. Three things make sure of it:
    - the AI camera has its own plain `Environment`;
    - the decorations are on `HUMAN_ONLY_LAYER`;
    - the ground stays under the photos.
  - **The old sea plane covered the first 0.6 m of the photos.** It reached z = +0.6 m and its wave crests
    rose above the photos. The new sea stops at the waterline, 4.5 m in front of the photos.
  - **No visible seam:** around the survey area the sand shows the photo mirrored at its edge, then fades
    into the normal sand.
  - **Black padding:** some photo tiles (`make_sim_ground.py`) have a few cm of black padding at the
    outer edge: 8 cm on the right, 11 cm at the far edge. It is measured at start-up and covered with
    mirrored photo, on `HUMAN_ONLY_LAYER` only, so the AI still sees the tiles as they are.
  - **Laptop (GTX 1050, laptop quality):** 94–119 fps with vsync off, without the AI helper. With the
    helper running and vsync on: 55–60 fps while flying.
- **The AI** runs in `scripts/brain_server.py` (TCP port 5555). Godot sends the drone camera picture.
  The server cuts it into tiles at the training scale (`footprint_m`, about 1.4 m per tile), runs the
  chosen "brain", and returns detections as normalised x/y, class and score.
  - **Protocol:** `[u32 length][JSON header][raw RGB]` → `[u32 length][JSON reply]` (see the
    docstring). A new scene only has to keep this protocol, plus the camera footprint in metres.
- **Brains:** `fomo:`, `fomo-int8:`, `yolo:`, `serial:` (real ESP32), `tcp:` (QEMU). Adding
  `@devkit|@cam|@s3|@pi` makes a brain answer at that card's estimated speed (from `boards.json`).
- **`opt:<ID>` brains** run any option of `docs/TESTING_OPTIONS.md` through `test_bench.make()`: same
  models, settings and chip-exact maths (checked: identical detections to `test_bench.py` on test pictures
  for all 16 options and H1/O1). Each tile is resized to 640 px like the test pictures. The answer is delayed to the
  card's estimated time: detector time per tile, plus classifier time (two-step) or ~80 ms of WiFi (helper)
  per close-up (`test_bench.card_ms`). Laptop, Jetson and the leakage test answer at real PC GPU time. C1/C3 share D1/D2's
  loaded models. YOLO options (P1, L1, J1, H1, O1) also send each piece's outline (`poly`, simplified mask polygon
  in camera-picture fractions), drawn filled in the AI camera view. Chip options only give a position
  (circle) and send `score = -1` (no score).
- **Launcher:** `live_cards.ps1` stops any leftover `brain_server.py` on port 5555, then starts a fresh one
  (hidden, log in `runs/sim/brain_server.log`) with all 16 options plus the leakage test (H1, O1), waits until port 5555 listens, and
  opens Godot (`Start-Process` + `WaitForExit`, because `& godot` returns at once). If the server fails, the
  launcher shows its last messages and stays open. For a second test copy: `brain_server.py --port 5556`
  and `godot --path sim/beach_sim -- --port 5556` (also `--demo --seconds 30 --brain 2`: autopilot +
  screenshots in `runs/sim/shots`).
- **Leakage test card (H1 / O1):** the same YOLO11 nano trained on the honest split (H1) and on the
  original split (O1). O1's test score is on the original test pictures (finds 86.1 / names 81.7 vs
  H1 85.3 / 75.6 on the honest ones). The sim beach is built from the honest test pictures, and 300 of
  those 368 are in O1's training pictures, so O1 looks better in the sim than it is (on those pictures:
  finds 92.1 / names 89.6); its info line says so.
- **Cards and options:** the hello reply gives each brain a `card` and `card_name`. Keys 1–9 pick the card
  (by key position, so AZERTY and the numpad work), and O cycles that card's options. Switching rebuilds the
  same litter layout (`beach_seed`), so every option starts with a fresh, comparable score; N makes a new
  beach.

  | Keys | Action |
  |---|---|
  | 1–7 | switch card (the list is shown at the top left; 7 = leakage test) |
  | O | next option of this card (e.g. DevKit: two-step → laptop helper → alone) |
  | WASD / R F / Q E | fly |
  | P | autopilot on / off (any flying key also stops it) |
  | C | camera: survey view (default, looks down at the strip being analysed) / scenic view (horizon) |
  | M | show the real litter |
  | N | new litter |
  | Tab | big camera view |
  | G | graphics quality laptop / desktop |

- **Each card opens on its recommended option** (`live_cards.ps1` lists D2, C3, S3 first); O reaches the others.
- **Detection display (only what is drawn; the scoring is unchanged):**
  - Each answer's detections are pinned to the **ground** (`_show_dets`): their outline or circle is
    projected from the picture they came from onto the beach, then drawn in the *current* AI camera view.
    So the outlines stay on the litter while the drone keeps flying during the next answer.
  - The previous answer fades out (0.45 s) when a new one arrives; new outlines fade in (0.25 s).
  - YOLO outlines below 35 % confidence are not drawn (`SHOW_MIN_SCORE`); they still count in the score.
  - The AI camera view shows a status badge (`ANALYSING 1.2 s | 3 TRACKED`, `3 LITTER DETECTED`,
    `CLEAR - NO LITTER`), a scan line while the AI works, corner brackets and a label (material + confidence)
    per piece.
  - The same outlines glow on the sand in the chase view (`_update_detect_mesh`, `HUMAN_ONLY_LAYER`).
- **The autopilot waits for the AI** like a mapping drone (`_ap_hold`): it never moves more than 40 % of
  the picture width past the last picture before that picture's answer is back. So every spot is in at
  least two pictures (the voting needs 2), whatever the card's speed. The survey starts at the beach
  corner nearest the drone.
- **Challenge models** (GREENATHON Coastal-FoundationSeg, `challenge/kaggle/pipeline.py`): `live_cards.ps1`
  adds up to 3 YOLO models found in `runs/challenge/<name>/weights/best.pt` as extra cards (keys 7–9), with
  the `yolo:` brain. Copy the Kaggle job's `out/runs/<job>/` folders there. RF-DETR models cannot be loaded
  by the helper yet.
- **The final model is card 7** (`runs/challenge/final_yolo26s`, YOLO26 small-seg, section 11). When a
  `metrics.json` sits next to the weights, the helper names the card "Final model (Jetson)", draws its
  outlines (at most 64 points each) and uses confidence 0.56, the best F1 on the **valid** pictures.
- **Fair beach for the final model:** the jury's dataset has the same photos as ours, split differently:
  323 of the 368 pictures our default beach is made from are in the jury's training split. So the final
  model gets its own beach, made only of jury test pictures that have no copy in train or valid. No download
  and no pictures in git: `challenge/results/jury_beach_pictures.json` lists where 493 of them are in the
  Zenodo copy every PC has (`base augmentee/base2`); `scripts/setup_laptop.ps1` builds it, or
  `.venv\Scripts\python scripts\make_jury_beach.py`. Then
  `powershell -ExecutionPolicy Bypass -File live_cards.ps1 -Beach jury`. The info line of every card says
  which beach is fair for it (the default beach stays the fair one for the earlier cards).

## 10. Status

**The project is finished (December 2026, after GREENATHON 1.0).** The repository is kept as a showcase;
nothing below is planned any more.

**Done:**
- The GREENATHON final model, the jury beach and card 7 in the simulator (section 11).
- Real ESP32 DevKit V1 tests: the three prebuilt programs flashed and checked against the PC (25 / 25
  identical), live showcase page `chip_showcase.ps1`.
- The final model on an Android phone, in Chrome (`phone_showcase.ps1`).
- The 3D presentation (`presentation.ps1`) and the realistic simulator scenery.
- Two-step and laptop-helper builds in the firmware, verified in QEMU (section 5).
- The testing tool (`test_bench.py`).
- Estimates for cards above $20 (`runs/benchmark/upper_tiers.md`).
- The Jetson-tier model (`yolo26m-seg`, `runs/yolo/honest_yolo26m-seg_640_cp`). The large `yolo26l-seg`
  was too slow on an 8 GB card: ~12 h. Batch 6 avoids running out of graphics memory.
  Honest test: box mAP50 76.6 %, mask mAP50 74.8 %; lenient finds / names 86.9 / 78.3, false alarms 2.6
  (threshold 0.35, `yolo_fomo_metric.py`). It is only slightly better than yolo26s (85.8 / 78.0): more
  model size gives little now. The `ultralytics` checkpoint stores a `git` entry with the local repo
  path, so strip it (and the `train_args` paths) before committing a newly trained `.pt`.

**Ideas left open** (for anyone who picks this up):
1. WiFi link for the laptop helper on the ESP32-CAM (today the close-ups travel over the serial link).
2. Longer training of the final model (9 epochs per run here, set by the competition's time limit), and the
   nadir rotation augmentation, which slowed short runs but should help longer ones.
3. A real Jetson measurement of the final model with `challenge/kaggle/board_bench.py` (the speeds quoted are
   estimates from published benchmarks).
4. Showcase on real beach footage: `test_bench.py --input`.

The scenery rules the teammates followed are in [SIM_SCENERY_BRIEF.md](SIM_SCENERY_BRIEF.md).

## 11. GREENATHON final model (Coastal-FoundationSeg)

Trained on the jury's dataset (Roboflow `anas-aouadi-28tuc` v1: 7,624 train / 475 valid / 1,440 test) with
`challenge/kaggle/opus.py`, which reuses Dhia's `pipeline.py` (data prep, balancing, SAM 2.1 teacher, COCO
evaluation, exports) and `run_desktop.py` (single-GPU settings). One RTX 5060, 9 epochs per run (~40 min).
Full write-up with every table: `challenge/results/RESULTS.md`; scores of every run, statistics and the
exported final model (ONNX, NCNN FP16, OpenVINO INT8) are in `challenge/results/` too.

| | Test (official COCO answer key) |
|---|---|
| **YOLO26 small-seg, 4 seeds** | mask mAP50-95 **75.3 ± 0.1**, mask mAP50 92.0, mIoU **82.6**, mask F1 89.3 |
| Pictures with no copy in training (587) | mask mAP50-95 74.6 |
| + SAM 2 teacher masks | 66.5 (mAP50 91.6: finds as well, but SAM's contour style loses points at IoU 0.95) |
| + SAM 2 masks + nadir rotation | 63.8 |
| YOLO11 small-seg, same recipe | 73.9 |
| After INT8 (OpenVINO) / FP16 (NCNN) | no loss (77.2 / 77.0 vs 76.6, Ultralytics scorer) |

Exports: ONNX, NCNN FP16 (phone), OpenVINO INT8; TensorRT is built on the Jetson from the ONNX file.
Board measurements (PDF part P5): `challenge/kaggle/board_bench.py` (FPS, latency p50/p95, RAM, power,
J/picture, temperature, throttling). Reference on the RTX 5060 (PyTorch FP32): 51.8 FPS, p95 22.5 ms.
Presentation numbers: `sim/beach_sim/mission/pitch_data.json` ("challenge", "dataset", "baseline", "test").

**Phone showcase (the final model running on an Android phone).** `phone_showcase.ps1` starts a small
server on the laptop (`scripts/phone_showcase.py` + `.html`, port 8766). The phone opens the address it prints
in Chrome. The model runs **on the phone**, inside Chrome, with ONNX Runtime Web 1.31 (the phone's graphics
chip with WebGPU, or its processor with WebAssembly). The laptop only sends the page, the ONNX file
(`challenge/results/final/s_base_s0.onnx`, the same weights as card 7) and the test pictures, and computes nothing.
- **Pictures:** the 587 jury test pictures with no copy in training (`challenge/results/test_split.json`
  "clean"), read from the Roboflow download (`%USERPROFILE%\datasets\coastal_litter_v1\yolo`, `--data` to
  change; fallback `data\jury\test`). Swipe, Prev / Next or Auto-play to cycle through them.
- **Shown:** outlines coloured like the ESP32 page (green right material, amber wrong material, red false
  alarm, dashed missed); speed measured live on the phone; the official jury-test scores (mask mAP50-95,
  mAP50, mIoU from `runs/challenge/final_yolo26s/metrics.json`); the session's found / right / false alarms.
- **Same answers as the PC:** the page decodes the model like Ultralytics (confidence 0.56 like card 7,
  per-class NMS 0.7, outlines from the 32 prototypes). Checked in Edge on 6 pictures: same pieces, classes and
  scores as `best.pt`, outline areas within 1 %. `?selftest=N` sends the page's answers for the first N
  pictures to `runs/phone_showcase/reports.jsonl`.
- **Speed:** Chrome allows the graphics chip and several processor cores only on a "secure" page. Over WiFi
  (http) the page falls back to one processor core (several seconds per picture). To get the fast mode, in
  Chrome on the phone open `chrome://flags/#unsafely-treat-insecure-origin-as-secure`, enter the address
  (e.g. `http://192.168.0.107:8766`), set it to Enabled and relaunch Chrome.
- The browser AI engine is downloaded once into `runs/phone_showcase/ort/` (not in git).
