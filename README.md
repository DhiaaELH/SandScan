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

### Each card working alone

| Card | Price | How it works | Finds litter | Names material | False alarms | Outlines | Time per picture* |
|---|---|---|---|---|---|---|---|
| **ESP32 DevKit V1** | $4–6 | two-step: tiny detector finds, tiny classifier names | 74.0 % | 55.3 % | 13 | no | ~0.8 s |
| **ESP32-CAM** | $6–10 | same two-step as the DevKit | 74.0 % | 55.3 % | 13 | no | ~0.8 s |
| **ESP32-S3 camera board** | $10–15 | two-step with a bigger detector | 72.7 % | 56.5 % | **9** | no | ~0.24 s |
| **Raspberry Pi Zero 2 W** | $15 | YOLO nano | **83.8 %** | **75.2 %** | **8** | **yes** | ~0.2 s |
| Laptop with graphics card (after the flight) | – | YOLO small | 85.8 % | 78.0 % | 4 | yes | 6 ms |

### The cheap cards with a laptop helper

The card finds the litter and sends only small close-ups (about 60 KB per picture) over WiFi. The
laptop names each one with a large classifier, or throws it away if it is just sand.

| Card | Finds litter | Names material | False alarms |
|---|---|---|---|
| ESP32 DevKit / ESP32-CAM + laptop | 75.5 % | **66.8 %** | **10** |
| ESP32-S3 + laptop | 76.2 % | 66.5 % | 12 |

### Above $20 (estimates, see [upper_tiers.md](runs/benchmark/upper_tiers.md))

| Card | Price | Model | Finds litter | Names material | Time per picture |
|---|---|---|---|---|---|
| Raspberry Pi 5 + AI HAT+ | ~$150 | the laptop's YOLO small | 85.8 % | 78.0 % | ~15–30 ms (estimate) |
| NVIDIA Jetson Orin Nano Super | ~$250 | YOLO medium (trained on our data) | **86.9 %** | **78.3 %** | ~12–18 ms (estimate) |

The Jetson's YOLO medium also has the fewest false alarms (**2.6** per 100 m², laptop: 3.9). But it is
only slightly better than YOLO small, so a bigger model alone no longer helps much: the limit is now
the amount of training data.

\* A picture covers about 1.4 m × 1.4 m of beach.
- **Speeds:** estimates from the chip makers' published figures.
- **Memory:** measured on emulated chips; every model fits its card.
- **ESP32 scores:** computed with exactly the chip's own int8 maths. The two-step and helper programs
  were run on the emulated chips and give the same answers as the PC.
- **All options and settings:** every one of them can be tested with
  [`scripts/test_bench.py`](docs/TESTING_OPTIONS.md).

---

## How it works (simple version)

1. **The picture is cut into squares** of about 1.4 m × 1.4 m of beach, the scale the AI was trained on.
2. **On the ESP32 chips**, a tiny "grid" detector splits each square into a 12 × 12 grid. For every cell it
   says "sand" or a material. Neighbouring litter cells become one detected object. It is small enough
   to fit in **95 KB of memory**.
3. **Two-step on the ESP32s:** for each spot found, a second tiny model looks at a close-up and names the
   material, or says "just sand" and drops it. The two models take turns in the same 98 KB of memory.
   With the **laptop helper**, the close-ups go to the laptop instead.
4. **On the Pi Zero and the laptop**, a YOLO model draws the exact outline of each object and names it.
5. Each card gets the biggest model it can run, because the cards have very different memory (from
   116 KB to 512 MB).
6. **The chip models are compressed to 8-bit numbers (int8)**, the format the chips compute in. All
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
  With our lenient F1 score, finding litter barely changes (86.1 vs 85.3), but naming the material
  drops from 81.7 to 75.6, and for rare materials by up to 29 points (cardboard 88 → 59, metal 86 → 59):
  the model had memorised those exact pieces. Both versions can be flown in the 3D sim (card 7).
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
  DevKit's material score from 40.6 % to 55.3 %, and to 66.8 % with the laptop's help. False alarms fell
  from 29 to 10 per 100 m².
- **We found a bug in the chip maker's math library.** Version 1.6.0 of Espressif's ESP-NN (Nov 2026)
  gave wrong results on both ESP32 and ESP32-S3 in our tests. We use version 1.5, checked layer by
  layer against plain reference math.
- **The hardest materials** are "Other", wood and fabric. Wet fabric looks like plastic film, even to
  people.

---

## What's next

- [x] Two-step design built into the ESP32 program and checked on the emulated chips
- [x] "Card + laptop helper" built: the chip finds, then sends positions or close-ups to the laptop
- [x] One testing tool to compare every card, design and setting on pictures or videos
- [x] A "best quality" option above $20: Jetson Orin Nano (~$250) with a YOLO medium model
- [x] An estimate for Raspberry Pi 5 + AI accelerator (~$150)
- [ ] Send the helper's close-ups over WiFi (today: over the serial cable)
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

**Run the tests on any Windows PC in ~20 minutes (no graphics card needed):** download the dataset,
extract it into this folder, then run `scripts\setup_laptop.ps1`. Details in
[docs/TECHNICAL.md](docs/TECHNICAL.md) (section 2).

## Dataset and credit

We use **TUN-MED-MAR-UAV-LITTER** (*Tunisian Mediterranean Coastal Marine Litter Dataset: Drone-Based
Real-World Images for Detection, Classification and Segmentation*). It was made by the RIFTSI
Laboratory (ENSIT, University of Tunis) with INSTM: H. Seddik, M. Harrazi, R. S. Chaouachi, R. Ouerghie,
N. Zaaboub, A. Aouadi (2026). Zenodo, doi:10.5281/zenodo.21965497.

Its licence allows non-commercial academic research only. Please cite the authors.
