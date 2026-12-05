// Tiny litter detector for the ESP32 (FOMO grid model, int8, TensorFlow Lite Micro + ESP-NN).
//
// 1. prints free memory, loads the model, prints the exact memory the model needs (arena)
// 2. runs the built-in test picture 5 times: time per picture + detections
// 3. "PC link" mode: waits for pictures over the USB serial cable and answers with detections.
//    Protocol (PC -> ESP32):  'I','M','G','!' then IMG_SIZE*IMG_SIZE*3 bytes of RGB pixels
//              (ESP32 -> PC): "DET <n> <microseconds>\n" then n lines "<class> <x> <y> <cells> <score>\n"
//    x,y are in grid cells (0..GRID). Used for the on-chip benchmark and for the 3D simulation.
// TWO-STEP builds (make_firmware_assets.py ... --cls <classifier>): after the detector, a small classifier looks
//    at a close-up of every found spot and names the material, or drops the spot if it is only sand.
//    Both models share ONE working-memory block (the interpreter is rebuilt when switching model), and each
//    close-up is shrunk straight from the full picture into the classifier input (no extra picture copy).
//    PC link: after the DET lines the chip asks "CROP <i> <cx> <cy> <side>" (fractions of the picture width),
//    the PC answers 'C','R','P','!' + CLS_SIZE*CLS_SIZE*3 RGB bytes, the chip replies "NAME <i> <class> <p_sand>"
//    (class -1 = dropped as sand), and finally "DONE <total microseconds>".
// HELPER builds (make_firmware_assets.py ... --helper): the chip only FINDS litter, the laptop names it.
//    - picture from the PC ('I','M','G','!'): the PC has the full picture, so the chip only reports where to look:
//      "SPOT <i> <cx> <cy> <side>" (fractions of the picture width), then "DONE <microseconds>".
//    - full picture ('F','U','L','!' + uint16 size S + S*S*3 RGB, cards with PSRAM like the ESP32-CAM): the chip
//      keeps it in PSRAM like a camera frame, shrinks it itself, finds litter, and SENDS the close-ups:
//      "CROPDATA <i> <n>" + n*n*3 raw RGB bytes per spot, then "DONE <microseconds>".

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
#if TWO_STEP
#include "cls_model_data.h"
#include "test_image_full.h"
#endif

namespace {

constexpr int kMaxDet = 32;
struct Det {
  int cls;
  float x, y, score;
  int cells;
  int bw, bh;               // blob size in grid cells
  float pdet[NUM_CLASSES];  // detector's material probabilities for the blob (normalised, [0] unused)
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
    int head = 0, tail = 0, cells = 0, x0 = GRID, x1 = -1, y0 = GRID, y1 = -1;
    queue[tail++] = s;
    mask[s] = 0;
    while (head < tail) {  // flood fill (8 neighbours)
      int i = queue[head++], gx = i % GRID, gy = i / GRID;
      cells++;
      x0 = gx < x0 ? gx : x0;
      x1 = gx > x1 ? gx : x1;
      y0 = gy < y0 ? gy : y0;
      y1 = gy > y1 ? gy : y1;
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
    Det& d = dets[n++];
    d = {bc, sx / cells, sy / cells, best, cells, x1 - x0 + 1, y1 - y0 + 1, {0}};
    float tot = 0;
    for (int c = 1; c < NUM_CLASSES; c++) tot += csum[c];
    for (int c = 1; c < NUM_CLASSES; c++) d.pdet[c] = csum[c] / (tot > 0 ? tot : 1.f);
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

#if TWO_STEP || HELPER
// Shrink (area average) or enlarge (bilinear) the square [x0,y0,side] of an RGB picture of width W to out x out,
// handing over one finished output row at a time (no full output buffer needed).
// Same maths as resize_chip() in scripts/two_step.py.
constexpr int kMaxOut = 160;
typedef void (*RowSink)(int oy, const uint8_t* row, int out, void* ctx);

void ResizeRows(const uint8_t* img, int W, int x0, int y0, int side, int out, RowSink sink, void* ctx) {
  constexpr int kMaxW = 8;   // source pixels per output pixel along one axis: enough for side <= 7 * out
  static float wt[kMaxOut][kMaxW];
  static int idx[kMaxOut][kMaxW], nw[kMaxOut];
  static uint8_t row[kMaxOut * 3];
  const bool shrink = side >= out;
  const float sc = (float)side / out;
  for (int o = 0; o < out; o++) {
    nw[o] = 0;
    if (shrink) {
      float a = o * sc, b = (o + 1) * sc;
      int i0 = (int)floorf(a), i1 = (int)ceilf(b);
      if (i1 > side) i1 = side;
      for (int i = i0; i < i1 && nw[o] < kMaxW; i++) {
        float hi = b < i + 1 ? b : (float)(i + 1), lo = a > i ? a : (float)i;
        idx[o][nw[o]] = i;
        wt[o][nw[o]++] = (hi - lo) / sc;
      }
    } else {
      float x = (o + 0.5f) * side / out - 0.5f;
      int xi = (int)floorf(x);
      float f = x - xi;
      int a = xi < 0 ? 0 : (xi > side - 1 ? side - 1 : xi), b = xi + 1 < 0 ? 0 : (xi + 1 > side - 1 ? side - 1 : xi + 1);
      idx[o][0] = a; wt[o][0] = 1 - f;
      idx[o][1] = b; wt[o][1] = f;
      nw[o] = 2;
    }
  }
  for (int oy = 0; oy < out; oy++) {
    for (int ox = 0; ox < out; ox++)
      for (int c = 0; c < 3; c++) {
        float acc = 0;
        for (int j = 0; j < nw[oy]; j++) {
          float r = 0;
          const uint8_t* line = img + ((size_t)(y0 + idx[oy][j]) * W + x0) * 3 + c;
          for (int k = 0; k < nw[ox]; k++) r += wt[ox][k] * line[idx[ox][k] * 3];
          acc += wt[oy][j] * r;
        }
        int v = (int)floorf(acc + 0.5f);
        row[ox * 3 + c] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
      }
    sink(oy, row, out, ctx);
  }
}

void SinkToBuffer(int oy, const uint8_t* row, int out, void* ctx) {
  memcpy((uint8_t*)ctx + (size_t)oy * out * 3, row, (size_t)out * 3);
}

// close-up square of a found spot, in pixels of a W-wide picture (same rule as crop_box() in two_step.py)
void CropBox(const Det& d, int W, int* x0, int* y0, int* side) {
  float cell = (float)W / GRID;
  float sd = (d.bw > d.bh ? d.bw : d.bh) * cell * CROP_F;
  int si = (int)(sd < 24 ? 24 : (sd > W ? W : sd));
  int a = (int)floorf(d.x * cell - si / 2.f + 0.5f), b = (int)floorf(d.y * cell - si / 2.f + 0.5f);
  *x0 = a < 0 ? 0 : (a > W - si ? W - si : a);
  *y0 = b < 0 ? 0 : (b > W - si ? W - si : b);
  *side = si;
}
#endif

#if TWO_STEP
// ---- two models, one working-memory block ----
tflite::MicroMutableOpResolver<22>* g_resolver = nullptr;
uint8_t* g_arena = nullptr;
size_t g_arena_size = 0;
const unsigned char* g_active = nullptr;
int64_t g_switch_us = 0;

bool UseModel(const unsigned char* data) {
  if (g_active == data) return true;
  int64_t t0 = esp_timer_get_time();
  delete g_interp;  // the old model's tensors are simply overwritten
  g_interp = new tflite::MicroInterpreter(tflite::GetModel(data), *g_resolver, g_arena, g_arena_size);
  if (g_interp->AllocateTensors() != kTfLiteOk) {
    g_active = nullptr;
    return false;
  }
  g_in = g_interp->input(0);
  g_out = g_interp->output(0);
  g_active = data;
  g_switch_us = esp_timer_get_time() - t0;
  return true;
}

struct QuantCtx {
  int8_t* dst;
  float s;
  int zp;
};

void SinkToTensor(int oy, const uint8_t* row, int out, void* ctx) {
  QuantCtx* q = (QuantCtx*)ctx;
  for (int k = 0; k < out * 3; k++) {
    int v = (q->s == 1.0f) ? row[k] + q->zp : (int)lroundf(row[k] / q->s) + q->zp;
    q->dst[(size_t)oy * out * 3 + k] = (int8_t)(v < -128 ? -128 : (v > 127 ? 127 : v));
  }
}

// close-up shrunk straight from the full picture into the classifier's int8 input
void ResizeInto(const uint8_t* img, int W, int x0, int y0, int side, int8_t* dst, int out, float s, int zp) {
  QuantCtx q = {dst, s, zp};
  ResizeRows(img, W, x0, y0, side, out, SinkToTensor, &q);
}

// classifier output -> named material (1..7) or -1 when it says "sand" too strongly
int NameFromOutput(const Det& d, float* p_sand) {
  float p[NUM_CLASSES], mx = -1e9f, sum = 0;
  const float s = g_out->params.scale;
  const int zp = g_out->params.zero_point;
  for (int c = 0; c < NUM_CLASSES; c++) mx = fmaxf(mx, (g_out->data.int8[c] - zp) * s);
  for (int c = 0; c < NUM_CLASSES; c++) sum += (p[c] = expf((g_out->data.int8[c] - zp) * s - mx));
  for (int c = 0; c < NUM_CLASSES; c++) p[c] /= sum;
  *p_sand = p[0];
  if (p[0] > BG_REJECT) return -1;
  int best = 1;
  float bv = -1;
  for (int c = 1; c < NUM_CLASSES; c++) {
    float v = CLS_MODE_PRODUCT ? p[c] * d.pdet[c] : p[c];
    if (v > bv) { bv = v; best = c; }
  }
  return best;
}

#endif

#if HELPER
// Camera-card path: keep the full picture in PSRAM, shrink it for the detector, send each close-up to the laptop.
struct UartCtx {
  uart_port_t port;
};
void SinkToUart(int oy, const uint8_t* row, int out, void* ctx) {
  uart_write_bytes(((UartCtx*)ctx)->port, (const char*)row, (size_t)out * 3);
}

void HelperFullPicture(uart_port_t port) {
  uint8_t sz[2];
  if (uart_read_bytes(port, sz, 2, pdMS_TO_TICKS(2000)) != 2) return;
  const int S = sz[0] | (sz[1] << 8);
  static uint8_t* frame = nullptr;
  static int frame_cap = 0;
  if (S * S * 3 > frame_cap) {
    heap_caps_free(frame);
    frame = (uint8_t*)heap_caps_malloc((size_t)S * S * 3, MALLOC_CAP_SPIRAM);
    frame_cap = frame ? S * S * 3 : 0;
  }
  if (!frame) {
    printf("ERR no PSRAM for a %dx%d picture (use IMG! on this card)\n", S, S);
    fflush(stdout);
    return;
  }
  // flow control: the PC sends 4 KB pieces and waits for "ACK" (serial links drop data if pushed too fast)
  int got = 0;
  while (got < S * S * 3) {
    int want = S * S * 3 - got < 4096 ? S * S * 3 - got : 4096, piece = 0;
    while (piece < want) {
      int r = uart_read_bytes(port, frame + got + piece, want - piece, pdMS_TO_TICKS(5000));
      if (r <= 0) break;
      piece += r;
    }
    got += piece;
    if (piece < want) break;
    printf("ACK %d\n", got);
    fflush(stdout);
  }
  if (got != S * S * 3) {
    printf("ERR short picture %d\n", got);
    fflush(stdout);
    return;
  }
  static uint8_t small[IMG_SIZE * IMG_SIZE * 3];
  int64_t t0 = esp_timer_get_time();
  ResizeRows(frame, S, 0, 0, S, IMG_SIZE, SinkToBuffer, small);   // like the camera driver scaling the frame
  Det dets[kMaxDet];
  int n = 0;
  RunOnce(small, dets, &n);
  printf("DET %d %lld\n", n, (long long)(esp_timer_get_time() - t0));
  for (int i = 0; i < n; i++)
    printf("%d %.2f %.2f %d %.3f\n", dets[i].cls - 1, dets[i].x, dets[i].y, dets[i].cells, dets[i].score);
  UartCtx u = {port};
  for (int i = 0; i < n; i++) {
    int x0, y0, side;
    CropBox(dets[i], S, &x0, &y0, &side);
    printf("CROPDATA %d %d\n", i, HELPER_CROP);
    fflush(stdout);
    ResizeRows(frame, S, x0, y0, side, HELPER_CROP, SinkToUart, &u);
    uart_wait_tx_done(port, portMAX_DELAY);
  }
  printf("DONE %lld\n", (long long)(esp_timer_get_time() - t0));
  fflush(stdout);
}
#endif

void PcLinkLoop() {
  const uart_port_t port = UART_NUM_0;
  uart_driver_install(port, 4096, 0, 0, nullptr, 0);
  static uint8_t img[IMG_SIZE * IMG_SIZE * 3];
  Det dets[kMaxDet];
  printf("READY %d %d\n", IMG_SIZE, GRID);
  const char magic[4] = {'I', 'M', 'G', '!'};
  int matched = 0;
#if HELPER
  const char fmagic[4] = {'F', 'U', 'L', '!'};
  int fmatched = 0;
#endif
  while (true) {
    uint8_t b;
    if (uart_read_bytes(port, &b, 1, portMAX_DELAY) != 1) continue;
#if HELPER
    fmatched = (b == (uint8_t)fmagic[fmatched]) ? fmatched + 1 : (b == 'F' ? 1 : 0);
    if (fmatched == 4) {
      fmatched = matched = 0;
      HelperFullPicture(port);
      continue;
    }
#endif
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
#if TWO_STEP
    int64_t total = us;
    if (n > 0 && UseModel(g_cls_model)) {
      total += g_switch_us;
      for (int i = 0; i < n; i++) {
        // the PC holds the full picture: ask for the close-up in fractions of the picture width
        float cell = 1.f / GRID, sd = (dets[i].bw > dets[i].bh ? dets[i].bw : dets[i].bh) * cell * CROP_F;
        printf("CROP %d %.5f %.5f %.5f\n", i, dets[i].x * cell, dets[i].y * cell, sd);
        fflush(stdout);
        static const char cmagic[4] = {'C', 'R', 'P', '!'};
        int m = 0;
        while (m < 4) {
          uint8_t b;
          if (uart_read_bytes(port, &b, 1, portMAX_DELAY) != 1) continue;
          m = (b == (uint8_t)cmagic[m]) ? m + 1 : (b == 'C' ? 1 : 0);
        }
        int8_t* dst = g_in->data.int8;
        const int nb = CLS_SIZE * CLS_SIZE * 3;
        static_assert(CLS_SIZE <= IMG_SIZE, "the close-up reuses the picture buffer");
        uint8_t* crop = img;   // the detector is done with the picture: reuse its buffer (saves RAM on the DevKit)
        int got = 0;
        while (got < nb) {
          int r = uart_read_bytes(port, crop + got, nb - got, pdMS_TO_TICKS(2000));
          if (r <= 0) break;
          got += r;
        }
        const float s = g_in->params.scale;
        const int zp = g_in->params.zero_point;
        for (int k = 0; k < nb; k++) {
          int q = (s == 1.0f) ? crop[k] + zp : (int)lroundf(crop[k] / s) + zp;
          dst[k] = (int8_t)(q < -128 ? -128 : (q > 127 ? 127 : q));
        }
        int64_t t0 = esp_timer_get_time();
        g_interp->Invoke();
        total += esp_timer_get_time() - t0;
        float ps;
        int c = NameFromOutput(dets[i], &ps);
        printf("NAME %d %d %.3f\n", i, c < 0 ? -1 : c - 1, ps);
        fflush(stdout);
      }
      int64_t t0 = esp_timer_get_time();
      UseModel(g_model);
      total += esp_timer_get_time() - t0;
    }
    printf("DONE %lld\n", (long long)total);
    fflush(stdout);
#endif
#if HELPER
    for (int i = 0; i < n; i++) {   // the PC has the full picture: just say where to look
      float cell = 1.f / GRID, sd = (dets[i].bw > dets[i].bh ? dets[i].bw : dets[i].bh) * cell * CROP_F;
      printf("SPOT %d %.5f %.5f %.5f\n", i, dets[i].x * cell, dets[i].y * cell, sd);
    }
    printf("DONE %lld\n", (long long)us);
    fflush(stdout);
#endif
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
#if TWO_STEP
  g_resolver = &resolver;
#endif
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
#if TWO_STEP
  g_arena = arena;
  g_arena_size = arena_size;
  g_active = g_model;
  size_t det_used = interp->arena_used_bytes();
  if (!UseModel(g_cls_model)) {
    printf("ERROR: classifier %s does not fit in the same %u bytes\n", CLS_NAME, (unsigned)arena_size);
    return;
  }
  printf("TWO-STEP MEMORY: classifier %s uses %u bytes of the SAME block (detector %u) -> needs %u bytes, "
         "classifier file %u bytes in flash; switching model takes %.1f ms\n", CLS_NAME,
         (unsigned)g_interp->arena_used_bytes(), (unsigned)det_used,
         (unsigned)(det_used > g_interp->arena_used_bytes() ? det_used : g_interp->arena_used_bytes()),
         g_cls_model_len, g_switch_us / 1000.0);
  UseModel(g_model);
#endif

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
#if TWO_STEP
  {
    int64_t t_det = RunOnce(g_test_image, dets, &n);
    int64_t t0 = esp_timer_get_time();
    UseModel(g_cls_model);
    int64_t t_items = 0;
    printf("TWO-STEP on the full %dx%d test picture (%d spots found):\n", FULL_SIZE, FULL_SIZE, n);
    for (int i = 0; i < n; i++) {
      int x0, y0, side;
      CropBox(dets[i], FULL_SIZE, &x0, &y0, &side);
      int64_t ti = esp_timer_get_time();
      ResizeInto(g_test_full, FULL_SIZE, x0, y0, side, g_in->data.int8, CLS_SIZE, g_in->params.scale,
                 g_in->params.zero_point);
      g_interp->Invoke();
      t_items += esp_timer_get_time() - ti;
      float ps;
      int c = NameFromOutput(dets[i], &ps);
      if (c < 0)
        printf("  spot at cell (%.1f, %.1f): dropped as sand (p=%.2f)\n", dets[i].x, dets[i].y, ps);
      else
        printf("  named %-9s at cell (%.1f, %.1f)  [detector alone said %s]\n", kClassNames[c], dets[i].x,
               dets[i].y, kClassNames[dets[i].cls]);
    }
    UseModel(g_model);
    int64_t t_all = esp_timer_get_time() - t0 + t_det;
    printf("PC int8 answer for this picture: %s\n", TWO_STEP_PC_EXPECT);
    printf("TWO-STEP TIME (emulator, not real speed): detector %.1f ms + model switches + %.1f ms per spot "
           "= %.1f ms\n", t_det / 1000.0, n ? t_items / 1000.0 / n : 0.0, t_all / 1000.0);
  }
#endif
  printf("Free memory now: %u bytes\n", (unsigned)heap_caps_get_free_size(MALLOC_CAP_8BIT));
  PcLinkLoop();
}
