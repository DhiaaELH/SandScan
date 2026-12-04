# Runs after scripts/recipes/queue_optimize.sh has finished (never two GPU jobs at once: 16 GB RAM).
cd "$(dirname "$0")/../.."
P=.venv/Scripts/python.exe
until grep -q "DONE" runs/queue_optimize.log; do sleep 60; done
while wmic process where "name='python.exe'" get CommandLine 2>/dev/null | grep -qE "train_yolo|train_classifier|fomo.py train"; do sleep 30; done
echo "== $(date) CLS DevKit slim (cut after stage 3)"
$P scripts/train_classifier.py --backbone mobilenetv4_conv_small_050.e3000_r224_in1k --size 96 --stem 16 --cut 3 \
   --teacher runs/cls/teacher_convnext_tiny_160/best.pt --name devkit_mnv4s050_96_stem16_cut3_kd > runs/q_cls_devkit_cut3.log 2>&1
CUDA_VISIBLE_DEVICES="" TF_CPP_MIN_LOG_LEVEL=3 $P scripts/export_tflite.py runs/cls/devkit_mnv4s050_96_stem16_cut3_kd/best.pt > runs/cls/devkit_mnv4s050_96_stem16_cut3_kd/export.log 2>&1
echo "== $(date) benchmark all boards"
$P scripts/benchmark_boards.py --qemu > runs/benchmark_all.log 2>&1
echo "== $(date) DONE"
