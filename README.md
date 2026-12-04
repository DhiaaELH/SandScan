# Beach litter AI on cheap drone cards

**Greenathon project.** A small drone flies 3–7 m above a beach. A cheap computer on board looks at the
camera picture, finds the litter, and says what it is made of: cardboard, fabric, glass, metal, plastic,
wood or other. The result is a litter map that tells clean-up teams where to go and what to bring.

We built and tested this on four cards that each cost **under $20**, from a $5 microcontroller to a
$15 mini-computer. We also built a laptop option that analyses the flight afterwards.

> Developers and teammates: the technical guide is in **[docs/TECHNICAL.md](docs/TECHNICAL.md)**.

---

## What each card can do

All numbers come from **368 test pictures of beach spots the AI never saw during training** (see
"Honest scores" below).
- **Finds litter**: how well it spots each piece.
- **Names material**: the piece is found *and* its material is correct.
- **False alarms**: things flagged on clean sand, per 100 m².

| Card | Price | AI it runs | Finds litter | Names material | False alarms | Draws outlines | Time per picture* |
|---|---|---|---|---|---|---|---|
| **ESP32 DevKit V1** | $4–6 | tiny "grid" detector | 72.6 % | 42.5 % | 29 | no | ~0.4 s |
| **ESP32-CAM** | $6–10 | same tiny detector | 72.6 % | 42.5 % | 29 | no | ~0.4 s |
| **ESP32-S3 camera board** | $10–15 | bigger grid detector | 75.3 % | 53.7 % | 20 | no | ~0.2 s |
| **Raspberry Pi Zero 2 W** | $15 | YOLO nano (outlines) | **83.8 %** | **75.2 %** | – | **yes** | ~0.2 s |
| Laptop with graphics card (after the flight) | – | YOLO small (outlines) | 85.8 % | 78.0 % | – | yes | 6 ms |

\* A picture covers about 1.4 m × 1.4 m of beach. Chip speeds are estimates from the chip makers'
published figures. Memory use was measured on emulated chips, and every model fits its card.

### Two better designs, already tested

| Design | Card | Finds litter | Names material | False alarms |
|---|---|---|---|---|
| **Two-step on the chip**: the detector finds a spot, then a second small model looks at a close-up and names it | ESP32 DevKit | 74.2 % | **55.3 %** | 12 |
| | ESP32-S3 | 73.2 % | 57.4 % | 7 |
| **Card + laptop helper**: the card finds the litter and sends small close-ups by WiFi; the laptop names them | ESP32 DevKit | 75.6 % | **66.5 %** | 12 |

These have been measured but are not yet built into the card programs. See "What's next".

---

## How it works (simple version)

1. **The picture is cut into squares** of about 1.4 m × 1.4 m of beach, the scale the AI was trained on.
2. **On the ESP32 chips**, a tiny "grid" detector splits each square into a 12 × 12 grid. For every cell it
   says "sand" or a material. Neighbouring litter cells become one detected object. It is small enough
   to fit in **95 KB of memory**.
3. **On the Pi Zero and the laptop**, a YOLO model draws the exact outline of each object and names it.
4. Each card gets the biggest model it can run, because the cards have very different memory (from
   116 KB to 512 MB).
5. **The chip models are compressed to 8-bit numbers (int8)**, the format the chips compute in. All
   chip scores above are measured on that compressed version, so they are what the chip really
   produces.

---

## Honest scores (why our numbers look lower than the dataset paper)

The dataset's pictures are cut from drone **videos**. In the official split, the test pictures were
often taken a fraction of a second before or after a training picture, at the same spot. Five of them
are exact copies. A model can score very high there just by remembering the training pictures.

- **Our honest split:** we regrouped the pictures so that **whole filming spots** are either in training
  or in testing, never both.
- **Same model, both splits:** the same YOLO model, trained the same way, scores **82 %** on the
  official split and **68 %** on ours (strict box score, mAP50). That 14-point gap is the memory effect.
- **Why it matters:** the ~99 % reported for this dataset comes from the official split. Our numbers
  show what you can expect on a **new beach**.

---

## What we learned

- **Training on this data matters a lot.** A large ready-made model that can search for anything you
  type ("plastic bottle", "metal can"…), but was never trained on our beaches, scores only **53 %**
  finding and **31 %** naming. That is worse than our $5 chip.
- **Extra public datasets did not help.** We tried TACO (phone photos of street litter) and BeachLitter
  (photos taken standing on a beach). Both made things worse: more false alarms, or confusion between
  materials. Drone beach litter needs drone beach data.
- **Splitting the work helps small chips most.** Letting one model find and another name raised the
  DevKit's material score from 42.5 % to 55.3 %, and to 66.5 % with the laptop's help.
- **We found a bug in the chip maker's math library.** Version 1.6.0 of Espressif's ESP-NN (Nov 2026)
  gave wrong results on both ESP32 and ESP32-S3 in our tests. We use version 1.5, checked layer by
  layer against plain reference math.
- **The hardest materials** are "Other", wood and fabric. Wet fabric looks like plastic film, even to
  people.

---

## What's next

- [ ] Build the two-step design into the ESP32 program, and check it on the emulated chips
- [ ] Build the "card + laptop helper" link (close-ups sent over WiFi)
- [ ] One testing tool to compare every card, design and setting on pictures or videos
- [ ] A "best quality" option above $20: NVIDIA Jetson Orin Nano (~$250) with a large YOLO
- [ ] An estimate for Raspberry Pi 5 + AI accelerator (~$150)
- [ ] Test on a real ESP32 DevKit
- [ ] A new 3D beach scene for the drone simulation (the current one is a working prototype)
- [ ] Showcase on new beach footage

The full list of testable options per card is in [docs/TESTING_OPTIONS.md](docs/TESTING_OPTIONS.md).

---

## What's in this repository

| Folder | Contents |
|---|---|
| `scripts/` | All programs: data preparation, training, chip conversion, testing |
| `scripts/recipes/` | The exact training sequences we ran |
| `runs/` | Final trained models (PyTorch + chip versions) and all result tables |
| `firmware/litter_fomo/` | The ESP32 program (ESP-IDF + TensorFlow Lite Micro) |
| `sim/beach_sim/` | 3D drone simulation prototype (Godot 4.7) |
| `docs/` | Technical guide and the catalogue of test options |

The dataset is **not** included, because its licence does not allow redistribution. Download it
yourself; see [docs/TECHNICAL.md](docs/TECHNICAL.md).

## Dataset and credit

We use **TUN-MED-MAR-UAV-LITTER** (*Tunisian Mediterranean Coastal Marine Litter Dataset: Drone-Based
Real-World Images for Detection, Classification and Segmentation*). It was made by the RIFTSI
Laboratory (ENSIT, University of Tunis) with INSTM: H. Seddik, M. Harrazi, R. S. Chaouachi, R. Ouerghie,
N. Zaaboub, A. Aouadi (2026). Zenodo, doi:10.5281/zenodo.21965497.

Its licence allows non-commercial academic research only. Please cite the authors.
