# Results per board (honest test split)

Accuracy = measured (int8 = what the chip computes). Memory = measured in Espressif QEMU. Speed/energy = ESTIMATED from published calibrations (see benchmark_boards.py).

## Detection (FOMO, find + classify litter)

| Board | Model | Litter F1 | Material F1 | Count error/img | False alarms /100 m² clean beach | Memory (emulated chip) | Time/tile | Beach m²/s | Energy mJ/m² |
|---|---|---|---|---|---|---|---|---|---|
| ESP32 DevKit V1 | devkit_mnv4s050_96_stem16_kd | 72.6% | 42.5% | 0.68 | 29.1 | 94.6 KB  | ~373 ms | 5.3 | 47.6 |
| ESP32-CAM | devkit_mnv4s050_96_stem16_kd | 72.6% | 42.5% | 0.68 | 29.1 | 94.6 KB  | ~373 ms | 5.3 | 66.6 |
| ESP32-S3 cam board | devkit_mnv4s050_96_stem16_kd | 72.6% | 42.5% | 0.68 | 29.1 | 94.7 KB  | ~53 ms | 37.2 | 8.1 |
| Raspberry Pi Zero 2 W | devkit_mnv4s050_96_stem16_kd | 72.6% | 42.5% | 0.68 | 29.1 | - | ~6 ms | 317.7 | 6.3 |
| ESP32-CAM | cam_mnv4s_96_kd | 75.3% | 53.7% | 0.6 | 20.0 | 182.5 KB (PSRAM) | ~2598-5197 ms (PSRAM) | 0.5 | 696.0 |
| ESP32-S3 cam board | cam_mnv4s_96_kd | 75.3% | 53.7% | 0.6 | 20.0 | 182.6 KB  | ~184 ms | 10.7 | 28.1 |
| Raspberry Pi Zero 2 W | cam_mnv4s_96_kd | 75.3% | 53.7% | 0.6 | 20.0 | - | ~9 ms | 216.1 | 9.3 |
| ESP32-S3 cam board | s3_mnv4s_128_kd | 78.3% | 58.4% | 0.6 | 16.2 | 296.6 KB (PSRAM) | ~653-1306 ms (PSRAM) | 2.0 | 149.9 |
| Raspberry Pi Zero 2 W | s3_mnv4s_128_kd | 78.3% | 58.4% | 0.6 | 16.2 | - | ~12 ms | 160.2 | 12.5 |

## Classification (one cropped object -> material or background)

| Board | Model | Accuracy | Macro-F1 | Memory (emulated chip) | Time/crop | Energy mJ/crop |
|---|---|---|---|---|---|---|
| ESP32 DevKit V1 | devkit_mnv4s050_96_stem16_cut3_kd | 79.7% | 70.3% | 95.4 KB  | ~353 ms | 88.31 |
| ESP32-CAM | devkit_mnv4s050_96_stem16_cut3_kd | 79.7% | 70.3% | 95.4 KB  | ~353 ms | 123.64 |
| ESP32-S3 cam board | devkit_mnv4s050_96_stem16_cut3_kd | 79.7% | 70.3% | 95.5 KB  | ~50 ms | 14.98 |
| Raspberry Pi Zero 2 W | devkit_mnv4s050_96_stem16_cut3_kd | 79.7% | 70.3% | - | ~6 ms | 12.21 |
| ESP32-CAM | devkit_mnv4s050_96_stem16_kd | 77.7% | 60.4% | 138.5 KB (PSRAM) | ~1047-2095 ms (PSRAM) | 549.88 |
| ESP32-S3 cam board | devkit_mnv4s050_96_stem16_kd | 77.7% | 60.4% | 138.7 KB  | ~74 ms | 22.21 |
| Raspberry Pi Zero 2 W | devkit_mnv4s050_96_stem16_kd | 77.7% | 60.4% | - | ~7 ms | 13.28 |
| ESP32-S3 cam board | s3_mnv4s_96_kd | 83.8% | 75.7% | 257.8 KB (PSRAM) | ~525-1051 ms (PSRAM) | 236.45 |
| Raspberry Pi Zero 2 W | s3_mnv4s_96_kd | 83.8% | 75.7% | - | ~11 ms | 21.65 |

## YOLO (boxes + outlines)

| Board | Model | Box mAP50 | Mask mAP50 | Time/image | Beach m²/s | Energy mJ/m² |
|---|---|---|---|---|---|---|
| Raspberry Pi Zero 2 W | honest_yolo26n-seg_320 | 67.2% | 65.2% | ~215 ms | 9.1 | 219.9 |
| Raspberry Pi Zero 2 W | honest_yolo26n-seg_320_cp | 69.4% | 67.3% | ~215 ms | 9.1 | 219.9 |
| RTX 5060 (PC GPU) | honest_yolo11n-seg_640 | 68.2% | 66.7% | 3.2 ms (measured) | - | - |
| RTX 5060 (PC GPU) | honest_yolo26s-seg_640_cp | 72.1% | 70.3% | 5.9 ms (measured) | - | - |
