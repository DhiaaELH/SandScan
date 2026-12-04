#!/bin/bash
# 1-epoch checks that every trainer accepts the extra data (results thrown away afterwards)
cd "$(dirname "$0")/../.."
P=.venv/Scripts/python.exe
until grep -q "DONE" runs/after_queue.log; do sleep 30; done
while wmic process where "name='python.exe'" get CommandLine 2>/dev/null | grep -qE "train_classifier|export_tflite|benchmark_boards|train_yolo|fomo.py"; do sleep 15; done
echo "== $(date) FOMO"; $P scripts/fomo.py train --backbone mobilenetv4_conv_small_050.e3000_r224_in1k --size 96 --stem 16 --epochs 1 --data honest_plus --extra-litter data/extra/beachlitter_tiles --name _smoke_plus 2>&1 | grep -E "samples|ep |test_full|Error|error" | head; ls runs/fomo/_smoke_plus
echo "== $(date) CLS"; $P scripts/train_classifier.py --data cls_plus --backbone mobilenetv4_conv_small_050.e3000_r224_in1k --size 96 --stem 16 --cut 3 --epochs 1 --name _smoke_plus 2>&1 | grep -E "classes|ep |TEST|Error|error" | cut -c1-200
echo "== $(date) YOLO"; $P scripts/train_yolo.py --split honest_plus --model yolo26n-seg.pt --imgsz 320 --epochs 1 --tag _smoke 2>&1 | tr '\r' '\n' | grep -E "train: Scanning|TEST|Error|error" | tail -4
rm -rf runs/fomo/_smoke_plus runs/cls/_smoke_plus runs/yolo/honest_plus_yolo26n-seg_320_smoke runs/yolo/honest_plus_yolo26n-seg_320_smoke_test
echo "== $(date) SMOKE DONE"
