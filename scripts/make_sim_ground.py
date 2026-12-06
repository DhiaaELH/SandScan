"""
Compose a seamless virtual beach floor for the 3D simulation from real litter-free ground patches.

- patches are grouped by look (k-means on average colour: light sand, dark sand, rock, posidonia...)
- a smooth random "zone map" decides which group covers which part of the beach
- patches overlap by 25 % and are feathered into each other (no hard seams the AI could mistake for litter)
- colours are evened out inside each zone; the strip near the sea is darkened (wet sand)

Output: data/sim_assets/<split>/beach/chunk_<row>_<col>.jpg + beach.json (sizes in metres)
Usage:  python scripts/make_sim_ground.py [test] [--width 30 --depth 20]
"""
import argparse
import json
from pathlib import Path

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("split", nargs="?", default="test")
    ap.add_argument("--width", type=float, default=30.0, help="beach width (m), along the shore")
    ap.add_argument("--depth", type=float, default=20.0, help="beach depth (m), from the sea inland")
    ap.add_argument("--mpp", type=float, default=0.0044, help="metres per pixel of the floor texture")
    ap.add_argument("--zones", type=int, default=4)
    ap.add_argument("--chunks", type=int, default=2, help="split into chunks x chunks textures")
    ap.add_argument("--overlap", type=float, default=0.25, help="how much neighbouring patches overlap (0..0.5)")
    ap.add_argument("--assets", default=None, help="assets folder in data/ (default sim_assets; jury beach: sim_assets_jury)")
    ap.add_argument("--harmonize", type=float, default=0.7, help="0 = keep patch colours, 1 = force zone colour")
    args = ap.parse_args()
    rng = np.random.default_rng(0)
    base = ROOT / "data" / (args.assets or "sim_assets") / args.split
    src_mpp = json.loads((base / "manifest.json").read_text(encoding="utf-8"))["metres_per_px"]

    # 1) load patches at the floor resolution
    patches = []
    for f in sorted((base / "ground").glob("*.jpg")):
        im = cv2.imread(str(f))
        s = int(round(im.shape[0] * src_mpp / args.mpp))
        patches.append(cv2.resize(im, (s, s), interpolation=cv2.INTER_AREA))
    P = patches[0].shape[0]
    labs = np.array([cv2.cvtColor(p, cv2.COLOR_BGR2LAB).reshape(-1, 3).mean(0) for p in patches], np.float32)

    # 2) group by look
    _, lab_id, centers = cv2.kmeans(labs, args.zones, None,
                                    (cv2.TERM_CRITERIA_EPS + cv2.TERM_CRITERIA_MAX_ITER, 50, 0.5), 5,
                                    cv2.KMEANS_PP_CENTERS)
    lab_id = lab_id.ravel()
    groups = [np.nonzero(lab_id == z)[0] for z in range(args.zones)]
    sizes = [len(g) for g in groups]
    print("patch groups:", sizes, "| average colours (Lab):", centers.round(0).tolist())

    # 3) zone map: smooth random field per group, bigger groups get more space
    W, H = int(args.width / args.mpp), int(args.depth / args.mpp)
    step = int(P * (1 - args.overlap))
    nx, ny = W // step + 2, H // step + 2
    fields = []
    for z in range(args.zones):
        small = rng.random((max(2, ny // 6), max(2, nx // 6))).astype(np.float32)
        fields.append(cv2.resize(small, (nx, ny), interpolation=cv2.INTER_CUBIC) + 0.15 * np.log(sizes[z] + 1))
    zone_of_cell = np.argmax(np.stack(fields), 0)

    # 4) feathered placement with colour harmonisation
    ramp = np.minimum(np.arange(P) + 1, P - np.arange(P)).astype(np.float32)
    ramp = np.clip(ramp / max(P - step, 1), 0, 1)
    feather = np.outer(ramp, ramp)[..., None]
    acc = np.zeros((H + P, W + P, 3), np.float32)
    wsum = np.zeros((H + P, W + P, 1), np.float32)
    for gy in range(ny):
        for gx in range(nx):
            z = zone_of_cell[gy, gx]
            p = patches[rng.choice(groups[z])]
            p = np.rot90(p, rng.integers(4))
            if rng.random() < 0.5:
                p = p[:, ::-1]
            lab = cv2.cvtColor(np.ascontiguousarray(p), cv2.COLOR_BGR2LAB).astype(np.float32)
            lab += args.harmonize * (centers[z] - lab.reshape(-1, 3).mean(0))  # pull towards the zone colour
            p = cv2.cvtColor(np.clip(lab, 0, 255).astype(np.uint8), cv2.COLOR_LAB2BGR).astype(np.float32)
            y0, x0 = gy * step, gx * step
            if y0 + P > acc.shape[0] or x0 + P > acc.shape[1]:
                continue
            acc[y0:y0 + P, x0:x0 + P] += p * feather
            wsum[y0:y0 + P, x0:x0 + P] += feather
    floor = (acc / np.maximum(wsum, 1e-3))[P // 2:P // 2 + H, P // 2:P // 2 + W]
    del acc, wsum

    # 5) wet sand near the sea (row 0 = sea side)
    wet = np.clip(1 - np.arange(H) / (0.12 * H), 0, 1)[:, None, None]
    floor = floor * (1 - 0.35 * wet)
    floor = np.clip(floor, 0, 255).astype(np.uint8)

    out = base / "beach"
    out.mkdir(parents=True, exist_ok=True)
    k = args.chunks
    chunks = []
    for r in range(k):
        for c in range(k):
            y0, y1, x0, x1 = H * r // k, H * (r + 1) // k, W * c // k, W * (c + 1) // k
            name = f"chunk_{r}_{c}.jpg"
            cv2.imwrite(str(out / name), floor[y0:y1, x0:x1], [cv2.IMWRITE_JPEG_QUALITY, 92])
            chunks.append(dict(file=name, x_m=x0 * args.mpp, z_m=y0 * args.mpp,
                               w_m=(x1 - x0) * args.mpp, d_m=(y1 - y0) * args.mpp))
    cv2.imwrite(str(out / "preview.jpg"), cv2.resize(floor, (W // 8, H // 8), interpolation=cv2.INTER_AREA))
    (out / "beach.json").write_text(json.dumps(dict(width_m=args.width, depth_m=args.depth, mpp=args.mpp,
                                                    chunks=chunks), indent=1), encoding="utf-8")
    print(f"beach floor {W}x{H} px ({args.width} x {args.depth} m) -> {out}")


if __name__ == "__main__":
    main()
