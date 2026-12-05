# Cards above $20: estimates

These cards were **not emulated**:
- **Accuracy:** the same as the model's measured score on our honest test pictures, because these cards run
  the same model. The chip's own 8-bit conversion may cost a little; see the notes.
- **Speed:** estimated from the manufacturers' and Ultralytics' published benchmarks, scaled by the number
  of operations of our models. Treat speeds as ±50 %.

Operation counts of our models: YOLO26 nano-seg at 320 px = 2.6 GFLOPs, YOLO26 small-seg at 640 px = 37.3 GFLOPs.

| Card | Approx. price | Best model for it | Finds / names (measured, our test) | Estimated time per picture | Notes |
|---|---|---|---|---|---|
| **NVIDIA Jetson Orin Nano Super** (J1) | ~$250 | YOLO26 medium-seg, 640 px, trained on our data | 86.9 / 78.3 (false alarms 2.6 per 100 m²; strict box mAP50 76.6 %) | ~12–18 ms (55–80 pictures/s) | Published: YOLO26n 4.57 ms with TensorRT FP16 at 640 px, and every size from n to l under 18 ms. Real-time with outlines. |
| **Raspberry Pi 5 + AI HAT+ (Hailo-8L, 13 TOPS)** (J2) | ~$150 | our laptop model, YOLO26 small-seg (L1) | 85.8 / 78.0 | ~15–30 ms, plus outline decoding on the Pi CPU | Published (third party): YOLOv8s at 60–80 pictures/s on the Hailo-8L. Segmentation is supported, and its outlines are decoded on the Pi. **Not checked:** whether the Hailo compiler already supports YOLO26 (it supports YOLOv8/YOLO11). Hailo's 8-bit conversion usually costs a few points. |
| Raspberry Pi 5 alone (CPU) | ~$80 | our Pi Zero model, YOLO26 nano-seg 320 (P1) | 83.8 / 75.2 | ~20–40 ms | Published: YOLO26n at 640 px takes 67 ms with NCNN on the Pi 5 CPU, and our model has ~4× fewer operations. About 5–10× faster than the Pi Zero 2 W, same accuracy. |

**Bottom line:**
- **Pi 5 alone (~$80):** gives the Pi Zero's accuracy (the best under $20) at 5–10× the speed.
- **Pi 5 + AI HAT+ (~$150):** should run the laptop-grade model on the drone, the best accuracy we
  measured.
- **Jetson (~$250):** runs an even bigger model in real time. Its accuracy is added when the training ends.

Sources:
- Ultralytics, "YOLO26 / YOLO11 on NVIDIA Jetson Orin Nano Super": https://www.ultralytics.com/blog/ultralytics-yolo11-on-nvidia-jetson-orin-nano-super-fast-and-efficient
- Ultralytics Raspberry Pi guide (YOLO26n NCNN on Pi 5): https://docs.ultralytics.com/guides/raspberry-pi
- Ultralytics Hailo export: https://docs.ultralytics.com/integrations/hailo
- Raspberry Pi AI HAT+ overview (third-party FPS table): https://applied-ee.github.io/embedded/docs/edge-ai/hardware-accelerators/raspberry-pi-ai-hat/
- Seeed, YOLOv8 on Hailo-8L: https://wiki.seeedstudio.com/benchmark_on_rpi5_and_cm4_running_yolov8s_with_rpi_ai_kit/
