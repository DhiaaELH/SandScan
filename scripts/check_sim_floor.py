"""How 'litter-looking' is the virtual beach floor? False alarms per 100 m2 on the composed floor (no litter on it),
compared with real clean beach. Usage: python scripts/check_sim_floor.py runs/fomo/<run> [split]"""
import json, sys
from pathlib import Path
import cv2, numpy as np, torch
sys.path.insert(0, str(Path(__file__).parent)); import fomo
run = Path(sys.argv[1]); split = sys.argv[2] if len(sys.argv) > 2 else "test"
m, ck = fomo.load(run / "best.pt", "cuda"); thr = ck["thresholds"]["full"]; size = ck["size"]
beach = fomo.ROOT / "data" / "sim_assets" / split / "beach"; info = json.loads((beach / "beach.json").read_text())
tile = int(round(1.4 / info["mpp"])); n_fa, area = 0, 0.0
with torch.no_grad():
    for ch in info["chunks"]:
        img = cv2.cvtColor(cv2.imread(str(beach / ch["file"])), cv2.COLOR_BGR2RGB)
        for y in range(0, img.shape[0] - tile, tile):
            for x in range(0, img.shape[1] - tile, tile):
                t = cv2.resize(img[y:y + tile, x:x + tile], (size, size), interpolation=cv2.INTER_AREA).astype(np.float32)
                n_fa += len(fomo.decode(m(torch.from_numpy(t)[None].permute(0, 3, 1, 2).cuda())[0], thr)); area += 1.96
real = fomo.false_alarms_clean_beach(m, size, "cuda", thr, split)
print(f"virtual floor: {100 * n_fa / area:.1f} false alarms /100 m2   |   real clean beach: {real:.1f}")
