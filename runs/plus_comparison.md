# Extra data: old vs new on the same honest test pictures

'Keep new' only when the main score rises by at least 0.5 points.
Old models are never deleted; see scripts/baseline.py to restore them.

| Model | Board | Score | Old | New | Change | Keep |
|---|---|---|---|---|---|---|
| fomo devkit_mnv4s050_96_stem16_kd | ESP32 DevKit | class F1 | 42.5 | not trained | | old |
| fomo cam_mnv4s_96_kd | ESP32-CAM | class F1 | 53.7 | 52.1 | -1.5 | old |
| | | litter F1 | 75.3 | 77.5 | +2.2 | |
| fomo s3_mnv4s_128_kd | ESP32-S3 / Pi | class F1 | 58.4 | not trained | | old |
| fomo teacher_effb3_96 | teacher (PC) | class F1 | 61.2 | not trained | | old |
| cls devkit_mnv4s050_96_stem16_cut3_kd | ESP32 DevKit + CAM | macro-F1 | 70.3 | not trained | | old |
| cls s3_mnv4s_96_kd | ESP32-S3 / Pi | macro-F1 | 75.7 | not trained | | old |
| cls teacher_convnext_tiny_160 | teacher (PC) | macro-F1 | 84.8 | not trained | | old |
| yolo honest_yolo26n-seg_320_cp | Pi Zero 2 W | box mAP50 | 69.4 | not trained | | old |
| yolo honest_yolo26s-seg_640_cp | laptop GPU | box mAP50 | 72.1 | not trained | | old |

## Per material (F1 %, old→new)

- fomo cam_mnv4s_96_kd (int8): Cardboard 33→36, Fabrics 25→30, Glass 94→88, Metal 33→43, Other 21→29, Plastic 64→59, Wood 60→69
