import io
import json
import os
import sys

import numpy as np
from PIL import Image, ImageFilter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from score import load_original, resized


def planes(im):
    ycc = np.asarray(im.convert("RGB").convert("YCbCr"), dtype=np.float64)
    return ycc[..., 0], ycc[..., 1], ycc[..., 2]


def detail(y):
    blurred = np.asarray(Image.fromarray(np.clip(y, 0, 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(1)), dtype=np.float64)
    return float(np.sqrt(np.mean((y - blurred) ** 2)))


def main():
    corpus, results, out = sys.argv[1:4]
    manifest = {e["file"]: e for e in json.load(open(os.path.join(corpus, "manifest.json")))}
    rows = []
    for file in sorted(manifest):
        if not os.path.exists(os.path.join(corpus, file)):
            continue
        original, _ = load_original(os.path.join(corpus, file))
        for side in sorted(os.listdir(results)):
            path = os.path.join(results, side, "512", file + ".preview")
            if not os.path.exists(path):
                continue
            with Image.open(io.BytesIO(open(path, "rb").read())) as im:
                preview = im.convert("RGB")
            reference = resized(original, preview.size).convert("RGB")
            py, pb, pr = planes(preview)
            ry, rb, rr = planes(reference)
            rows.append({"file": file, "side": side, "width": preview.width, "height": preview.height, "bias_y": round(float(np.mean(py - ry)), 3),
                         "bias_cb": round(float(np.mean(pb - rb)), 3), "bias_cr": round(float(np.mean(pr - rr)), 3),
                         "mae_y": round(float(np.mean(np.abs(py - ry))), 3), "mae_cb": round(float(np.mean(np.abs(pb - rb))), 3),
                         "mae_cr": round(float(np.mean(np.abs(pr - rr))), 3), "detail": round(detail(py), 3), "reference_detail": round(detail(ry), 3)})
            r = rows[-1]
            print(f"{file:26} {side:9} {r['width']:5}x{r['height']:<5} bias {r['bias_y']:+7.3f} {r['bias_cb']:+7.3f} {r['bias_cr']:+7.3f} "
                  f"mae {r['mae_y']:6.3f} {r['mae_cb']:6.3f} {r['mae_cr']:6.3f} detail {r['detail']:6.3f} / {r['reference_detail']:6.3f}", flush=True)
    json.dump(rows, open(out, "w"), indent=1)


if __name__ == "__main__":
    main()
