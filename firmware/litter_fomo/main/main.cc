// Tiny litter detector for the ESP32 (FOMO grid model, int8, TensorFlow Lite Micro + ESP-NN).
//
// 1. prints free memory, loads the model, prints the exact memory the model needs (arena)
// 2. runs the built-in test picture 5 times: time per picture + detections
// 3. "PC link" mode: waits for pictures over the USB serial cable and answers with detections.
//    Protocol (PC -> ESP32):  'I','M','G','!' then IMG_SIZE*IMG_SIZE*3 bytes of RGB pixels
//              (ESP32 -> PC): "DET <n> <microseconds>\n" then n lines "<class> <x> <y> <cells> <score>\n"
//    x,y are in grid cells (0..GRID). Used for the on-chip benchmark and for the 3D simulation.

#include <cmath>
#include <cstdio>
#include <cstring>

#include "driver/uart.h"
#include "esp_heap_caps.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "tensorflow/lite/micro/micro_interpreter.h"
#include "tensorflow/lite/micro/micro_mutable_op_resolver.h"
#include "tensorflow/lite/micro/schema/schema_generated.h"

#include "model_config.h"
#include "model_data.h"
#include "test_image.h"

namespace {

constexpr int kMaxDet = 32;
struct Det {
  int cls;
  float x, y, score;
  int cells;
};

tflite::MicroInterpreter* g_interp = nullptr;
TfLiteTensor* g_in = nullptr;
TfLiteTensor* g_out = nullptr;

// ---- grid -> objects: group neighbouring litter cells, name by summed class probability ----
int Decode(Det* dets) {
  const float scale = g_out->params.scale;
  const int zp = g_out->params.zero_point;
  const int8_t* q = g_out->data.int8;
  // (arrays at least 16 long: classifier builds use GRID 1 and never call Decode, but it must still compile)
  constexpr int kCells = GRID * GRID < 16 ? 16 : GRID * GRID;
  static float prob[kCells][NUM_CLASSES];
  static uint8_t mask[kCells];
  static int16_t queue[kCells];
  for (int i = 0; i < GRID * GRID; i++) {
    float mx = -1e9f, sum = 0.f;
    for (int c = 0; c < NUM_CLASSES; c++) mx = fmaxf(mx, (q[i * NUM_CLASSES + c] - zp) * scale);
    for (int c = 0; c < NUM_CLASSES; c++) {
      prob[i][c] = expf((q[i * NUM_CLASSES + c] - zp) * scale - mx);
      sum += prob[i][c];
    }
    for (int c = 0; c < NUM_CLASSES; c++) prob[i][c] /= sum;
    mask[i] = (1.f - prob[i][0]) >= DETECT_THRESHOLD;
  }
  int n = 0;
  for (int s = 0; s < GRID * GRID && n < kMaxDet; s++) {
    if (!mask[s]) continue;
    float csum[NUM_CLASSES] = {0}, sx = 0, sy = 0, best = 0;
    int head = 0, tail = 0, cells = 0;
    queue[tail++] = s;
    mask[s] = 0;
    while (head < tail) {  // flood fill (8 neighbours)
      int i = queue[head++], gx = i % GRID, gy = i / GRID;
      cells++;
      sx += gx + 0.5f;
      sy += gy + 0.5f;
      best = fmaxf(best, 1.f - prob[i][0]);
      for (int c = 1; c < NUM_CLASSES; c++) csum[c] += prob[i][c];
      for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++) {
          int nx = gx + dx, ny = gy + dy;
          if (nx < 0 || ny < 0 || nx >= GRID || ny >= GRID) continue;
          int j = ny * GRID + nx;
          if (mask[j]) {
            mask[j] = 0;
            queue[tail++] = j;
          }
        }
    }
    int bc = 1;
    for (int c = 2; c < NUM_CLASSES; c++)
      if (csum[c] > csum[bc]) bc = c;
    dets[n++] = {bc, sx / cells, sy / cells, best, cells};
  }
  return n;
}

// classifier models (output [1, classes]): best class + confidence
bool IsClassifier() { return g_out->dims->size == 2; }

int Classify(float* conf) {
  const float scale = g_out->params.scale;
  const int zp = g_out->params.zero_point;
  const int n = g_out->dims->data[1];
  float mx = -1e9f, sum = 0.f, p[16];
  int best = 0;
  for (int c = 0; c < n && c < 16; c++) mx = fmaxf(mx, (g_out->data.int8[c] - zp) * scale);
  for (int c = 0; c < n && c < 16; c++) {
    p[c] = expf((g_out->data.int8[c] - zp) * scale - mx);
    sum += p[c];
    if (p[c] > p[best]) best = c;
  }
  *conf = p[best] / sum;
  return best;
}

// pixels 0..255 -> int8 input (quantisation scale/zero-point come from the model)
void LoadPixels(const uint8_t* rgb) {
  const float s = g_in->params.scale;
  const int zp = g_in->params.zero_point;
  int8_t* dst = g_in->data.int8;
  const int n = IMG_SIZE * IMG_SIZE * 3;
  if (s == 1.0f && zp == -128) {
    for (int i = 0; i < n; i++) dst[i] = (int8_t)(rgb[i] - 128);
  } else {
    for (int i = 0; i < n; i++) {
      int v = (int)lroundf(rgb[i] / s) + zp;
      dst[i] = (int8_t)(v < -128 ? -128 : v > 127 ? 127 : v);
    }
  }
}

int64_t RunOnce(const uint8_t* rgb, Det* dets, int* n) {
  LoadPixels(rgb);
  int64_t t0 = esp_timer_get_time();
  if (g_interp->Invoke() != kTfLiteOk) {
    printf("Invoke failed\n");
    *n = 0;
    return -1;
  }
  int64_t dt = esp_timer_get_time() - t0;
  *n = IsClassifier() ? 0 : Decode(dets);
  return dt;
}

void PcLinkLoop() {
  const uart_port_t port = UART_NUM_0;
  uart_driver_install(port, 4096, 0, 0, nullptr, 0);
  static uint8_t img[IMG_SIZE * IMG_SIZE * 3];
  Det dets[kMaxDet];
  printf("READY %d %d\n", IMG_SIZE, GRID);
  const char magic[4] = {'I', 'M', 'G', '!'};
  int matched = 0;
  while (true) {
    uint8_t b;
    if (uart_read_bytes(port, &b, 1, portMAX_DELAY) != 1) continue;
    matched = (b == (uint8_t)magic[matched]) ? matched + 1 : (b == 'I' ? 1 : 0);
    if (matched < 4) continue;
    matched = 0;
    int got = 0;
    while (got < (int)sizeof(img)) {
      int r = uart_read_bytes(port, img + got, sizeof(img) - got, pdMS_TO_TICKS(2000));
      if (r <= 0) break;
      got += r;
    }
    if (got != (int)sizeof(img)) {
      printf("ERR short image %d\n", got);
      continue;
    }
    int n = 0;
    int64_t us = RunOnce(img, dets, &n);
    if (IsClassifier()) {
      float conf;
      int c = Classify(&conf);
      printf("CLS %d %.3f %lld\n", c, conf, (long long)us);
      fflush(stdout);
      continue;
    }
    printf("DET %d %lld\n", n, (long long)us);
    for (int i = 0; i < n; i++)
      printf("%d %.2f %.2f %d %.3f\n", dets[i].cls - 1, dets[i].x, dets[i].y, dets[i].cells, dets[i].score);
    fflush(stdout);
  }
}

}  // namespace

extern "C" void app_main(void) {
  printf("\n=== Litter detector | model %s | %dx%d input, %dx%d grid ===\n", MODEL_NAME, IMG_SIZE, IMG_SIZE, GRID,
         GRID);
  printf("Free memory: total %u bytes, largest block %u bytes, PSRAM %u bytes\n",
         (unsigned)heap_caps_get_free_size(MALLOC_CAP_8BIT),
         (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT),
         (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));

  const tflite::Model* model = tflite::GetModel(g_model);
  static tflite::MicroMutableOpResolver<22> resolver;
  resolver.AddFullyConnected();
  resolver.AddSoftmax();
  resolver.AddConv2D();
  resolver.AddDepthwiseConv2D();
  resolver.AddAdd();
  resolver.AddMul();
  resolver.AddSub();
  resolver.AddMean();
  resolver.AddHardSwish();
  resolver.AddPad();
  resolver.AddResizeNearestNeighbor();
  resolver.AddRelu();
  resolver.AddRelu6();
  resolver.AddReshape();
  resolver.AddQuantize();
  resolver.AddDequantize();
  resolver.AddLogistic();
  resolver.AddAveragePool2D();
  resolver.AddConcatenation();
  resolver.AddMaxPool2D();

  // Model working memory ("arena"): try the fast INTERNAL RAM first (biggest single block, minus 8 KB;
  // other RAM regions keep plenty free), fall back to the slower external PSRAM (ESP32-CAM / S3) if needed.
  const char* where = "internal RAM";
  size_t arena_size = heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT) - 8 * 1024;
  uint8_t* arena = (uint8_t*)heap_caps_malloc(arena_size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  tflite::MicroInterpreter* interp = new tflite::MicroInterpreter(model, resolver, arena, arena_size);
  if (interp->AllocateTensors() != kTfLiteOk) {
    size_t psram = heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM);
    if (psram < 64 * 1024) {
      printf("ERROR: model does not fit in %u bytes of working memory\n", (unsigned)arena_size);
      return;
    }
    printf("(does not fit in internal RAM, using external PSRAM)\n");
    delete interp;
    heap_caps_free(arena);
    where = "external PSRAM (slower)";
    arena_size = psram - 64 * 1024;
    arena = (uint8_t*)heap_caps_malloc(arena_size, MALLOC_CAP_SPIRAM);
    interp = new tflite::MicroInterpreter(model, resolver, arena, arena_size);
    if (interp->AllocateTensors() != kTfLiteOk) {
      printf("ERROR: model does not fit even in PSRAM\n");
      return;
    }
  }
  g_interp = interp;
  g_in = interp->input(0);
  g_out = interp->output(0);
  printf("MODEL MEMORY: arena used %u bytes in %s (of %u available), model file %u bytes in flash\n",
         (unsigned)interp->arena_used_bytes(), where, (unsigned)arena_size, g_model_len);

  Det dets[kMaxDet];
  int n = 0;
  int64_t total = 0;
  for (int r = 0; r < 5; r++) total += RunOnce(g_test_image, dets, &n);
  printf("SPEED: %.1f ms per picture (average of 5) -> %.2f pictures/second\n", total / 5000.0,
         5e6 / (double)total);
  printf("Test picture truth: %s\n", g_test_truth);
  if (IsClassifier()) {
    float conf;
    int c = Classify(&conf);
    printf("  classified as %s, confidence %.2f\n", c < NUM_CLASSES ? kClassNames[c] : "?", conf);
  }
  for (int i = 0; i < n; i++)
    printf("  found %-9s at cell (%.1f, %.1f), %d cells, confidence %.2f\n", kClassNames[dets[i].cls], dets[i].x,
           dets[i].y, dets[i].cells, dets[i].score);
  printf("Free memory now: %u bytes\n", (unsigned)heap_caps_get_free_size(MALLOC_CAP_8BIT));
  PcLinkLoop();
}
