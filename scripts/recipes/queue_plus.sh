#!/bin/bash
# Retrain every model WITH the extra data (TACO stickers + BeachLitter squares). NOT started automatically.
# RESULT (2026-12-04): the extra data did NOT help (runs/plus_comparison.md); kept for reproducibility only.
#   bash scripts/recipes/queue_plus.sh pilot_taco -> ESP32-CAM detector with TACO only (~40 min)
#   bash scripts/recipes/queue_plus.sh pilot   -> only the ESP32-CAM detector (~45 min), to see if the extra data helps
#   bash scripts/recipes/queue_plus.sh all     -> everything (~9 h)
#   bash scripts/recipes/queue_plus.sh chips   -> everything except the two YOLO models (~5 h)
# New models get names ending in _plus; the old ones are untouched (and saved by baseline.py first).
# One GPU job at a time, 2-3 data workers (16 GB RAM).
cd "$(dirname "$0")/../.."
P=.venv/Scripts/python.exe
MODE=${1:-pilot}
while wmic process where "name='python.exe'" get CommandLine 2>/dev/null | grep -qE "train_yolo|train_classifier|fomo.py train|benchmark_boards"; do sleep 30; done
X() { CUDA_VISIBLE_DEVICES="" TF_CPP_MIN_LOG_LEVEL=3 $P scripts/export_tflite.py "$1" > "$(dirname $1)/export.log" 2>&1; }
V4S050=mobilenetv4_conv_small_050.e3000_r224_in1k
V4S=mobilenetv4_conv_small.e2400_r224_in1k
FX="--data honest_plus --extra-litter data/extra/beachlitter_tiles"
TK=runs/cls/teacher_convnext_tiny_160_plus/best.pt

echo "== $(date) safety copy of today's models"; $P scripts/baseline.py save > runs/baseline_save.log 2>&1

if [ "$MODE" = "pilot_taco" ]; then
  echo "== $(date) PILOT 2: FOMO CAM + TACO only (no BeachLitter, old teacher)"
  $P scripts/fomo.py train --backbone $V4S --size 96 --epochs 80 --teacher runs/fomo/teacher_effb3_96/best.pt --data honest_plus --name cam_mnv4s_96_kd_taco > runs/qp_fomo_cam_taco.log 2>&1; X runs/fomo/cam_mnv4s_96_kd_taco/best.pt
  echo "== $(date) DONE"; exit 0
fi
if [ "$MODE" = "pilot" ]; then
  echo "== $(date) PILOT FOMO CAM + extra data (old teacher)"
  $P scripts/fomo.py train --backbone $V4S --size 96 --epochs 80 --teacher runs/fomo/teacher_effb3_96/best.pt $FX --name cam_mnv4s_96_kd_plus > runs/qp_fomo_cam.log 2>&1; X runs/fomo/cam_mnv4s_96_kd_plus/best.pt
else
  echo "== $(date) FOMO teacher";  $P scripts/fomo.py train --backbone efficientnet_b3.ra2_in1k --size 96 --epochs 80 $FX --name teacher_effb3_96_plus > runs/qp_fomo_teacher.log 2>&1
  FT=runs/fomo/teacher_effb3_96_plus/best.pt
  echo "== $(date) FOMO DevKit";   $P scripts/fomo.py train --backbone $V4S050 --size 96 --stem 16 --epochs 80 --teacher $FT $FX --name devkit_mnv4s050_96_stem16_kd_plus > runs/qp_fomo_devkit.log 2>&1; X runs/fomo/devkit_mnv4s050_96_stem16_kd_plus/best.pt
  echo "== $(date) FOMO CAM";      $P scripts/fomo.py train --backbone $V4S --size 96 --epochs 80 --teacher $FT $FX --name cam_mnv4s_96_kd_plus > runs/qp_fomo_cam.log 2>&1; X runs/fomo/cam_mnv4s_96_kd_plus/best.pt
  echo "== $(date) FOMO S3";       $P scripts/fomo.py train --backbone $V4S --size 128 --epochs 80 --teacher $FT $FX --name s3_mnv4s_128_kd_plus > runs/qp_fomo_s3.log 2>&1; X runs/fomo/s3_mnv4s_128_kd_plus/best.pt
  echo "== $(date) CLS teacher";   $P scripts/train_classifier.py --data cls_plus --backbone convnext_tiny.fb_in22k_ft_in1k --size 160 --epochs 30 --lr 5e-4 --batch 64 --name teacher_convnext_tiny_160_plus > runs/qp_cls_teacher.log 2>&1
  echo "== $(date) CLS DevKit slim"; $P scripts/train_classifier.py --data cls_plus --backbone $V4S050 --size 96 --stem 16 --cut 3 --teacher $TK --name devkit_mnv4s050_96_stem16_cut3_kd_plus > runs/qp_cls_devkit_cut3.log 2>&1; X runs/cls/devkit_mnv4s050_96_stem16_cut3_kd_plus/best.pt
  echo "== $(date) CLS S3/Pi";     $P scripts/train_classifier.py --data cls_plus --backbone $V4S --size 96 --teacher $TK --name s3_mnv4s_96_kd_plus > runs/qp_cls_s3.log 2>&1; X runs/cls/s3_mnv4s_96_kd_plus/best.pt
  if [ "$MODE" = "all" ]; then
    echo "== $(date) YOLO Pi Zero"; $P scripts/train_yolo.py --split honest_plus --model yolo26n-seg.pt --imgsz 320 --epochs 100 --copy-paste 0.5 --tag _cp > runs/qp_yolo_pi.log 2>&1
    echo "== $(date) YOLO GPU";     $P scripts/train_yolo.py --split honest_plus --model yolo26s-seg.pt --imgsz 640 --epochs 100 --copy-paste 0.5 --tag _cp > runs/qp_yolo_gpu.log 2>&1
  fi
fi
echo "== $(date) compare old vs new"; $P scripts/compare_plus.py > runs/compare_plus.log 2>&1
echo "== $(date) DONE"
