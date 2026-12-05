# 3D simulation: brief for the new scenery

Start here if you work on the 3D drone simulation. Read this page first, then
[TECHNICAL.md section 9](TECHNICAL.md#9-3d-simulation-prototype-the-scenery-will-be-redone), then
`sim/beach_sim/main.gd`.

## The goal

Make the beach look **realistic** (sea, sky, dunes, rocks, lighting) while the AI part keeps working
exactly as it does now. The sim must run smoothly on our **weakest laptop** (8 GB RAM, GTX 1050 with 3 GB),
**at the same time** as the AI helper.

## How the sim works today (prototype)

```
Godot (sim/beach_sim/main.gd)                         AI helper (scripts/brain_server.py, port 5555)
 drone + chase camera (what we watch)
 AI camera: square, looks straight down, 768 px  --->  cuts the picture into ~1.4 m tiles,
                                                       runs the chosen card's model
 draws outlines/circles, scores found / missed   <---  detections: class, x, y, outline (YOLO only)
```

- **Start everything:** `live_cards.ps1` (starts the AI helper with all cards, then opens Godot).
- **Keys:** 1–7 pick a card, O picks the next option of that card, WASD / R F / Q E fly, P autopilot,
  M show the real litter, N new litter, Tab big camera view, G graphics quality (laptop / desktop),
  C camera (survey view / scenic view).
- **Scenery (first version):** `sim/beach_sim/scenery.gd` builds everything around the survey area:
  - the sky photo and sun, the sea with surf, and waves that run up the sand;
  - a beach that blends into the photos with no seam;
  - dunes with grass, cliffs, green mountains, rocks, driftwood, a sand fence and seagulls;
  - the FPS / memory readout and the quality switch.

  Its assets and their licences are listed in `sim/beach_sim/assets/CREDITS.md`. The
  quality is picked from the graphics card, or set with `-- --quality laptop|desktop`.
- **Demo mode (screenshots):** `godot --path sim/beach_sim -- --demo --seconds 30 --brain 2`; the
  pictures land in `runs/sim/shots`.

## Rules: what must NOT change

These keep the AI scores honest and let the retrained models drop in later without touching the sim.

1. **The ground the AI camera sees is made of real photos.** Inside the survey area, the sand tiles
   (`data/sim_assets/test/beach/`) and the litter cut-outs (`cutouts/` + `manifest.json`) must stay
   **unshaded, true-colour photos**. The models were trained on real drone photos. Fake lighting,
   shadows, fog, colour grading or 3D sand on top of them changes what the AI sees, and the scores
   become meaningless.
   - Make things pretty **around** the survey area (sea, dunes, rocks, vegetation, sky), and for the
     chase camera.
   - Give the AI camera (`ai_cam`) **its own `Environment`**: linear tone mapping, no glow, no fog, no
     SSAO, no colour adjustments. The chase camera can use a cinematic one.
   - Decorations that should never appear in the AI picture go on `HUMAN_ONLY_LAYER` (the AI camera
     does not render that layer).
2. **AI camera geometry:** square picture, `CAM_FOV` 45°, pointing straight down, `AI_RES` 768 px, and
   the `footprint_m` sent with each picture. The helper uses the footprint to cut the picture at the
   training scale.
3. **The connection protocol** (`[u32 length][JSON header][raw RGB]` → `[u32 length][JSON reply]`, see
   the `brain_server.py` docstring) and the `hello` reply. Read the card names, options and info text
   from the reply; **never hard-code card names, option IDs or scores** in the scene.
4. **Scoring** (`_score`, voting, `MATCH_RADIUS`) and the litter placement (`_scatter_litter`,
   `beach_seed`): every option must start on the same beach, so the comparison stays fair.
5. **Read the asset folder, don't hard-code its contents.** After the retraining (see below),
   `data/sim_assets/test/` is rebuilt from different test pictures: same folder, same file format,
   different files and counts.
6. **Don't edit** `scripts/` (models, helper, test tool) or `runs/` (models and results). Those are
   being replaced by the retrained models.

**Tip to avoid merge conflicts:** put the new scenery in its own scene/script (for example
`sim/beach_sim/scenery.tscn` + `scenery.gd`) and load it from `main.gd`. Leave the AI camera, link,
scoring and HUD code where they are. Work on a git branch and merge often.

## Laptop budget (GTX 1050 3 GB, 8 GB RAM)

The AI helper with all cards uses about **2 GB of RAM**, and Windows about 3 GB. That leaves about
**1–1.5 GB for the scene** in RAM and in graphics memory. Target **30 fps or more**.

| Use | Avoid |
|---|---|
| A 360° sky photo (HDRI) for light and sky, plus one sun | SDFGI, VoxelGI, volumetric fog |
| 1K–2K textures, a few reused rock and dune models with LODs | 4K/8K textures, thousands of unique meshes |
| Cheap animated water shader (waves done in the shader) | Water done as a GPU physics simulation (test first on the laptop if you want one) |
| Normal shadows, at most 2 cascades | Very long shadow distances, many shadow-casting lights |
| FSR upscaling (render scale ~0.75) | Native 1080p with heavy post-processing |

- Add an **FPS / memory readout** and a **"laptop / desktop" quality switch** to the HUD.
- **Test on the GTX 1050 laptop** as soon as something heavy is added.

**Free asset sources** (check each licence, and credit authors where needed):
- **Poly Haven** (CC0): beach HDRIs, sand, rocks.
- **ambientCG** (CC0): textures.
- **Godot Asset Library:** water shaders, for example "Boujie Water Shader".

## The models behind the cards will change (nothing to do in the sim)

The jury asked for results on the dataset's **original split**, so every model is being retrained on it.
Our own "honest" split will only get a short mention.
- **What stays the same:** the cards and option IDs (D1–D3, C1–C4, S1–S5, P1, P2, L1, J1), the
  connection protocol and the asset folder format.
- **What changes:** only the model files and the scores in the info text, plus the beach pictures
  (rebuilt from the original test pictures).

## Before you merge: checklist

- [ ] `live_cards.ps1` starts, the top-left says the AI is connected, and keys 1–7 + O switch cards.
- [ ] `.venv\Scripts\python.exe scripts\check_sim_link.py` (with the helper running) prints `OK`.
- [ ] In the AI camera view (top right), the sand and litter look like the real photos (no tint, no
      shadows, no fog).
- [ ] Found / missed / false-alarm counts still update while flying; the minimap still works.
- [ ] 30 fps or more on the GTX 1050 laptop with the AI helper running. Note RAM use in Task Manager.
- [ ] Demo mode still saves screenshots.
