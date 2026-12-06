"""Download the dataset named in the challenge PDF (GREENATHON 1.0, Coastal-FoundationSeg):
Roboflow Universe, workspace anas-aouadi-28tuc, project tunisian-mediterranean-coastal-marine-litter-trash-dataset-
drone-based-real-world-images, VERSION 1 -> challenge/kaggle/_local/data/raw/{yolo,coco}, where pipeline.py expects it.

NOT the old copies (Zenodo / Kaggle moatazharrazi/tun-med-mar-uav-litter / the TUN-MED-MAR-UAV-LITTER folder /
data/honest / data/official): those come from another Roboflow project (rabie1996/base-kqfkj v4, 3,676 pictures).

Run it in a throw-away environment, because the roboflow package pins old versions of other packages:
  uv run --no-project --python 3.12 --with roboflow python challenge\\kaggle\\download_rf1.py
API key: a free Roboflow account -> Settings -> API Keys. Put it in %USERPROFILE%\\.roboflow_key (one line)
or in the environment variable ROBOFLOW_API_KEY.
"""
import os
from pathlib import Path

from roboflow import Roboflow

HERE = Path(__file__).resolve().parent
RAW = HERE / "_local" / "data" / "raw"
WS = "anas-aouadi-28tuc"
PROJ = "tunisian-mediterranean-coastal-marine-litter-trash-dataset-drone-based-real-world-images"
VERSION = 1

key_file = Path.home() / ".roboflow_key"
key = os.environ.get("ROBOFLOW_API_KEY") or (key_file.read_text().strip() if key_file.exists() else None)
if not key:
    raise SystemExit(f"No Roboflow API key: put it in {key_file} or set ROBOFLOW_API_KEY")

ver = Roboflow(api_key=key).workspace(WS).project(PROJ).version(VERSION)
ver.download("yolov11", location=str(RAW / "yolo"), overwrite=True)   # polygons, used for training
ver.download("coco-segmentation", location=str(RAW / "coco"), overwrite=True)   # official COCO ground truth for test

print("\n=== check: this must be the PDF's dataset (workspace anas-aouadi-28tuc, version 1)")
print((RAW / "yolo" / "data.yaml").read_text())
total = 0
for split in ("train", "valid", "test"):
    n = len(list((RAW / "yolo" / split / "images").glob("*")))
    total += n
    print(f"{split:6s} {n:6d} pictures")
print(f"total  {total:6d} pictures   (the team expects about 9,500)")
