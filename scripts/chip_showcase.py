r"""
Live showcase of the ESP32 DevKit V1: a web page that sends the test pictures to the real board over USB,
draws what the CHIP answers, and shows the scores (speed measured live, accuracy from the full test run).

  .venv\Scripts\python scripts\chip_showcase.py                 (finds the board, opens the browser)
  .venv\Scripts\python scripts\chip_showcase.py --port COM3 --no-browser

Keys in the page: left / right arrows = previous / next picture, Space = auto-play, R = random picture.
The page can also flash another program onto the board (firmware/prebuilt/*.bin, see PREBUILT_FOR_LAPTOP.md).
Nothing in the page is computed on the PC except: cutting the close-ups the chip asks for (two-step), and
naming them with the big classifier (laptop-helper program), exactly as in chip_link_test.py / laptop_helper.py.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import threading
import time
import webbrowser
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

os.environ.setdefault("TFLITE_REF", "1")
import cv2  # noqa: E402
import numpy as np  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import fomo  # noqa: E402
import two_step as ts  # noqa: E402
from chip_link_test import Link  # noqa: E402

DET = "runs/fomo/devkit_mnv4s050_96_stem16_kd"
SLIM = "runs/cls/devkit_mnv4s050_96_stem16_cut3_kd"
PROGRAMS = {
    "D1": dict(bin="d1_detector", name="Detector alone",
               how="The chip finds the litter and names its material by itself, in one step."),
    "D2": dict(bin="d2_two_step", name="Two-step on the chip",
               how="The chip finds spots, then a second tiny model looks at a close-up of each spot "
                   "to name the material or drop it as sand. Everything runs on the chip."),
    "D3": dict(bin="d3_helper", name="Chip finds, laptop names",
               how="The chip finds spots and says where they are; the laptop names each close-up with "
                   "a large model, or drops it as sand."),
}
NAMES = fomo.NAMES
PAGE = Path(__file__).with_name("chip_showcase.html")
IMAGES = sorted((fomo.DATA / "test" / "images").iterdir())
# ONE worker thread does all board + model work: the graphics card sets itself up again (about 5 s) in every
# new thread, and the web server answers each request in a new thread
WORKER = ThreadPoolExecutor(max_workers=1)


# ----------------------------------------------------------------------------- facts read from files
def official_scores():
    """Last chip-maths row of every DevKit option in runs/test_bench/results.md."""
    out = {}
    f = ROOT / "runs/test_bench/results.md"
    for line in f.read_text(encoding="utf-8").splitlines() if f.exists() else []:
        p = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(p) >= 8 and p[0] in PROGRAMS and p[7] == "math=chip":
            out[p[0]] = dict(finds=float(p[2]), names=float(p[3]), false_alarms=float(p[4]), estimate=p[5])
    return out


def board_check():
    """Chip vs PC results of firmware/test_devkit.ps1 (runs/devkit_real/summary.txt)."""
    out = {}
    f = ROOT / "runs/devkit_real/summary.txt"
    for line in f.read_text(encoding="utf-8-sig").splitlines() if f.exists() else []:
        for k, v in PROGRAMS.items():
            if line.startswith(v["bin"]):
                m = re.search(r"(\d+) pictures.*?same spots AND names on (\d+)", line)
                out[k] = dict(pictures=int(m.group(1)), same=int(m.group(2))) if m else None
    return out


def parse_boot(lines):
    txt = "\n".join(lines)
    b = {}
    m = re.search(r"model (\S+) \| (\d+)x\d+ input, (\d+)x\d+ grid", txt)
    if m:
        b.update(model=m.group(1), input=int(m.group(2)), grid=int(m.group(3)))
    m = re.search(r"Free memory: total (\d+) bytes, largest block (\d+)", txt)
    if m:
        b.update(free_total=int(m.group(1)), largest_block=int(m.group(2)))
    m = re.search(r"arena used (\d+) bytes in .*?\(of (\d+) available\), model file (\d+) bytes", txt)
    if m:
        b.update(arena=int(m.group(1)), arena_max=int(m.group(2)), model_flash=int(m.group(3)))
    m = re.search(r"TWO-STEP MEMORY: classifier \S+ uses (\d+) bytes.*?classifier file (\d+) bytes", txt, re.S)
    if m:
        b.update(two_step=True, cls_arena=int(m.group(1)), cls_flash=int(m.group(2)))
    m = re.search(r"SPEED: ([0-9.]+) ms per picture", txt)
    if m:
        b.update(selftest_ms=float(m.group(1)))
    m = re.findall(r"Free memory now: (\d+)", txt)
    if m:
        b.update(free_now=int(m[-1]))
    return b


def ground_truth(i):
    p = IMAGES[i]
    img = cv2.imread(str(p))
    h, w = img.shape[:2]
    objs = fomo.read_labels(fomo.DATA / "test" / "labels" / (p.stem + ".txt"), w, h)
    return [dict(c=c, name=NAMES[c] if 0 <= c < len(NAMES) else "Litter",
                 pts=(xy / np.array([w, h], np.float32)).round(4).tolist(),
                 box=[*(xy.min(0) / [w, h]), *(xy.max(0) / [w, h])]) for c, xy in objs]


def verdicts(dets, gts, grid):
    """Same lenient rule as the scores (fomo.match): a spot counts when its centre lands on the real piece
    (its box enlarged by half a grid cell). First right-material matches, then any-material matches."""
    m = 0.5 / grid
    used = [False] * len(gts)

    def inside(d, g):
        x0, y0, x1, y1 = g["box"]
        return x0 - m <= d["x"] <= x1 + m and y0 - m <= d["y"] <= y1 + m

    for class_aware in (True, False):
        for d in dets:
            if d.get("verdict"):
                continue
            best, bd = -1, 1e9
            for j, g in enumerate(gts):
                if used[j] or (class_aware and g["c"] != d["c"]) or not inside(d, g):
                    continue
                cx, cy = (g["box"][0] + g["box"][2]) / 2, (g["box"][1] + g["box"][3]) / 2
                dd = (d["x"] - cx) ** 2 + (d["y"] - cy) ** 2
                if dd < bd:
                    best, bd = j, dd
            if best >= 0:
                used[best] = True
                d["verdict"], d["truth"] = ("right" if class_aware else "wrong_material"), gts[best]["name"]
    for d in dets:
        d.setdefault("verdict", "false_alarm")
    for g, u in zip(gts, used):
        g["missed"] = not u
    return dets, gts


# ----------------------------------------------------------------------------- the board
class Board:
    def __init__(self, port):
        self.port, self.lock = port, threading.Lock()
        self.link, self.program, self.boot = None, None, {}
        self.state, self.message = "starting", ""
        self.session = {}                      # program -> {picture index: summary}
        self.csize = None
        self.helper = None

    def connect(self):
        self.state, self.message = "connecting", f"Restarting the board on {self.port}..."
        if self.link:
            self.link.s.close()
        self.link = Link(serial_port=self.port)
        lines = []
        while True:
            ln = self.link.line()
            lines.append(ln)
            if ln.startswith("READY"):
                break
            if ln.startswith("ERR"):
                raise RuntimeError("board says: " + ln)
        self.boot = parse_boot(lines)
        self.grid = self.boot.get("grid", 12)
        self.size = self.boot.get("input", 96)
        self.program = "D2" if self.boot.get("two_step") else None   # D1 / D3 told apart on the first picture
        self.state, self.message = "ready", ""

    def _naming_tools(self):
        if self.program == "D2" and self.csize is None:
            import torch
            self.csize = torch.load(ROOT / SLIM / "best.pt", map_location="cpu", weights_only=False)["size"]
            ts.CHIP_CROP = True
        if self.program == "D3" and self.helper is None:
            import laptop_helper as lh
            self.message = "Loading the laptop's naming model..."
            pipe, big = lh.make_pipe(DET)
            self.helper = (lh, big, lh.settings(Path(DET).name))
            lh.name_crop(big, np.zeros((big.size, big.size, 3), np.uint8), None, self.helper[2])   # warm-up
            self.message = ""

    def run(self, i):
        full = cv2.cvtColor(cv2.imread(str(IMAGES[i])), cv2.COLOR_BGR2RGB)
        W = full.shape[1]
        small = cv2.resize(full, (self.size, self.size), interpolation=cv2.INTER_AREA)
        t0 = time.perf_counter()
        self.link.write(b"IMG!" + small.astype(np.uint8).tobytes())
        hdr = self.link.wait_for("DET").split()
        n, chip_us = int(hdr[1]), int(hdr[2])
        dets = []
        for _ in range(n):
            c, x, y, cells, s = self.link.line().split()
            dets.append(dict(c=int(c), x=float(x) / self.grid, y=float(y) / self.grid, score=float(s),
                             r=(np.sqrt(int(cells)) + 1) / self.grid / 2))
        if self.program is None:          # the detector-alone program says nothing more; the helper says DONE
            t_wait = time.perf_counter()
            self.link.s.timeout = 1.0
            try:
                nxt = self.link.line()
            except ConnectionError:
                nxt = None
            finally:
                self.link.s.timeout = 30
            self.program = "D1" if nxt is None else "D3"
            if nxt is None:
                t0 += time.perf_counter() - t_wait     # the 1 s wait is not part of the picture's time
            else:
                self.link.buf = (nxt + "\n").encode() + self.link.buf
        t_load = time.perf_counter()
        self._naming_tools()                 # one-time model loading: not part of the picture's time
        t0 += time.perf_counter() - t_load
        laptop_s, dropped = 0.0, 0
        if self.program != "D1":
            while True:
                ln = self.link.line()
                if ln.startswith("CROP"):            # two-step: the chip asks for a close-up of spot i
                    _, k, cx, cy, sd = ln.split()
                    x0, y0, side = ts.crop_box(full, float(cx) * W, float(cy) * W, float(sd) * W)
                    crop = ts.resize_chip(full[y0:y0 + side, x0:x0 + side], self.csize)
                    self.link.write(b"CRP!" + crop.tobytes())
                    dets[int(k)]["r"] = float(sd) / 2
                elif ln.startswith("NAME"):
                    _, k, c, _ps = ln.split()
                    dets[int(k)]["c"] = int(c)
                elif ln.startswith("SPOT"):          # helper: the chip says where; the laptop names
                    _, k, cx, cy, sd = ln.split()
                    lh, big, st = self.helper
                    t1 = time.perf_counter()
                    x0, y0, side = ts.crop_box(full, float(cx) * W, float(cy) * W, float(sd) * W)
                    crop = ts.resize_chip(full[y0:y0 + side, x0:x0 + side], big.size)
                    c, _ = lh.name_crop(big, crop, None, st)
                    laptop_s += time.perf_counter() - t1
                    dets[int(k)].update(c=c, r=float(sd) / 2)
                elif ln.startswith("DONE"):
                    chip_us = int(ln.split()[1])
                    break
                elif ln.startswith("ERR"):
                    raise RuntimeError("board says: " + ln)
        total_s = time.perf_counter() - t0
        dropped = sum(d["c"] < 0 for d in dets)
        dets = [d for d in dets if d["c"] >= 0]
        for d in dets:
            d["name"] = NAMES[d["c"]]
        gts = ground_truth(i)
        dets, gts = verdicts(dets, gts, self.grid)
        res = dict(i=i, file=IMAGES[i].name, program=self.program, dets=dets, gts=gts, dropped=dropped,
                   chip_ms=chip_us / 1000, total_ms=total_s * 1000, laptop_ms=laptop_s * 1000)
        self.session.setdefault(self.program, {})[i] = dict(
            chip_ms=res["chip_ms"], total_ms=res["total_ms"], laptop_ms=res["laptop_ms"], pieces=len(gts),
            found=sum(d["verdict"] != "false_alarm" for d in dets),
            right=sum(d["verdict"] == "right" for d in dets),
            false_alarms=sum(d["verdict"] == "false_alarm" for d in dets))
        return res

    def stats(self):
        s = list(self.session.get(self.program, {}).values())
        if not s:
            return dict(pictures=0)
        chip = float(np.mean([x["chip_ms"] for x in s]))
        return dict(pictures=len(s), chip_ms=chip, fps=1000 / chip,
                    total_ms=float(np.mean([x["total_ms"] for x in s])),
                    laptop_ms=float(np.mean([x["laptop_ms"] for x in s])),
                    pieces=sum(x["pieces"] for x in s), found=sum(x["found"] for x in s),
                    right=sum(x["right"] for x in s), false_alarms=sum(x["false_alarms"] for x in s))

    def flash(self, prog):
        self.state, self.message = "flashing", f"Writing '{PROGRAMS[prog]['name']}' to the board (about 20 s)..."
        if self.link:
            self.link.s.close()
            self.link = None
        r = subprocess.run([sys.executable, "-m", "esptool", "--chip", "esp32", "-p", self.port, "-b", "460800",
                            "write-flash", "0", str(ROOT / "firmware/prebuilt" / (PROGRAMS[prog]["bin"] + ".bin"))],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError("flashing failed: " + (r.stdout + r.stderr).strip().splitlines()[-1])
        self.connect()
        if prog != "D2":
            self.program = prog                # we know what we just wrote
        self.session.pop(prog, None)


def find_port():
    from serial.tools import list_ports
    ports = list(list_ports.comports())
    for p in ports:                            # CP210x (this DevKit) or CH340 boards first
        if p.vid in (0x10C4, 0x1A86):
            return p.device
    return ports[-1].device if ports else None


# ----------------------------------------------------------------------------- web page
def make_handler(board):
    def background(fn, *a):
        def go():
            with board.lock:
                try:
                    fn(*a)
                except Exception as e:       # noqa: BLE001  (shown in the page)
                    board.state, board.message = "error", str(e)
        WORKER.submit(go)

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send(self, code, body, ctype="application/json"):
            if not isinstance(body, bytes):
                body = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def state(self):
            return dict(port=board.port, state=board.state, message=board.message, program=board.program,
                        programs={k: dict(name=v["name"], how=v["how"]) for k, v in PROGRAMS.items()},
                        boot=board.boot, official=official_scores(), check=board_check(), stats=board.stats(),
                        n_images=len(IMAGES), with_litter=WITH_LITTER)

        def do_GET(self):
            u = urlparse(self.path)
            q = parse_qs(u.query)
            if u.path == "/":
                return self.send(200, PAGE.read_bytes(), "text/html; charset=utf-8")
            if u.path == "/api/state":
                return self.send(200, self.state())
            if u.path.startswith("/img/"):
                i = int(u.path[5:])
                return self.send(200, IMAGES[i].read_bytes(), "image/jpeg")
            if u.path == "/api/run":
                i = int(q["i"][0]) % len(IMAGES)
                if board.state != "ready" or not board.lock.acquire(timeout=60):
                    return self.send(409, dict(error=board.message or "the board is busy"))
                try:
                    res = WORKER.submit(board.run, i).result()
                except Exception as e:       # noqa: BLE001
                    board.state, board.message = "error", f"{e} - restart the board with the button"
                    return self.send(500, dict(error=board.message))
                finally:
                    board.lock.release()
                res["stats"] = board.stats()
                res["program"] = board.program
                return self.send(200, res)
            self.send(404, dict(error="not found"))

        def do_POST(self):
            u = urlparse(self.path)
            q = parse_qs(u.query)
            if u.path == "/api/flash" and q.get("prog", [""])[0] in PROGRAMS:
                board.state = "flashing"
                background(board.flash, q["prog"][0])
                return self.send(200, dict(ok=True))
            if u.path == "/api/reconnect":
                board.state = "connecting"
                background(board.connect)
                return self.send(200, dict(ok=True))
            self.send(404, dict(error="not found"))

    return H


WITH_LITTER = [i for i, p in enumerate(IMAGES)
               if (fomo.DATA / "test" / "labels" / (p.stem + ".txt")).exists()
               and (fomo.DATA / "test" / "labels" / (p.stem + ".txt")).read_text().strip()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default=None, help="COM port of the board (default: found automatically)")
    ap.add_argument("--web", type=int, default=8765, help="port of the local web page")
    ap.add_argument("--no-browser", action="store_true")
    args = ap.parse_args()
    port = args.port or find_port()
    if not port:
        sys.exit("No board found. Plug the ESP32 in with a data USB cable (see firmware/PREBUILT_FOR_LAPTOP.md).")
    board = Board(port)

    def first_connect():
        with board.lock:
            try:
                board.connect()
            except Exception as e:           # noqa: BLE001
                board.state, board.message = "error", str(e)
    WORKER.submit(first_connect)
    srv = ThreadingHTTPServer(("127.0.0.1", args.web), make_handler(board))
    url = f"http://127.0.0.1:{args.web}/"
    print(f"Board on {port}. Showcase page: {url}  (Ctrl+C to stop)")
    if not args.no_browser:
        webbrowser.open(url)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
