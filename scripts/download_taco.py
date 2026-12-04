"""
Download the small (640-pixel) versions of the TACO litter pictures listed in data/extra/taco/annotations.json.
Pictures that only exist in full size (OpenLitterMap batch, up to 11 MB each) are skipped to save internet.
Safe to re-run: pictures already downloaded are skipped.

  python -I scripts/download_taco.py
"""
import json
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIR = ROOT / "data" / "extra" / "taco"


def main():
    d = json.loads((DIR / "annotations.json").read_text(encoding="utf-8"))
    todo = [i for i in d["images"] if i.get("flickr_640_url")]
    got = skipped = failed = 0
    total_bytes = 0
    for n, im in enumerate(todo, 1):
        out = DIR / "images640" / im["file_name"]
        if out.exists() and out.stat().st_size > 0:
            skipped += 1
            continue
        out.parent.mkdir(parents=True, exist_ok=True)
        for attempt in range(5):
            try:
                req = urllib.request.Request(im["flickr_640_url"], headers={"User-Agent": "dataset-download"})
                with urllib.request.urlopen(req, timeout=60) as r:
                    data = r.read()
                tmp = out.with_suffix(".part")
                tmp.write_bytes(data)
                tmp.replace(out)
                got += 1
                total_bytes += len(data)
                break
            except Exception as e:  # weak internet: wait and retry
                if attempt == 4:
                    failed += 1
                    print(f"FAILED {im['file_name']}: {e}", flush=True)
                time.sleep(5 * (attempt + 1))
        if n % 100 == 0:
            print(f"{n}/{len(todo)} done, {total_bytes / 1e6:.0f} MB this run", flush=True)
    print(f"DONE: {got} downloaded ({total_bytes / 1e6:.0f} MB), {skipped} already there, {failed} failed, "
          f"{len(d['images']) - len(todo)} full-size-only pictures not downloaded")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
