# Testing options catalogue

Every model and setting that is **real and worth testing**, per card, plus the ones planned for later.
Use it to build the selector of the testing platforms (3D simulation, benchmark, real boards).

All scores are on the honest test split: 368 test pictures from beach spots never seen in training.
- **Finds / Names:** the lenient score shared by all models (`fomo.match`). "Finds" means litter was found. "Names" means it was found *and* given the right material.
- **False alarms:** litter detections on clean sand, per 100 m².
- **Chip models** are scored as int8, which is exactly what the chip computes.
- **Speeds** are estimates from published chip figures. **Memory** was measured in the ESP32 emulator (QEMU).

Status legend:
- ✅ **sim:** selectable in the simulation now, via `live_cards.ps1`.
- ✅ **scored:** measured, but not yet selectable in the simulation.
- ⏳ **to build:** planned, not done.

## 1. ESP32 DevKit V1 ($4–6, 116 KB fast memory, no camera)

| # | Option | Models | Finds | Names | False alarms | Time | Status |
|---|---|---|---|---|---|---|---|
| D1 | DevKit alone | small FOMO `fomo/devkit_mnv4s050_96_stem16_kd` | 72.6 | 42.5 | 29 | ~0.37 s/tile | ✅ sim |
| D2 | DevKit two-step on chip (finds, then names) | D1 + slim classifier `cls/devkit_mnv4s050_96_stem16_cut3_kd` | 74.2 | 55.3 | 12 | ~0.37 s + 0.35 s per item | ✅ scored · ⏳ firmware + sim |
| D3 | DevKit finds → laptop names (WiFi crops) | D1 + laptop ConvNeXt `cls/teacher_convnext_tiny_160` | 75.6 | 66.5 | 12 | ~0.37 s + radio | ✅ scored · ⏳ firmware + sim + radio link |
| D4 | Classifier only (a crop is given) | slim classifier | 79.7 % accuracy, macro-F1 70.3 | | | ~0.35 s/crop | ✅ scored |

## 2. ESP32-CAM ($6–10, camera + WiFi, 4 MB slow external memory, PSRAM)

| # | Option | Models | Finds | Names | False alarms | Time | Status |
|---|---|---|---|---|---|---|---|
| C1 | Same as DevKit (fast memory) | small FOMO | 72.6 | 42.5 | 29 | ~0.37 s | ✅ sim |
| C2 | Bigger detector in slow memory | medium FOMO `fomo/cam_mnv4s_96_kd` | 75.3 | 53.7 | 20 | ~2.6–5 s (too slow to fly) | ✅ scored (add to sim) |
| C3 | Two-step on chip | like D2 | 74.2 | 55.3 | 12 | like D2 | ✅ scored · ⏳ build |
| C4 | CAM finds → laptop names (most realistic helper: it has the camera and WiFi) | like D3 | 75.6 | 66.5 | 12 | like D3 | ✅ scored · ⏳ build |

## 3. ESP32-S3 camera board ($10–15, ~240 KB fast memory + 8 MB PSRAM)

| # | Option | Models | Finds | Names | False alarms | Time | Status |
|---|---|---|---|---|---|---|---|
| S1 | Medium detector (fast memory) | medium FOMO | 75.3 | 53.7 | 20 | ~0.18 s | ✅ sim |
| S2 | Large detector (slow memory, most accurate on chip) | `fomo/s3_mnv4s_128_kd` | 78.3 | 58.4 | 16 | ~0.65–1.3 s | ✅ scored (add to sim) |
| S3 | Two-step on chip | S1 + slim classifier | 73.2 | 57.4 | 7 | ~0.18 s + 0.05 s per item | ✅ scored · ⏳ build |
| S4 | Two-step with the bigger classifier (slow memory) | S1 + `cls/s3_mnv4s_96_kd` | 75.0 | 58.0 | 15 | slower | ✅ scored · ⏳ build (small gain) |
| S5 | S3 finds → laptop names | S1 + laptop ConvNeXt | 75.6 | 65.1 | 17 | ~0.18 s + radio | ✅ scored · ⏳ build |

## 4. Raspberry Pi Zero 2 W ($15)

| # | Option | Models | Finds | Names | Outlines | Time | Status |
|---|---|---|---|---|---|---|---|
| P1 | YOLO nano with outlines (best card working alone) | `yolo/honest_yolo26n-seg_320_cp` | 83.8 | 75.2 | ✅ | ~0.22 s | ✅ sim |
| P2 | Large FOMO (very fast, no outlines) | `fomo/s3_mnv4s_128_kd` | 78.3 | 58.4 | ❌ | ~12 ms | ✅ scored (add to sim) |

## 5. Laptop with graphics card (ground station / after the flight)

| # | Option | Models | Finds | Names | Outlines | Time | Status |
|---|---|---|---|---|---|---|---|
| L1 | YOLO small with outlines (best overall) | `yolo/honest_yolo26s-seg_640_cp` | 85.8 | 78.0 | ✅ | 6 ms | ✅ sim |
| L2 | Ready-made model, never trained on our data (reference only) | YOLOE-26 large, typed prompts | 53.4 | 31.1 | ✅ | GPU | ✅ scored (add to sim) |

## 6. Future tiers (not built)

| # | Option | Idea | Status |
|---|---|---|---|
| J1 | "Best cost" card: Jetson Orin Nano Super (~$250) | largest YOLO26 with outlines, trained on our data (3–4 h of training) | ⏳ waiting for your go |
| J2 | Raspberry Pi 5 + AI HAT+ (~$150) | medium YOLO on the Hailo chip | ⏳ idea |
| R1 | Real ESP32 DevKit over USB | already supported by the brain server (`serial:` brain); compare with the emulator; recheck esp-nn 1.6 | ⏳ needs the board |

## 7. Test settings (knobs for every option)

| Setting | Choices | Notes |
|---|---|---|
| Card speed | real-card speed / PC speed | `@devkit`, `@cam`, `@s3`, `@pi` in the brain server |
| Precision | int8 (chip-exact) / float (PC) | chip options should always use int8 |
| Detection threshold | tuned per model (stored in the model file) | lower = finds more, but more false alarms |
| Picture cut | whole tile / 2×2 smaller tiles (like flying 2× lower) | DevKit names 52.1 instead of 42.5, but finds 69.7, and takes 4× the time (float scores) |
| Two-step settings | crop = blob size × 1.0; drop the spot if "sand" > 40 %; namer = classifier (DevKit) or detector × classifier (S3) | chosen on the validation pictures |
| Flight | altitude, autopilot speed, new litter | simulation keys |
| Real vs emulated chip | emulator (QEMU, exact but slow) / real board (USB) | `tcp:` / `serial:` brains |

## 8. Kept on disk for the report, but NOT test options

| What | Why not an option |
|---|---|
| Models trained with extra data (`*_plus`, `*_taco`: TACO / BeachLitter) | lost against the current models; evidence for the "extra data didn't help" slide |
| Official-split YOLO (`official_yolo11n-seg_640`) | leaky split (82 % vs 68 % honest); only for the leakage slide |
| Full-size DevKit classifier (`cls/devkit_mnv4s050_96_stem16_kd`) | doesn't fit the DevKit; the slim one is better anyway |
| Older models (MobileNetV3 FOMO, `mobilenetv4_conv_small_050_160`, 64 px classifiers, YOLO26n without copy-paste, YOLO11n honest) | replaced by better versions; MobileNetV3 doesn't run on ESP32 |
| Teacher models (EfficientNet-B3 FOMO; ConvNeXt as a card model) | training helpers (ConvNeXt is used only as the laptop namer in D3/C4/S5) |
| YOLO + ConvNeXt on the laptop | tested: no gain (78.1 vs 78.0) |

Result files: `runs/benchmark/boards.md`, `two_step.json`, `hybrid.json`, `yolo_fomo_metric.json`, `zero_shot.json`, `runs/plus_comparison.md`.
