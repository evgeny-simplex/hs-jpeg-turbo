import concurrent.futures
import hashlib
import io
import json
import math
import os
import subprocess
import sys
import tempfile

from PIL import Image, ImageOps


def load_original(path):
    with Image.open(path) as im:
        icc = im.info.get("icc_profile")
        im = ImageOps.exif_transpose(im)
        if im.mode in ("RGBA", "LA", "PA") or (im.mode == "P" and "transparency" in im.info):
            im = im.convert("RGBA")
            if im.getchannel("A").getextrema()[0] == 255:
                im = im.convert("RGB")
        else:
            im = im.convert("RGB")
        im.load()
    return im, icc


def resized(im, size):
    if im.size == tuple(size):
        return im
    if im.mode == "RGBA":
        return im.convert("RGBa").resize(size, Image.LANCZOS).convert("RGBA")
    return im.resize(size, Image.LANCZOS)


def save_png(im, path, icc):
    if icc:
        im.save(path, format="PNG", icc_profile=icc)
    else:
        im.save(path, format="PNG")


def reference_picture(original, size, cropped):
    if not cropped:
        return resized(original, tuple(size))
    w, h = original.size
    s = max(size[0] / w, size[1] / h)
    return resized(original, (max(size[0], math.ceil(w * s)), max(size[1], math.ceil(h * s)))).crop((0, 0, size[0], size[1]))


def ssimulacra2(binary, a, b):
    r = subprocess.run([binary, a, b], capture_output=True, text=True)
    if r.returncode != 0:
        return None
    try:
        return round(float(r.stdout.strip().splitlines()[-1]), 2)
    except ValueError:
        return None


def main():
    corpus, results, binary, out = sys.argv[1:5]
    manifest = {e["file"]: e for e in json.load(open(os.path.join(corpus, "manifest.json")))}
    tmp = tempfile.mkdtemp()
    outputs = {}
    cases = []
    for side in sorted(os.listdir(results)):
        for memory in sorted(os.listdir(os.path.join(results, side))):
            folder = os.path.join(results, side, memory)
            if not os.path.isdir(folder):
                continue
            for name in sorted(os.listdir(folder)):
                stem, _, kind = name.rpartition(".")
                if kind not in ("sent", "preview") or stem not in manifest:
                    continue
                data = open(os.path.join(folder, name), "rb").read()
                digest = hashlib.sha256(data).hexdigest()
                if digest not in outputs:
                    with Image.open(io.BytesIO(data)) as im:
                        outputs[digest] = {"id": manifest[stem]["id"], "file": stem, "format": im.format, "width": im.width, "height": im.height, "bytes": len(data)}
                    path = os.path.join(tmp, digest + (".jpg" if data[:2] == b"\xff\xd8" else ".png"))
                    open(path, "wb").write(data)
                    outputs[digest]["path"] = path
                cases.append((side, memory, manifest[stem]["id"], kind, digest))
    references = {}
    jobs = []
    by_file = {}
    for digest, o in outputs.items():
        by_file.setdefault(o["file"], []).append(digest)
    for file, digests in by_file.items():
        original, icc = load_original(os.path.join(corpus, file))
        w, h = original.size
        for digest in digests:
            o = outputs[digest]
            size = (o["width"], o["height"])
            aligned = abs(size[1] - h * size[0] / w) <= 1 and abs(size[0] - w * size[1] / h) <= 1
            for cropped in [False] if aligned else [False, True]:
                key = (file, size, cropped)
                if key not in references:
                    path = os.path.join(tmp, f"r{len(references)}.png")
                    save_png(reference_picture(original, size, cropped), path, icc)
                    references[key] = path
                jobs.append((digest, cropped, references[key]))
        print(f"{file}: {w}x{h}, {len(digests)} outputs", flush=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
        scores = list(pool.map(lambda job: ssimulacra2(binary, job[2], outputs[job[0]]["path"]), jobs))
    for (digest, cropped, _), score in zip(jobs, scores):
        o = outputs[digest]
        if not cropped:
            o["score"] = score
            o["reference"] = "scaled to the output's size"
        elif score is not None and (o.get("score") is None or score > o["score"]):
            o["score"] = score
            o["reference"] = "scaled by one factor to cover the output's size and cropped at the top left"
    for o in outputs.values():
        o.pop("path")
    data = {"outputs": outputs, "cases": [{"side": s, "memory": m, "id": i, "kind": k, "sha256": d} for s, m, i, k, d in cases]}
    json.dump(data, open(out, "w"), indent=1)
    print(f"{len(outputs)} outputs, {len(cases)} cases, {len(references)} references")


if __name__ == "__main__":
    main()
