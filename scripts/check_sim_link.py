"""Check the link between the 3D sim and the AI helper (brain_server.py), without opening Godot.

It talks to the running helper exactly like the sim does: it sends 5 test pictures to every card option
and checks that the answers are the same as the test tool's (scripts/test_bench.py).
Run it after changing the sim or the helper. Every line should say 5/5.

  1. start the helper:  .venv\\Scripts\\python.exe scripts\\brain_server.py --brains "D1=opt:D1;J1=opt:J1" --port 5556
     (or simply start live_cards.ps1, which uses port 5555 with all options)
  2. run:               .venv\\Scripts\\python.exe scripts\\check_sim_link.py --port 5556
"""
import argparse
import json
import os
import socket
import struct
import sys
import time
from pathlib import Path

import cv2

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))


def send(s, hdr, payload=b""):
    h = json.dumps(hdr).encode()
    s.sendall(struct.pack("<I", len(h)) + h + payload)


def recv(s):
    def exact(n):
        b = b""
        while len(b) < n:
            chunk = s.recv(n - len(b))
            if not chunk:
                raise ConnectionError("the helper closed the connection")
            b += chunk
        return b
    return json.loads(exact(struct.unpack("<I", exact(4))[0]))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=5555)
    ap.add_argument("--split", default="official", help="test pictures to send (any split works)")
    args = ap.parse_args()

    pics = sorted((ROOT / "data" / args.split / "test" / "images").iterdir())[:40:8]   # 5 test pictures
    imgs = [cv2.cvtColor(cv2.imread(str(p)), cv2.COLOR_BGR2RGB) for p in pics]

    s = socket.create_connection(("127.0.0.1", args.port), timeout=120)
    send(s, {"cmd": "hello"})
    brains = recv(s)["brains"]
    cards = []
    for b in brains:
        if b.get("card") not in cards:
            cards.append(b.get("card"))
    print("cards:", [(c, [b["name"] for b in brains if b.get("card") == c]) for c in cards])

    server = {}
    for b in brains:
        res = []
        for im in imgs:
            send(s, {"cmd": "infer", "w": im.shape[1], "h": im.shape[0], "footprint_m": 1.4, "brain": b["name"]},
                 im.tobytes())
            t = time.time()
            r = recv(s)
            res.append((sorted((d["cls"], round(d["x"] * 640), round(d["y"] * 640)) for d in r["dets"]),
                        (time.time() - t) * 1000))
        server[b["name"]] = res
    s.close()

    # the same pictures straight through the test tool
    os.environ["TFLITE_REF"] = "1"
    import test_bench as tb  # noqa: E402
    bad = 0
    for name, res in server.items():
        if name not in tb.OPTIONS:
            print(f"{name}: not a test_bench option, skipped")
            continue
        pred = tb.make(name, argparse.Namespace(math="chip", threshold=None, tiles=1))
        same = 0
        for (dets, _), im in zip(res, imgs):
            ref = sorted((int(c), round(x), round(y)) for c, x, y in pred(im, f"ref{id(im)}"))
            same += int(len(dets) == len(ref) and all(
                a[0] == b[0] and abs(a[1] - b[1]) <= 1 and abs(a[2] - b[2]) <= 1 for a, b in zip(dets, ref)))
        bad += same != len(imgs)
        print(f"{name}: same as the test tool on {same}/{len(imgs)} pictures | answer ms "
              f"{[round(r[1]) for r in res]}")
    print("OK" if bad == 0 else f"PROBLEM: {bad} option(s) differ")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
