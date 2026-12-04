#!/bin/bash
# Optimisation queue: one GPU job at a time (16 GB RAM). Each tiny model is exported to int8 + checked.
cd "$(dirname "$0")/../.."
P=.venv/Scripts/python.exe
export CUDA_VISIBLE_DEVICES=0
while wmic process where "name='python.exe'" get CommandLine 2>/dev/null | grep -qE "train_yolo|train_classifier|fomo.py train"; do sleep 30; done
X() { CUDA_VISIBLE_DEVICES="" TF_CPP_MIN_LOG_LEVEL=3 $P scripts/export_tflite.py "$1" > "$(dirname $1)/export.log" 2>&1; }
V4S050=mobilenetv4_conv_small_050.e3000_r224_in1k
V4S=mobilenetv4_conv_small.e2400_r224_in1k
echo "== $(date) FOMO teacher";      $P scripts/fomo.py train --backbone efficientnet_b3.ra2_in1k --size 96 --epochs 80 --name teacher_effb3_96 > runs/q_fomo_teacher.log 2>&1
echo "== $(date) FOMO DevKit";       $P scripts/fomo.py train --backbone $V4S050 --size 96 --stem 16 --epochs 80 --teacher runs/fomo/teacher_effb3_96/best.pt --name devkit_mnv4s050_96_stem16_kd > runs/q_fomo_devkit.log 2>&1; X runs/fomo/devkit_mnv4s050_96_stem16_kd/best.pt
echo "== $(date) FOMO CAM";          $P scripts/fomo.py train --backbone $V4S --size 96 --epochs 80 --teacher runs/fomo/teacher_effb3_96/best.pt --name cam_mnv4s_96_kd > runs/q_fomo_cam.log 2>&1; X runs/fomo/cam_mnv4s_96_kd/best.pt
echo "== $(date) CLS teacher";       $P scripts/train_classifier.py --backbone convnext_tiny.fb_in22k_ft_in1k --size 160 --epochs 30 --lr 5e-4 --batch 64 --name teacher_convnext_tiny_160 > runs/q_cls_teacher.log 2>&1
echo "== $(date) CLS DevKit";        $P scripts/train_classifier.py --backbone $V4S050 --size 96 --stem 16 --teacher runs/cls/teacher_convnext_tiny_160/best.pt --name devkit_mnv4s050_96_stem16_kd > runs/q_cls_devkit.log 2>&1; X runs/cls/devkit_mnv4s050_96_stem16_kd/best.pt
echo "== $(date) CLS CAM/S3/Pi";     $P scripts/train_classifier.py --backbone $V4S --size 96 --teacher runs/cls/teacher_convnext_tiny_160/best.pt --name s3_mnv4s_96_kd > runs/q_cls_s3.log 2>&1; X runs/cls/s3_mnv4s_96_kd/best.pt
echo "== $(date) FOMO S3";           $P scripts/fomo.py train --backbone $V4S --size 128 --epochs 80 --teacher runs/fomo/teacher_effb3_96/best.pt --name s3_mnv4s_128_kd > runs/q_fomo_s3.log 2>&1; X runs/fomo/s3_mnv4s_128_kd/best.pt
echo "== $(date) YOLO Pi Zero";      $P scripts/train_yolo.py --split honest --model yolo26n-seg.pt --imgsz 320 --epochs 100 --copy-paste 0.5 --tag _cp > runs/q_yolo_pi.log 2>&1
echo "== $(date) YOLO GPU tier";     $P scripts/train_yolo.py --split honest --model yolo26s-seg.pt --imgsz 640 --epochs 100 --copy-paste 0.5 --tag _cp > runs/q_yolo_gpu.log 2>&1
echo "== $(date) DONE"
