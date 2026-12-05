# Testing options catalogue

Every model and setting that is real and worth testing, per card. Run any of them with
`scripts/test_bench.py --option <ID>` (see `--list`).

**What the scores mean.** Every number comes from `test_bench.py` on the 368 pictures of the honest test
split (beach spots never seen in training). All options use the same lenient rule (`fomo.match`):
- **Finds:** litter found.
- **Names:** found *and* the right material.
- **False alarms:** detections on clean test sand, per 100 m².

**How the scores were computed.** Chip options are int8 with **chip-exact maths** (`TFLITE_REF=1`,
bit-exact with TensorFlow Lite Micro).
- **Time per picture:** estimated for the real card from published chip figures (`benchmark_boards.py`).
  Two-step and helper times include the measured average number of close-ups per picture. Helper times
  include ~80 ms of WiFi per close-up.
- **Memory:** measured in the ESP32 emulator (QEMU).

**Status:**
- 🟢 **fw:** built into the ESP32 program and verified in the emulator.
- 🔵 **sim:** selectable in the current 3D simulation prototype (`live_cards.ps1`: keys 1–6 = card,
  O = next option). The simulation runs the same models and settings as `test_bench.py`, and answers at
  each card's estimated speed.
- ⚪ **PC:** scored on the PC only.

## 1. ESP32 DevKit V1 ($4–6, 116 KB fast memory, no camera)

| ID | Option | Finds | Names | False alarms | Time | Memory | Status |
|---|---|---|---|---|---|---|---|
| D1 | Detector alone (small grid detector) | 72.3 | 40.6 | 28.5 | ~0.37 s | 94.6 KB | 🟢 fw · 🔵 sim |
| D2 | **Two-step on chip** (finds, then the slim classifier names) | 74.0 | 55.3 | 12.9 | ~0.8 s | 97.7 KB (shared) | 🟢 fw (25/25 identical to the PC) · 🔵 sim |
| D3 | **Finds → laptop names** (positions sent to the laptop) | 75.5 | **66.8** | **9.7** | ~0.5 s + laptop | 94.6 KB | 🟢 fw (25/25 identical) · 🔵 sim |

## 2. ESP32-CAM ($6–10, camera + WiFi, 4 MB slow external memory)

| ID | Option | Finds | Names | False alarms | Time | Memory | Status |
|---|---|---|---|---|---|---|---|
| C1 | Same detector as the DevKit | 72.3 | 40.6 | 28.5 | ~0.37 s | 94.6 KB fast | 🟢 fw · 🔵 sim |
| C2 | Bigger detector (only fits slow memory) | 75.0 | 54.5 | 16.8 | ~3.9 s, too slow to fly | 182.5 KB PSRAM | 🟢 fw · 🔵 sim |
| C3 | Two-step on chip | 74.0 | 55.3 | 12.9 | ~0.8 s | 97.7 KB fast | 🟢 fw · 🔵 sim |
| C4 | **Finds → laptop names** (the CAM keeps the picture, cuts the close-ups and sends ~63 KB per picture) | 75.5 | **66.8** | **9.7** | ~0.5 s + WiFi | 94.6 KB fast + picture in PSRAM | 🟢 fw over serial (22/25 identical; WiFi to do) · 🔵 sim |

## 3. ESP32-S3 camera board ($10–15, ~240 KB fast memory + 8 MB PSRAM)

| ID | Option | Finds | Names | False alarms | Time | Memory | Status |
|---|---|---|---|---|---|---|---|
| S1 | Medium detector | 75.0 | 54.5 | 16.8 | ~0.18 s | 182.6 KB fast | 🟢 fw · 🔵 sim |
| S2 | Large detector (slow memory) | 77.5 | 58.6 | 17.5 | ~1.0 s | 296.6 KB PSRAM | 🟢 fw · 🔵 sim |
| S3 | **Two-step on chip** | 72.7 | 56.5 | **9.1** | ~0.24 s | 187.0 KB fast (shared) | 🟢 fw (25/25 identical) · 🔵 sim |
| S4 | Two-step, bigger classifier | 75.9 | 60.2 | 12.9 | ~1.1 s | 257.8 KB PSRAM | ⚪ PC (classifier fits PSRAM only) · 🔵 sim |
| S5 | **Finds → laptop names** | 76.2 | **66.5** | 11.6 | ~0.28 s + WiFi | 182.6 KB fast | 🟢 fw (same build as C4) · 🔵 sim |

## 4. Raspberry Pi Zero 2 W ($15)

| ID | Option | Finds | Names | False alarms | Outlines | Time | Status |
|---|---|---|---|---|---|---|---|
| P1 | **YOLO nano with outlines** (best card working alone) | **83.8** | **75.2** | **8.4** | ✅ | ~0.22 s | ⚪ PC · 🔵 sim |
| P2 | Large grid detector (very fast, no outlines) | 77.5 | 58.6 | 17.5 | ❌ | ~12 ms | ⚪ PC · 🔵 sim |

## 5. Laptop with graphics card (ground station / after the flight)

| ID | Option | Finds | Names | False alarms | Outlines | Time | Status |
|---|---|---|---|---|---|---|---|
| L1 | YOLO small with outlines | 85.8 | 78.0 | 3.9 | ✅ | 6 ms | ⚪ PC · 🔵 sim |
| L2 | Ready-made YOLOE, never trained on our data (reference only) | 53.4 | 31.1 | – | ✅ | GPU | ⚪ PC |

## 6. Above $20 (see `runs/benchmark/upper_tiers.md`)

| ID | Option | Finds | Names | False alarms | Time (estimated) | Status |
|---|---|---|---|---|---|---|
| J1 | Jetson Orin Nano Super (~$250): YOLO26 medium with outlines | **86.9** | **78.3** | **2.6** | ~12–18 ms (15 ms on our laptop GPU) | ⚪ PC (model trained on our data) · 🔵 sim |
| J2 | Raspberry Pi 5 + AI HAT+ (~$150): runs L1 | 85.8 | 78.0 | 3.9 | ~15–30 ms | estimate only |
| R1 | Real ESP32 boards over USB | | | | | needs the boards (`chip_link_test.py --serial COMx`) |

## 7. Settings (for every option)

| Setting | Choices | How |
|---|---|---|
| Maths of chip models | chip-exact int8 / fast PC int8 / float | `--math chip / fast / float` |
| Detection threshold | tuned per model (stored in the model file) | `--threshold 0.7` |
| Picture cut | whole tile / 2×2 smaller tiles (like flying 2× lower, 4× the time) | `--tiles 2` |
| Your own pictures or video | detections drawn and saved to `runs/test_bench/input/` | `--input <folder or video> --tile-px <pixels per ~1.4 m>` |
| Two-step / helper settings | close-up = blob size × 1.0; drop the spot if "sand" > 40 %; the namer is the classifier (DevKit) or detector × classifier (S3) | chosen on the validation pictures (`two_step.json`, `hybrid.json`) |
| Emulated vs real chip | emulator (exact maths, not real speed) / real board | `esp32_virtual_run.ps1 -Tcp` / `--serial` |
| Simulation | altitude, speed, new litter, card speed (`@devkit`…) | `live_cards.ps1` (prototype) |

## 8. Kept on disk for the report, but NOT test options

| What | Why not an option |
|---|---|
| Models trained with extra data (`*_plus`, `*_taco`: TACO / BeachLitter) | lost against the current models; evidence for the "extra data didn't help" slide |
| Official-split YOLO (`official_yolo11n-seg_640`) | leaky split (82 % vs 68 % honest); only for the leakage slide and the sim's leakage test card (O1, next to the same model on the honest split, H1) |
| Full-size DevKit classifier | doesn't fit the DevKit; the slim one is better anyway |
| Older models (MobileNetV3 FOMO, 160 px FOMO, 64 px classifiers, YOLO26n without copy-paste, YOLO11n honest, YOLO26l) | replaced by better versions; MobileNetV3 doesn't run on ESP32; YOLO26l was too slow to train on 8 GB |
| Teacher models (EfficientNet-B3 grid detector) | training helpers; ConvNeXt is used as the laptop namer in D3/C4/S5 |
| YOLO + ConvNeXt on the laptop | tested: no gain (78.1 vs 78.0) |
