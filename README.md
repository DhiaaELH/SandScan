<p align="center">
  <img src="docs/media/hero.jpg" alt="SandScan: a drone over a Mediterranean beach at dawn" width="100%">
</p>

<h1 align="center">SandScan</h1>

<p align="center">
  <b>A drone that maps beach litter, with the AI on board.</b><br>
  It finds every piece, draws its outline and names its material, from an $8 chip to a Jetson.
</p>

<p align="center">
  <img alt="GREENATHON 1.0" src="https://img.shields.io/badge/GREENATHON-1.0-1f7a6d">
  <img alt="YOLO26" src="https://img.shields.io/badge/model-YOLO26%20small--seg-0b7285">
  <img alt="Mask mAP50-95" src="https://img.shields.io/badge/mask%20mAP50--95-75.3%25-2b8a3e">
  <img alt="ESP32" src="https://img.shields.io/badge/runs%20on-ESP32%20%C2%B7%20Pi%20%C2%B7%20Jetson%20%C2%B7%20phone-495057">
  <img alt="Godot" src="https://img.shields.io/badge/3D%20simulator-Godot%204-478cbf">
</p>

<p align="center">
  <a href="docs/media/sandscan_showcase.mp4"><b>▶&nbsp; Watch the 38-second showcase video</b></a>
</p>

<p align="center">
  <img src="docs/media/live_cards.gif" alt="The live simulator: the drone climbs over the sea while the AI outlines litter" width="85%">
</p>

---

## At a glance

<table>
<tr>
<td align="center" width="25%"><h2>75.3 %</h2>mask mAP50-95 on <b>1,440</b> photos the model never saw</td>
<td align="center" width="25%"><h2>82.6 %</h2>mIoU: how much our outlines overlap the real ones</td>
<td align="center" width="25%"><h2>±0.1</h2>spread over 4 trainings: the result is not luck</td>
<td align="center" width="25%"><h2>4 boards</h2>from an $8 ESP32 to a $250 Jetson, plus a phone</td>
</tr>
</table>

Plastic, glass and metal pile up on Mediterranean beaches, and today they are counted by hand. SandScan
flies a drone over the beach; a small computer on board looks straight down, **outlines every piece of
litter and names its material** (cardboard, fabric, glass, metal, plastic, wood, other). Clean-up teams get
a map: where the litter is, how much there is, and what it is made of.

Built for **GREENATHON 1.0** (ENSIT, Tunis, December 2026), challenge *Coastal-FoundationSeg*, on the
national **TUN-MED-MAR-UAV-LITTER** dataset of real drone photos of Tunisian beaches.

---

## Live in the 3D simulator

We built our own drone simulator to test every model the way it would really fly. The beach floor and the
litter are **real drone photos the models never saw**; a virtual drone flies a mapping pattern, the AI answers
at the real speed of each board, and the simulator scores it live, because it knows where every piece lies.

<p align="center">
  <img src="docs/media/sim_ai_camera.jpg" alt="The AI camera: each piece of litter outlined and named" width="100%">
</p>

<table>
<tr>
<td width="50%"><img src="docs/media/sim_scenic.jpg" alt="Scenic view, the drone climbs over the beach"></td>
<td width="50%"><img src="docs/media/sim_sea.jpg" alt="Scoring live over the sea"></td>
</tr>
<tr>
<td><b>Same $15 board, two brains.</b> The Raspberry Pi Zero 2 W runs YOLO nano with outlines, or a large
grid detector 18× faster per tile, so the drone can climb to 9 m and see 3× more beach in each picture.</td>
<td><b>Scored live.</b> Every find is checked against the real beach: found, wrong material, false alarm,
missed, on the mini-map and in the debug panel.</td>
</tr>
</table>

<p align="center">
  <img src="docs/media/eight_cards.gif" alt="Eight card models, one key each" width="85%"><br>
  <sub><b>8 card models to test, one key each:</b> ESP32 DevKit V1, ESP32-CAM, ESP32-S3, Pi Zero 2 W, laptop GPU,
  Jetson Orin Nano, a leakage test, and the final challenge model. Same beach, fresh score.</sub>
</p>

---

## One drone, four brains

<p align="center">
  <img src="docs/media/boards.gif" alt="Four boards slot into the drone's payload pod" width="85%">
</p>

The board in the drone's pod runs the AI. We built a version for every budget, and scored them all on the
same never-seen photos. For the chips we reproduce their exact 8-bit integer maths, so the scores are what
the chip really computes.

| Board | Price | What runs on it | Finds the litter | Names the material | Speed |
|---|---|---|---|---|---|
| **ESP32 DevKit V1** | ~$5 | two-step: a tiny detector finds, a tiny classifier names | 74.0 % | 55.3 % | **1.06 s per picture, measured on the real board** |
| **ESP32-CAM** | $6–10 | the same two-step program | 74.0 % | 55.3 % | ~0.8 s (est.) |
| **ESP32-S3 camera board** | $10–15 | two-step with a bigger detector | 72.7 % | 56.5 % | ~0.24 s (est.) |
| **Raspberry Pi Zero 2 W** | $15 | YOLO26 nano, with outlines | **83.8 %** | **75.2 %** | ~0.2 s (est.) |
| **NVIDIA Jetson Orin Nano Super** | ~$250 | **our final model**, YOLO26 small-seg | 75.3 % mask mAP50-95 | (jury metric, [below](#the-final-model)) | 55–80 FPS (est.) |

<sub>F1 scores on 368 never-seen beach spots of our first-round, leak-free split. The ESP32 DevKit gave exactly
the same answers as the PC on 25 of 25 test pictures. Speeds marked (est.) come from published benchmarks.</sub>

<p align="center">
  <img src="docs/media/boards.jpg" alt="ESP32-CAM, ESP32-S3, Raspberry Pi Zero 2 W and Jetson Orin Nano in the pod" width="100%">
</p>

---

## The final model

For the challenge, every team had to train a segmentation model from a fixed list, use a foundation model as
a teacher, balance the data, and test on photos never used for training or tuning. We did all of it, by the book:
**baseline → contribution → ablation → several runs → never-seen test → embedded.**

<p align="center">
  <img src="docs/media/deck_ablation.jpg" alt="Ablation table: baseline, SAM 2 teacher masks, rotations, YOLO11" width="100%">
</p>

| | Test, official COCO scorer |
|---|---|
| **YOLO26 small-seg, 4 runs** | mask mAP50-95 **75.3 ± 0.1** · mask mAP50 **92.0** · mIoU **82.6** · mask F1 **89.3** |
| Photos with no copy in training (587 of 1,440) | **74.6**: the same score, so it did not memorise |
| + SAM 2.1 teacher masks | 66.5 (mAP50 91.6: it finds litter just as well) |
| YOLO11 small-seg, same recipe | 73.9 |
| After INT8 / FP16 compression | **no accuracy lost** (77.2 / 77.0 vs 76.6) |
| Size | 11.4 M parameters · 37.3 GFLOPs at 640 × 640 |

**The honest finding.** SAM 2.1 (Meta's foundation model) re-drew all 16,362 training outlines. The model trained
on them finds and names the litter just as well, but it learns SAM's way of drawing outlines rather than the
annotators', and the jury scores against the human outlines up to 95 % overlap. We measured that
*label-style shift*, reported it, and kept the human-outline recipe, chosen on validation only.

<table>
<tr>
<td width="50%"><img src="docs/media/deck_test.jpg" alt="1,440 never-seen test photos"></td>
<td width="50%"><img src="challenge/results/class_balance.png" alt="Objects per class before and after balancing"></td>
</tr>
<tr>
<td align="center"><sub>Scored like the jury: 1,440 never-seen photos, official COCO answer key.</sub></td>
<td align="center"><sub>Balancing: rare materials repeated in training (plastic to wood 9.5 → 6.2).</sub></td>
</tr>
</table>

---

## On a phone and on a real chip

<table>
<tr>
<td width="42%"><img src="docs/media/phone_page.jpg" alt="The final model running in a phone browser"></td>
<td>
<p><b>On a phone.</b> The final model runs <b>inside Chrome on an Android phone</b>, with ONNX Runtime Web: the phone
itself does the work (its graphics chip through WebGPU, or its processor), the laptop only serves the page and the test
photos (<code>phone_showcase.ps1</code>). Same answers as the PC model: same pieces, classes and scores.</p>
<p><b>On a real $5 chip.</b> A live page sends test photos to a real <b>ESP32 DevKit V1</b> over USB and draws what the
chip answers: right material, wrong material, false alarm, missed (<code>chip_showcase.ps1</code>). It can also flash
any of our three chip programs onto the board.</p>
<p><b>In a 3D pitch.</b> Our presentation is itself a 3D scene on the simulator's beach, with flights replayed from
our real models (<code>presentation.ps1</code>).</p>
</td>
</tr>
</table>

<table>
<tr>
<td width="50%"><img src="docs/media/deck_price.jpg" alt="Accuracy for the price, per board"></td>
<td width="50%"><img src="docs/media/deck_bench_cost.jpg" alt="Speed, memory and energy per board"></td>
</tr>
</table>

---

## How it works

```mermaid
flowchart LR
    subgraph Training["Training (desktop GPU)"]
        D[9,539 drone photos<br/>7 materials] --> B[Class balancing<br/>repeat-factor sampling]
        B --> Y[YOLO26 small-seg<br/>baseline]
        S[SAM 2.1 teacher masks] -. ablation .-> Y
        Y --> E[Export: ONNX · NCNN FP16<br/>OpenVINO INT8 · TensorRT]
        B --> T[Tiny grid detectors + classifiers<br/>distilled from big teachers]
        T --> Q[8-bit TFLite Micro<br/>for the ESP32]
    end
    subgraph Flight["On the drone"]
        C[Downward camera] --> P[Picture cut into<br/>1.4 m tiles]
        P --> M{Board in the pod}
        M -->|ESP32| G[Grid detector +<br/>close-up namer]
        M -->|Pi Zero / Jetson / phone| O[YOLO outlines<br/>+ material]
        G --> L[Litter map]
        O --> L
    end
    E --> M
    Q --> M
```

---

## Run it yourself

Windows, Python via [uv](https://docs.astral.sh/uv/), [Godot 4](https://godotengine.org/) for the 3D parts.
Extract the TUN-MED-MAR-UAV-LITTER dataset into the repository folder first.

```powershell
# environment, data and simulator beaches (once)
powershell -ExecutionPolicy Bypass -File scripts\setup_laptop.ps1
# the live simulator: keys 1-8 pick a board, C scenic view, P autopilot, Tab big AI view
powershell -ExecutionPolicy Bypass -File live_cards.ps1
# the final model on a beach made only of photos it never saw
powershell -ExecutionPolicy Bypass -File live_cards.ps1 -Beach jury
# the 3D pitch
powershell -ExecutionPolicy Bypass -File presentation.ps1
# the final model on your phone, over WiFi
powershell -ExecutionPolicy Bypass -File phone_showcase.ps1
# a real ESP32 DevKit V1 over USB
powershell -ExecutionPolicy Bypass -File chip_showcase.ps1
```

| Folder | What is inside |
|---|---|
| [`challenge/`](challenge) | the GREENATHON training pipeline, results ([`RESULTS.md`](challenge/results/RESULTS.md)) and exported final model |
| [`scripts/`](scripts) | training, testing (`test_bench.py`), the simulator's AI helper, the showcase pages |
| [`firmware/`](firmware) | the ESP32 program (TensorFlow Lite Micro + ESP-NN) and ready-to-flash builds |
| [`sim/beach_sim/`](sim/beach_sim) | the Godot simulator and the 3D presentation (`mission/`) |
| [`runs/`](runs) | the trained models used by the boards and the simulator, with their scores |
| [`docs/`](docs) | [technical guide](docs/TECHNICAL.md), [testing options](docs/TESTING_OPTIONS.md), the [challenge rules](docs/challenge) |

**Built with** Python · PyTorch · Ultralytics YOLO26 / YOLO11 · SAM 2.1 · timm · pycocotools · OpenCV ·
ONNX · NCNN · OpenVINO · TensorRT · TensorFlow Lite Micro · ESP-IDF · QEMU · ONNX Runtime Web · Godot 4.

---

## Honest notes

- Each challenge model trained for 9 epochs, set by the competition's time limit; the same for every model, so
  the comparisons are fair, but longer training would likely score higher.
- Jetson and most board speeds are estimates from published benchmarks; the ESP32 DevKit timings are measured.
- The simulator is harder than the test set (litter cut-outs pasted on a composed beach), so its live scores
  are lower than the test scores.

## Credits

Dataset: **TUN-MED-MAR-UAV-LITTER** (Roboflow, CC BY 4.0). Teacher: **SAM 2.1** (Meta, Apache-2.0). Models:
**Ultralytics YOLO26 / YOLO11** (AGPL-3.0). 3D models: "DJI Inspire 3" by polyman, "ESP32-CAM dummy" by
YouniqueIdeaStudio, "Raspberry Pi Zero W v1.1" by Vacui (Sketchfab, CC-BY-4.0); ESP32-S3-WROOM-1 by Espressif
(CC-BY-SA-4.0). Sky, sand, rocks and driftwood: Poly Haven (CC0). Type: Instrument Serif and Instrument Sans (OFL).

<p align="center"><sub>SandScan · GREENATHON 1.0 · Coastal-FoundationSeg</sub></p>
