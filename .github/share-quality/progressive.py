import concurrent.futures
import json
import os
import subprocess
import sys

from PIL import Image

SAMPLINGS = {"4:2:0": 2, "4:2:2": 1, "4:4:4": 0, "grey": None}
ASPECTS = {"3:2": (3, 2), "4:3": (4, 3)}
MEMORIES = [70, 82]
GRID_MP = [4, 6, 8, 10, 12, 16, 20, 24, 32]


def sof(path):
    data = open(path, "rb").read()
    i = 2
    while i + 4 <= len(data):
        if data[i] != 0xFF:
            return None
        marker = data[i + 1]
        if marker == 0xFF:
            i += 1
            continue
        length = data[i + 2] << 8 | data[i + 3]
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            seg = data[i + 4:i + 2 + length]
            n = seg[5]
            return {
                "marker": f"0x{marker:02X}",
                "progressive": marker in (0xC2, 0xC6, 0xCA, 0xCE),
                "precision": seg[0],
                "height": seg[1] << 8 | seg[2],
                "width": seg[3] << 8 | seg[4],
                "components": [{"id": seg[6 + 3 * k], "h": seg[7 + 3 * k] >> 4, "v": seg[7 + 3 * k] & 15, "table": seg[8 + 3 * k]} for k in range(n)],
            }
        i += 2 + length
    return None


def round_up(a, b):
    return (a + b - 1) // b * b


def coefficient_bytes(info):
    hmax = max(c["h"] for c in info["components"])
    vmax = max(c["v"] for c in info["components"])
    total = 0
    for c in info["components"]:
        wib = -(-info["width"] * c["h"] // (8 * hmax))
        hib = -(-info["height"] * c["v"] // (8 * vmax))
        total += round_up(wib, c["h"]) * round_up(hib, c["v"]) * 128
    return total


def size_of(long_side, aspect):
    a, b = ASPECTS[aspect]
    return long_side, max(1, round(long_side * b / a))


def make(source, folder, sampling, aspect, long_side):
    w, h = size_of(long_side, aspect)
    path = os.path.join(folder, f"progressive-{sampling.replace(':', '')}-{aspect.replace(':', 'x')}-{w}x{h}.jpg")
    if not os.path.exists(path):
        sw, sh = source.size
        a, b = ASPECTS[aspect]
        if sw * b > sh * a:
            cw, ch = sh * a // b, sh
        else:
            cw, ch = sw, sw * b // a
        im = source.crop(((sw - cw) // 2, (sh - ch) // 2, (sw - cw) // 2 + cw, (sh - ch) // 2 + ch)).resize((w, h), Image.LANCZOS)
        if SAMPLINGS[sampling] is None:
            im.convert("L").save(path, "JPEG", quality=90, progressive=True)
        else:
            im.save(path, "JPEG", quality=90, progressive=True, subsampling=SAMPLINGS[sampling])
    return path


def run(driver, path, mb, repeat=1, out=None):
    r = subprocess.run([driver, "run", out or "-", str(mb), "2000", "2", str(repeat), path], capture_output=True, text=True, check=True)
    return r.stdout.strip().split("\t")


def fitted_size(w, h, side):
    if w <= side and h <= side:
        return w, h
    shorter = max(1, int(min(w, h) * side / max(w, h) + 0.5))
    return (side, shorter) if w >= h else (shorter, side)


def covering_scale(w, h, size):
    scale = 1
    while scale < 8 and -(-w // (scale * 2)) >= size[0] and -(-h // (scale * 2)) >= size[1]:
        scale *= 2
    return scale


def regions(aspect):
    found = []
    for long_side in range(1024, 16385, 16):
        w, h = size_of(long_side, aspect)
        scale = covering_scale(w, h, fitted_size(w, h, 2000))
        if found and found[-1][2] == scale:
            found[-1][1] = long_side
        else:
            found.append([long_side, long_side, scale])
    return found


def boundary(driver, source, folder, sampling, aspect, mb):
    probes = os.path.join(folder, f"probes-{sampling.replace(':', '')}-{aspect.replace(':', 'x')}-{mb}")
    os.makedirs(probes)
    rows = []

    def prepares(long_side):
        path = make(source, probes, sampling, aspect, long_side)
        row = run(driver, path, mb)
        rows.append((long_side, row[5], row[6]))
        os.remove(path)
        return row[5] == "0"

    intervals = []
    for start, end, scale in regions(aspect):
        if not prepares(start):
            intervals.append({"head_scale": scale, "long_sides": [start, end], "prepared_up_to": None})
            continue
        lo, hi = start, end + 16
        if prepares(end):
            lo = end
        else:
            hi = end
            while hi - lo > 16:
                mid = (lo + hi) // 2 // 16 * 16
                if prepares(mid):
                    lo = mid
                else:
                    hi = mid
        intervals.append({"head_scale": scale, "long_sides": [start, end], "prepared_up_to": lo})
    os.rmdir(probes)
    largest = max((i["prepared_up_to"] for i in intervals if i["prepared_up_to"]), default=None)
    w, h = size_of(largest, aspect) if largest else (None, None)
    return {"sampling": sampling, "aspect": aspect, "memory_mb": mb, "width": w, "height": h, "megapixels": round(w * h / 1e6, 2) if w else None,
            "long_side": largest, "intervals": intervals, "probes": rows}


def read_sofs(folder):
    found = {}
    for name in sorted(os.listdir(folder)):
        if name.endswith(".jpg"):
            info = sof(os.path.join(folder, name))
            info["coefficient_bytes_if_buffered"] = coefficient_bytes(info)
            info["bytes"] = os.path.getsize(os.path.join(folder, name))
            found[name] = info
    return found


def main():
    driver, corpus, camera, out = sys.argv[1:5]
    os.makedirs(out, exist_ok=True)
    synthetic = os.path.join(out, "synthetic")
    os.makedirs(synthetic, exist_ok=True)
    report = {"corpus_sof": read_sofs(corpus), "camera_sof": read_sofs(camera)}
    json.dump([{"id": os.path.splitext(f)[0], "file": f} for f in report["camera_sof"]], open(os.path.join(camera, "manifest.json"), "w"), indent=1)
    print(json.dumps(report["corpus_sof"]["other-progressive.jpg"], indent=1), flush=True)
    print(json.dumps(report["camera_sof"], indent=1), flush=True)
    source = Image.open(os.path.join(corpus, "photo-detail.jpg")).convert("RGB")
    jobs = [(s, a, m) for s in SAMPLINGS for a in ASPECTS for m in MEMORIES]
    with concurrent.futures.ProcessPoolExecutor(max_workers=os.cpu_count()) as pool:
        futures = [pool.submit(boundary, driver, source, synthetic, s, a, m) for s, a, m in jobs]
        report["boundaries"] = [f.result() for f in futures]
    for b in report["boundaries"]:
        for i in b["intervals"]:
            if i["prepared_up_to"]:
                path = make(source, synthetic, b["sampling"], b["aspect"], i["prepared_up_to"])
                i.update({"file": os.path.basename(path), "bytes": os.path.getsize(path), "coefficient_bytes": coefficient_bytes(sof(path))})
        print(b["sampling"], b["aspect"], b["memory_mb"], b["width"], b["height"], b["megapixels"],
              [(i["head_scale"], i["long_sides"], i["prepared_up_to"]) for i in b["intervals"]], flush=True)
    grid = []
    for s in SAMPLINGS:
        for mp in GRID_MP:
            long_side = round((mp * 1e6 * 3 / 2) ** 0.5) // 16 * 16
            path = make(source, synthetic, s, "3:2", long_side)
            info = sof(path)
            grid.append({"sampling": s, "file": os.path.basename(path), "width": info["width"], "height": info["height"], "bytes": os.path.getsize(path),
                         "coefficient_bytes": coefficient_bytes(info)})
    report["grid"] = grid
    manifest = [{"id": os.path.splitext(f)[0], "file": f} for f in sorted(os.listdir(synthetic)) if f.endswith(".jpg")]
    json.dump(manifest, open(os.path.join(synthetic, "manifest.json"), "w"), indent=1)
    json.dump(report, open(os.path.join(out, "progressive.json"), "w"), indent=1)


if __name__ == "__main__":
    main()
