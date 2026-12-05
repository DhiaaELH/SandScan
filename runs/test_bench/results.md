| Option | What | Finds | Names | False alarms /100 m² | Time per picture (card) | Memory | Settings |
|---|---|---|---|---|---|---|---|
| D1 | DevKit alone | 72.3 | 40.6 | 28.5 | ~373 ms | 94.6 KB fast | math=chip |
| D2 | DevKit two-step on chip | 74.0 | 55.3 | 12.9 | ~825 ms (1.3 close-ups) | 95.4 KB fast | math=chip |
| D3 | DevKit finds -> laptop names | 75.5 | 66.8 | 9.7 | ~476 ms (1.3 close-ups) | 94.6 KB fast | math=chip |
| C2 | ESP32-CAM bigger detector (slow memory) | 75.0 | 54.5 | 16.8 | ~3897 ms | 182.5 KB PSRAM | math=chip |
| S1 | ESP32-S3 medium detector | 75.0 | 54.5 | 16.8 | ~184 ms | 182.6 KB fast | math=chip |
| S2 | ESP32-S3 large detector (slow memory) | 77.5 | 58.6 | 17.5 | ~979 ms | 296.6 KB PSRAM | math=chip |
| S3 | ESP32-S3 two-step on chip | 72.7 | 56.5 | 9.1 | ~238 ms (1.1 close-ups) | 182.6 KB fast | math=chip |
| S4 | ESP32-S3 two-step, bigger classifier | 75.9 | 60.2 | 12.9 | ~1120 ms (1.2 close-ups) | 257.8 KB PSRAM | math=chip |
| S5 | ESP32-S3 finds -> laptop names | 76.2 | 66.5 | 11.6 | ~279 ms (1.2 close-ups) | 182.6 KB fast | math=chip |
| P1 | Pi Zero YOLO nano (outlines) | 83.8 | 75.2 | 8.4 | ~216 ms | - | math=chip |
| P2 | Pi Zero large grid detector | 77.5 | 58.6 | 17.5 | ~12 ms | - | math=chip |
| L1 | Laptop YOLO small (outlines) | 85.8 | 78.0 | 3.9 | ~6 ms | - | math=chip |
| J1 | Jetson tier YOLO medium (outlines) | 86.9 | 78.3 | 2.6 | Jetson: see README | - | math=chip |
| C1 | ESP32-CAM small detector | 72.3 | 40.6 | 28.5 | ~373 ms | 94.6 KB fast | math=chip |
| C3 | ESP32-CAM two-step on chip | 74.0 | 55.3 | 12.9 | ~825 ms (1.3 close-ups) | 95.4 KB fast | math=chip |
| C4 | ESP32-CAM finds -> laptop names | 75.5 | 66.8 | 9.7 | ~476 ms (1.3 close-ups) | 94.6 KB fast | math=chip |
| H1 | YOLO11 nano, honest split | 85.3 | 75.6 | 3.9 | ~3 ms | - | math=chip |
| O1 | YOLO11 nano, original split (leakage) | 86.1 | 81.7 | 3.2 | - | - | math=chip, test=official split |
