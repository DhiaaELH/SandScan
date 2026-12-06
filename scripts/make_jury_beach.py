"""
A second simulation beach for the GREENATHON final model, made only of pictures it never saw.

The jury's dataset (Roboflow anas-aouadi-28tuc v1) has the same photos as our old copy, split differently:
323 of the 368 pictures the default sim beach is made from are in the jury's TRAIN split, so the final
challenge model would look better there than it is. This beach uses the jury's test pictures that have no
rotated / flipped / noisy copy in train or valid ("test_clean").

No download and no dataset pictures in git: challenge/results/jury_beach_pictures.json lists where those
pictures are in the Zenodo copy every PC already has (TUN-MED-MAR-UAV-LITTER/base augmentee/base2, matched by
picture content: 493 of the 587 test_clean pictures are in it; the other 94 are augmented copies it lacks).

  python scripts/make_jury_beach.py
  -> data/jury/test/{images,labels} (copies)  ->  data/sim_assets_jury/test (stickers, ground, beach floor)
Then: powershell -ExecutionPolicy Bypass -File live_cards.ps1 -Beach jury
"""
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIST = ROOT / "challenge" / "results" / "jury_beach_pictures.json"


def main():
    base = next((ROOT / "TUN-MED-MAR-UAV-LITTER").glob("base augment*"), None)
    if base is None or not (base / "base2" / "test" / "images").exists():
        sys.exit("Not found: TUN-MED-MAR-UAV-LITTER\\base augmentee\\base2 (extract the whole TUN-MED-MAR-UAV-LITTER"
                 " archive into the repo folder, both the 'base augmentee' and 'base non augmentee' folders)")
    base2 = base / "base2"
    pics = json.loads(LIST.read_text())["pictures"]
    dst = ROOT / "data" / "jury" / "test"
    if dst.exists():
        shutil.rmtree(dst)
    for d in ("images", "labels"):
        (dst / d).mkdir(parents=True)
    n = 0
    for rel in pics:
        split, name = rel.split("/", 1)
        img = base2 / split / "images" / name
        lab = base2 / split / "labels" / (Path(name).stem + ".txt")
        if not img.exists():
            continue
        # the same file name can exist in two base2 folders: keep the folder in the name
        for s, t in ((img, dst / "images" / f"{split}_{name}"), (lab, dst / "labels" / f"{split}_{lab.name}")):
            if s.exists() and not t.exists():
                try:
                    os.link(s, t)
                except OSError:
                    shutil.copy2(s, t)
        n += 1
    print(f"{n} of {len(pics)} never-seen jury test pictures -> {dst}")
    if n == 0:
        sys.exit("none of the listed pictures were found")
    out = ROOT / "data" / "sim_assets_jury"
    if out.exists():
        shutil.rmtree(out)
    py = sys.executable
    subprocess.run([py, str(ROOT / "scripts" / "make_sim_assets.py"), "test", "jury"], check=True)
    subprocess.run([py, str(ROOT / "scripts" / "make_sim_ground.py"), "test", "--assets", "sim_assets_jury"], check=True)


if __name__ == "__main__":
    main()
