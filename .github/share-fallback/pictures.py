import json
import os
import sys

from PIL import Image

SOURCES = {"lowlight": "photo-lowlight.jpg", "cat": "whiskers-cat.jpg", "menu": "textphoto-menu-50mp.jpg"}
SIZES = [(3936, 2624), (3712, 2784), (3984, 2988), (4032, 2688), (4032, 3024), (4240, 2827), (4480, 2987), (4320, 3240), (4752, 3168), (4608, 3456)]
ENCODINGS = {"420-baseline": (2, False), "420-progressive": (2, True), "422-baseline": (1, False), "422-progressive": (1, True)}


def main():
    corpus, out = sys.argv[1:3]
    os.makedirs(out, exist_ok=True)
    manifest = []
    for name, file in SOURCES.items():
        with Image.open(os.path.join(corpus, file)) as source:
            icc = source.info.get("icc_profile")
            pixels = source.convert("RGB")
        sw, sh = pixels.size
        for w, h in SIZES:
            left, top = (sw - w) // 2, (sh - h) // 2
            crop = pixels.crop((left, top, left + w, top + h))
            for encoding, (subsampling, progressive) in ENCODINGS.items():
                stem = f"{name}-{w}x{h}-{encoding}"
                path = os.path.join(out, stem + ".jpg")
                options = {"quality": 92, "subsampling": subsampling, "progressive": progressive}
                if icc:
                    options["icc_profile"] = icc
                crop.save(path, "JPEG", **options)
                manifest.append({"id": stem, "file": stem + ".jpg", "source": file, "crop": [left, top, w, h], "encoding": encoding,
                                 "bytes": os.path.getsize(path)})
                print(stem, os.path.getsize(path), flush=True)
    json.dump(manifest, open(os.path.join(out, "manifest.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
