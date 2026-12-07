r"""
Phone showcase of the GREENATHON final model (YOLO26s-seg, card 7): the model runs ON THE PHONE, in Chrome
(ONNX Runtime Web: the phone's graphics chip with WebGPU, else its processor with WebAssembly). This laptop only
hands out the page, the AI engine, the model file and the test pictures over WiFi; it computes nothing.

  powershell -ExecutionPolicy Bypass -File phone_showcase.ps1          (recommended: also opens the firewall port)
  .venv\Scripts\python scripts\phone_showcase.py [--port 8766] [--data <folder with test/images + test/labels>]

Test pictures: the jury's test pictures the model never saw ("test_clean", challenge/results/test_split.json),
from the Roboflow download (default %USERPROFILE%\datasets\coastal_litter_v1\yolo). Fallback: data\jury\test.
Model: challenge/results/final/s_base_s0.onnx = runs/challenge/final_yolo26s (same weights, checked).
"""
import argparse
import json
import mimetypes
import shutil
import socket
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

ROOT = Path(__file__).resolve().parents[1]
PAGE = Path(__file__).with_name("phone_showcase.html")
MODEL = ROOT / "challenge" / "results" / "final" / "s_base_s0.onnx"
METRICS = ROOT / "runs" / "challenge" / "final_yolo26s" / "metrics.json"
SPLIT = ROOT / "challenge" / "results" / "test_split.json"
ORT_VERSION = "1.31.1"
ORT_DIR = ROOT / "runs" / "phone_showcase" / "ort"        # the browser AI engine (downloaded once, not in git)
ORT_FILES = ["ort.min.js"] + [f"ort-wasm-simd-threaded{v}.{e}" for v in ("", ".jsep", ".asyncify") for e in ("wasm", "mjs")]
REPORTS = ROOT / "runs" / "phone_showcase" / "reports.jsonl"
NAMES = ["Cardboard", "Fabrics", "Glass", "Metal", "Other", "Plastic", "Wood"]
CONF = 0.56          # same confidence as card 7 in the simulation (best F1 on the valid pictures)
mimetypes.add_type("application/wasm", ".wasm")
mimetypes.add_type("text/javascript", ".mjs")
mimetypes.add_type("text/javascript", ".js")


def get_engine():
    ORT_DIR.mkdir(parents=True, exist_ok=True)
    for f in ORT_FILES:
        if (ORT_DIR / f).exists():
            continue
        url = f"https://cdn.jsdelivr.net/npm/onnxruntime-web@{ORT_VERSION}/dist/{f}"
        print(f"downloading the browser AI engine: {f} ...", flush=True)
        tmp = ORT_DIR / (f + ".part")
        try:
            with urllib.request.urlopen(url, timeout=120) as r, open(tmp, "wb") as o:
                shutil.copyfileobj(r, o)
        except urllib.error.URLError as e:
            # some PCs' Python cannot check this site's certificate ("unable to get issuer certificate");
            # Windows' own curl.exe uses the Windows certificate store and works there
            print(f"  Python download failed ({str(e)[:80]}), trying curl.exe ...", flush=True)
            import subprocess
            subprocess.run(["curl", "-fsSL", "--retry", "2", "-o", str(tmp), url], check=True)
        tmp.replace(ORT_DIR / f)


def pictures(data):
    """[(image path, label path)] of the never-seen jury test pictures."""
    clean = json.loads(SPLIT.read_text())["clean"] if SPLIT.exists() else None
    imgs = data / "test" / "images"
    if imgs.exists():
        names = clean if clean else sorted(p.name for p in imgs.iterdir())
        out = [(imgs / n, data / "test" / "labels" / (Path(n).stem + ".txt")) for n in names if (imgs / n).exists()]
        if out:
            return out, f"{len(out)} jury test pictures the model never saw"
    jury = ROOT / "data" / "jury" / "test"
    if (jury / "images").exists():
        out = [(p, jury / "labels" / (p.stem + ".txt")) for p in sorted((jury / "images").iterdir())]
        return out, f"{len(out)} jury beach pictures the model never saw"
    sys.exit(f"No test pictures: download the dataset to {data} (see the README there) or run scripts/make_jury_beach.py")


def ground_truth(lab):
    gts = []
    if lab.exists():
        for line in lab.read_text().splitlines():
            p = line.split()
            if len(p) >= 7:
                xy = [float(v) for v in p[1:]]
                gts.append(dict(c=int(p[0]), pts=[[round(xy[i], 4), round(xy[i + 1], 4)] for i in range(0, len(xy) - 1, 2)]))
    return gts


def official():
    m = json.loads(METRICS.read_text())
    t, tc = m["test"], m["test_clean"]
    return dict(
        test_images=m.get("n_test"), clean_images=m.get("n_test_clean"),
        mask_map=100 * t["segm"]["mAP50_95"], mask_map50=100 * t["segm"]["mAP50"], box_map=100 * t["bbox"]["mAP50_95"],
        miou=100 * m["test_miou"]["mIoU_classes"], clean_mask_map=100 * tc["segm"]["mAP50_95"],
        params_m=m["params"] / 1e6, gflops=m["GFLOPs_640"], arch=Path(m["arch"]).stem,
        per_class={NAMES[i]: 100 * v for i, v in enumerate(t["segm"]["per_class"].values())},
        model_mb=MODEL.stat().st_size / 1e6)


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.168.0.1", 9))          # no packet is sent: only picks the WiFi address
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def make_handler(pics, about):
    meta = dict(names=NAMES, conf=CONF, n=len(pics), about=about, official=official(),
                files=[p.name for p, _ in pics])

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def head(self, code, ctype, length, cache="no-store"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", cache)
            # lets Chrome use several processor cores for the model (needs a "secure" page, see the launcher)
            self.send_header("Cross-Origin-Opener-Policy", "same-origin")
            self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
            self.end_headers()

        def send_json(self, obj, code=200):
            b = json.dumps(obj).encode()
            self.head(code, "application/json", len(b))
            self.wfile.write(b)

        def send_file(self, path, cache="no-store"):
            if not path.exists():
                return self.send_json(dict(error="not found"), 404)
            ctype = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
            self.head(200, ctype, path.stat().st_size, cache)
            with open(path, "rb") as f:
                shutil.copyfileobj(f, self.wfile, 1 << 20)

        def do_GET(self):
            u = urlparse(self.path).path
            try:
                if u == "/":
                    return self.send_file(PAGE)
                if u == "/api/meta":
                    return self.send_json(meta)
                if u == "/model.onnx":
                    return self.send_file(MODEL, "max-age=86400")
                if u.startswith("/ort/") and u[5:] in ORT_FILES:
                    return self.send_file(ORT_DIR / u[5:], "max-age=86400")
                if u.startswith("/img/"):
                    return self.send_file(pics[int(u[5:]) % len(pics)][0], "max-age=86400")
                if u.startswith("/gt/"):
                    return self.send_json(ground_truth(pics[int(u[4:]) % len(pics)][1]))
            except (ValueError, ConnectionError):
                return
            self.send_json(dict(error="not found"), 404)

        def do_POST(self):
            if urlparse(self.path).path == "/api/report":     # the page's self-test sends its answers here
                n = int(self.headers.get("Content-Length", 0))
                body = self.rfile.read(min(n, 1 << 20)).decode("utf-8", "ignore")
                REPORTS.parent.mkdir(parents=True, exist_ok=True)
                with open(REPORTS, "a", encoding="utf-8") as f:
                    f.write(body.strip() + "\n")
                print("phone report:", body[:300], flush=True)
                return self.send_json(dict(ok=True))
            self.send_json(dict(error="not found"), 404)

    return H


def print_qr(url):
    try:
        import qrcode
        q = qrcode.QRCode(border=2)
        q.add_data(url)
        q.print_ascii(invert=True)
    except ImportError:
        pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8766)
    ap.add_argument("--data", default=str(Path.home() / "datasets" / "coastal_litter_v1" / "yolo"))
    args = ap.parse_args()
    get_engine()
    pics, about = pictures(Path(args.data))
    srv = ThreadingHTTPServer(("0.0.0.0", args.port), make_handler(pics, about))
    url = f"http://{lan_ip()}:{args.port}/"
    print(f"\n{about}. Model: {MODEL.name} ({MODEL.stat().st_size / 1e6:.0f} MB).")
    print(f"On the phone (same WiFi as this laptop), open in Chrome:   {url}\n")
    print_qr(url)
    print("Keep this window open while you use the phone. Ctrl+C to stop.", flush=True)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
