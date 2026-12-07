import io
import itertools
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import zlib

from PIL import Image, ImageCms, ImageDraw

photo, logo, icc, bmpsuite, tiffcp, compact, out, work = sys.argv[1:]
workloads = os.path.join(out, "workloads")
largest = os.path.join(out, "largest")
prepare = os.path.join(out, "prepare")
generated = os.path.join(out, "generated")


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def write_gradient_png(name, width, height, extra=()):
    rows = b"".join(b"\0" + bytes(v & 255 for x in range(width) for v in (x * 7 + y * 3, x * y, x + y * 11, x * 5 + y * 13)) for y in range(height))
    with open(os.path.join(generated, name), "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
        f.write(chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)))
        for kind, body in extra:
            f.write(chunk(kind, body))
        f.write(chunk(b"IDAT", zlib.compress(rows, 6)))
        f.write(chunk(b"IEND", b""))


def le(n, value):
    return value.to_bytes(n, "little")


def riff_chunk(fourcc, payload):
    return fourcc + le(4, len(payload)) + payload + b"\0" * (len(payload) % 2)


def write_webp(name, chunks):
    body = b"".join(chunks)
    with open(os.path.join(generated, name), "wb") as f:
        f.write(b"RIFF" + le(4, 4 + len(body)) + b"WEBP" + body)


def vp8x(flags, width, height):
    return riff_chunk(b"VP8X", bytes([flags, 0, 0, 0]) + le(3, width - 1) + le(3, height - 1))


def webp_animation(name, width, height, loops, frames):
    anmf = [
        riff_chunk(b"ANMF", le(3, x // 2) + le(3, y // 2) + le(3, w - 1) + le(3, h - 1) + le(3, duration) + bytes([flags]) + payload)
        for (x, y), (w, h), flags, duration, payload in frames
    ]
    write_webp(name, [vp8x(0x12, width, height), riff_chunk(b"ANIM", le(4, 0) + le(2, loops))] + anmf)


def animation(name, width, height, frames):
    webp_animation(name, width, height, 0, [(offset, size, 0, 100, still[12:]) for offset, size, still in frames])


def image_chunks(webp):
    found, rest = [], webp[12:]
    while len(rest) >= 8:
        total = 8 + int.from_bytes(rest[4:8], "little")
        total += total % 2
        if rest[:4] in (b"ALPH", b"VP8 ", b"VP8L"):
            found.append(rest[:total])
        rest = rest[total:]
    return b"".join(found)


def pam(size, rgba):
    return f"P7\nWIDTH {size[0]}\nHEIGHT {size[1]}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n".encode() + rgba


def tiff_reference(path):
    with Image.open(path) as image:
        if image.info.get("compression") not in ("raw", "tiff_ccitt", "group3", "group4", "tiff_raw_16", "tiff_lzw", "packbits", "tiff_adobe_deflate", "tiff_deflate", "jpeg", "tiff_jpeg"):
            return None
        if image.mode.startswith("I;16"):
            return image.size, b"".join(bytes([v >> 8] * 3 + [255]) for v in image.getdata())
        if max(image.tag_v2.get(258, (1,))) > 8:
            return None
        if image.mode == "CMYK":
            return image.size, b"".join(bytes([(255 - v) * (255 - k) // 255 for v in (c, m, y)] + [255]) for c, m, y, k in image.getdata())
        if image.mode in ("L", "LA") and image.info.get("icc_profile", b"")[16:20] == b"GRAY":
            grey = to_profile(image.getchannel("L"), image.info["icc_profile"], "sGrey-v4.icc")
            return image.size, (Image.merge("LA", (grey, image.getchannel("A"))) if image.mode == "LA" else grey).convert("RGBA").tobytes()
        if image.mode in ("1", "L", "LA", "P", "RGB", "RGBA", "RGBX"):
            return image.size, image.convert("RGBA").tobytes()
    return None


def without_black_point_compensation(profile):
    return ImageCms.ImageCmsProfile(io.BytesIO(profile[:8] + b"\x02\x40\x00\x00" + profile[12:]))


def lut16_lab_as_v4(profile):
    data = bytearray(profile)
    tables = set()
    for k in range(int.from_bytes(profile[128:132], "big")):
        signature, offset, _ = struct.unpack(">4sII", profile[132 + 12 * k : 144 + 12 * k])
        if profile[20:24] == b"Lab " and signature in (b"A2B0", b"A2B1") and profile[offset : offset + 4] == b"mft2" and offset not in tables:
            tables.add(offset)
            inputs, outputs, points = profile[offset + 8 : offset + 11]
            input_entries, output_entries = struct.unpack(">HH", profile[offset + 48 : offset + 52])
            start = offset + 52 + 2 * input_entries * inputs + 2 * points**inputs * outputs
            for at in range(start, start + 2 * output_entries * outputs, 2):
                data[at : at + 2] = round(int.from_bytes(profile[at : at + 2], "big") * 65280 / 65535).to_bytes(2, "big")
    return bytes(data)


def to_profile(image, profile, target):
    with open(os.path.join(compact, target), "rb") as f:
        output = f.read()
    return ImageCms.profileToProfile(image, without_black_point_compensation(lut16_lab_as_v4(profile)), without_black_point_compensation(output),
                                     renderingIntent=ImageCms.Intent.PERCEPTUAL, outputMode=image.mode, flags=ImageCms.Flags.NOOPTIMIZE)


def write_float_tiff(path, size, bits, photometric, pixels, tags=(), separate=False, tile=None):
    channels = len(pixels[0])
    depth = 1 if separate else channels
    planes = [[pixel[c] for pixel in pixels] for c in range(channels)] if separate else [[v for pixel in pixels for v in pixel]]
    width, height = tile or size
    chunks = [struct.pack(f"<{width * height * depth}{'e' if bits == 16 else 'f'}", *(v for y in range(top, top + height) for v in plane[(y * size[0] + left) * depth:(y * size[0] + left + width) * depth]))
              for plane in planes for top in range(0, size[1], height) for left in range(0, size[0], width)]
    data = b"".join(chunks)
    offsets, counts = list(itertools.accumulate(map(len, chunks), initial=8))[:-1], list(map(len, chunks))
    chunk_tags = [(322, 3, [width]), (323, 3, [height]), (324, 4, offsets), (325, 4, counts)] if tile else [(273, 4, offsets), (278, 4, [height]), (279, 4, counts)]
    entries = sorted([(256, 4, [size[0]]), (257, 4, [size[1]]), (258, 3, [bits] * channels), (262, 3, [photometric]), (277, 3, [channels]), (284, 3, [2 if separate else 1]),
                      (339, 3, [3] * channels)] + chunk_tags + list(tags))
    ifd = 8 + len(data)
    outside = ifd + 6 + 12 * len(entries)
    packed, values = b"", b""
    for tag, kind, value in entries:
        raw = bytes(value) if kind == 7 else struct.pack(f"<{len(value)}{'H' if kind == 3 else 'I'}", *value)
        if len(raw) > 4:
            packed += struct.pack("<HHII", tag, kind, len(value), outside + len(values))
            values += raw + bytes(len(raw) % 2)
        else:
            packed += struct.pack("<HHI", tag, kind, len(value)) + raw.ljust(4, b"\0")
    with open(path, "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", ifd) + data + struct.pack("<H", len(entries)) + packed + bytes(4) + values)


def icc_profile(space, tags):
    start = 132 + 12 * len(tags)
    entries, body = b"", b""
    for signature, data in tags:
        entries += signature + struct.pack(">II", start + len(body), len(data))
        body += data
    return struct.pack(">I", start + len(body)) + bytes(12) + space + b"XYZ " + bytes(12) + b"acsp" + bytes(88) + struct.pack(">I", len(tags)) + entries + body


LINEAR_CURVE = b"para" + bytes(8) + struct.pack(">i", 0x10000)
SRGB_COLORANTS = [(0x6FA2, 0x38F5, 0x0390), (0x6299, 0xB785, 0x18DA), (0x24A0, 0x0F84, 0xB6CF)]
DISPLAY_P3_COLORANTS = [(0x83DF, 0x3DBF, -0x45), (0x4ABF, 0xB137, 0x0AB9), (0x2838, 0x110A, 0xC8B9)]
XYZ_D50_TO_LINEAR_SRGB = [[3.1338561, -1.6168667, -0.4906146], [-0.9787684, 1.9161415, 0.0334540], [0.0719453, -0.2289914, 1.4052427]]


def linear_rgb_profile(colorants):
    return icc_profile(b"RGB ", [(c + b"XYZ", b"XYZ " + bytes(4) + struct.pack(">3i", *xyz)) for c, xyz in zip((b"r", b"g", b"b"), colorants)] + [(c + b"TRC", LINEAR_CURVE) for c in (b"r", b"g", b"b")])


def to_linear(level):
    s = level / 255
    return s / 12.92 if s <= 0.04045 else ((s + 0.055) / 1.055) ** 2.4


def srgb_level(linear):
    x = min(max(linear, 0.0), 1.0)
    return int(255 * (12.92 * x if x <= 0.0031308 else 1.055 * x ** (1 / 2.4) - 0.055) + 0.5)


def display_p3_to_srgb(rgb):
    xyz = [sum(DISPLAY_P3_COLORANTS[c][i] / 65536 * rgb[c] for c in range(3)) for i in range(3)]
    return tuple(srgb_level(sum(row[i] * xyz[i] for i in range(3))) for row in XYZ_D50_TO_LINEAR_SRGB)


def write_png(path, side, row_filter):
    compressor = zlib.compressobj(9)
    row = bytes([row_filter]) + bytes(side * 8)
    parts = [compressor.compress(row) for _ in range(side)]
    parts.append(compressor.flush())
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
        f.write(chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 16, 6, 0, 0, 0)))
        f.write(chunk(b"IDAT", b"".join(parts)))
        f.write(chunk(b"IEND", b""))


source = Image.open(photo).convert("RGB")
shutil.copy(photo, os.path.join(workloads, "photo-1280x720.jpg"))
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440.jpg"), quality=90)
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440-progressive.jpg"), quality=90, progressive=True)
source.resize((1024, 4096), Image.LANCZOS).save(os.path.join(workloads, "tall-1024x4096.jpg"), quality=90)
source.save(os.path.join(workloads, "photo-1280x720.png"))
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440.png"))
shutil.copy(logo, os.path.join(workloads, "logo-1630x466.png"))
Image.open(logo).convert("RGBA").resize((1024, 4096), Image.LANCZOS).save(os.path.join(workloads, "tall-1024x4096-rgba.png"))
source.save(os.path.join(workloads, "photo-1280x720.bmp"))
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440.bmp"))
source.resize((1024, 4096), Image.LANCZOS).save(os.path.join(workloads, "tall-1024x4096.bmp"))

refused_or_profiled = ("rgb24png.bmp", "rgb24rle24.bmp", "pal1huffmsb.bmp", "rgba64.bmp", "rgb24prof2.bmp")
with open(os.path.join(bmpsuite, "bmpsuite.html")) as f:
    rows = re.findall(r"<tr>(.*?)</tr>", f.read(), re.S)
for row in rows:
    files = re.findall(r"<td[^>]*>[gq]/([\w-]+\.bmp)</td>", row)
    references = re.findall(r'<img src="([\w-]+\.png)">', row)
    if files and references and files[0] not in refused_or_profiled:
        reference = Image.open(os.path.join(bmpsuite, "pal8nonsquare-e.png" if files[0] == "pal8nonsquare.bmp" else references[0])).convert("RGBA")
        with open(os.path.join(out, "bmp-reference", files[0] + ".pam"), "wb") as f:
            f.write(pam(reference.size, reference.tobytes()))

source.save(os.path.join(workloads, "photo-1280x720.tiff"))
source.save(os.path.join(workloads, "photo-1280x720-lzw.tiff"), compression="tiff_lzw")
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440-lzw.tiff"), compression="tiff_lzw")
Image.open(logo).convert("RGBA").save(os.path.join(workloads, "logo-1630x466-lzw.tiff"), compression="tiff_lzw")
source.resize((1024, 4096), Image.LANCZOS).save(os.path.join(workloads, "tall-1024x4096-lzw.tiff"), compression="tiff_lzw")
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440-deflate.tiff"), compression="tiff_adobe_deflate")
source.resize((2560, 1440), Image.LANCZOS).save(os.path.join(workloads, "photo-2560x1440-jpeg.tiff"), compression="jpeg")
source.resize((2560, 1440), Image.LANCZOS).convert("1").save(os.path.join(workloads, "photo-2560x1440-g3.tiff"), compression="group3")
source.resize((2560, 1440), Image.LANCZOS).convert("1").save(os.path.join(workloads, "photo-2560x1440-g4.tiff"), compression="group4")
write_float_tiff(os.path.join(workloads, "photo-1280x720-float.tiff"), source.size, 32, 2, [tuple(v / 255 for v in p) for p in source.getdata()])

tiffs = os.path.join(out, "tiff")
small = source.resize((64, 48), Image.LANCZOS)
translucent = Image.open(logo).convert("RGBA").resize((64, 48), Image.LANCZOS)
tiff_images = {
    "rgb": small,
    "rgba": translucent,
    "rgbx": small.convert("RGBX"),
    "grey": small.convert("L"),
    "grey-alpha": translucent.convert("LA"),
    "grey16": Image.frombytes("I;16", small.size, b"".join(struct.pack("<H", v << 8 | v ^ 0x5A) for v in small.convert("L").tobytes())),
    "palette": small.quantize(256),
    "bilevel": small.convert("1"),
    "cmyk": small.convert("CMYK"),
    "ycbcr": small.convert("YCbCr"),
    "lab": Image.frombytes("LAB", small.size, small.tobytes()),
}
for name, image in tiff_images.items():
    image.save(os.path.join(tiffs, f"pillow-{name}.tiff"))
    for compression in ("tiff_lzw", "packbits", "tiff_adobe_deflate") + (("jpeg",) if name in ("rgb", "grey") else ()) + (("tiff_ccitt", "tiff_raw_16", "group3", "group4") if name == "bilevel" else ()):
        image.save(os.path.join(tiffs, f"pillow-{name}-{compression}.tiff"), compression=compression)
small_pixels = [tuple(v / 255 for v in p) for p in small.getdata()]
translucent_pixels = list(translucent.getdata())
float_images = {
    "float-rgb": (32, 2, small_pixels, (), small),
    "float16-rgb": (16, 2, small_pixels, (), small),
    "float-rgba-linear-srgb": (32, 2, [tuple(to_linear(v) for v in p[:3]) + (p[3] / 255,) for p in translucent_pixels], [(338, 3, [2]), (34675, 7, linear_rgb_profile(SRGB_COLORANTS))], translucent),
    "float-rgba-associated": (32, 2, [tuple(v / 255 * p[3] / 255 for v in p[:3]) + (p[3] / 255,) for p in translucent_pixels], [(338, 3, [1])], translucent),
    "float-grey-linear": (32, 1, [(to_linear(v),) for v in small.convert("L").getdata()], [(34675, 7, icc_profile(b"GRAY", [(b"kTRC", LINEAR_CURVE)]))], small.convert("L")),
    "float-rgb-linear-display-p3": (32, 2, small_pixels, [(34675, 7, linear_rgb_profile(DISPLAY_P3_COLORANTS))], Image.frombytes("RGB", small.size, b"".join(bytes(display_p3_to_srgb(p)) for p in small_pixels))),
}
layouts = {"": (False, None), "-separate": (True, None), "-separate-tiled": (True, (16, 16))}
for name, (bits, photometric, pixels, tags, _) in float_images.items():
    for suffix, layout in layouts.items():
        write_float_tiff(os.path.join(tiffs, f"{name}{suffix}.tiff"), small.size, bits, photometric, pixels, tags, *layout)
untiled = [("big-endian", ["-B"]), ("rows1", ["-r", "1"])]
structures = [("tiled", ["-t", "-w", "16", "-l", "16"])] + untiled
predictor = ("lzw-predictor", ["-c", "lzw:2"])
separate = ("separate", ["-p", "separate"])
deflate = [("zip-predictor", ["-c", "zip:2"]), ("zip-separate", ["-c", "zip", "-p", "separate"])]
jpeg = [("jpeg-rows16", ["-c", "jpeg", "-r", "16"]), ("jpeg-tiled", ["-c", "jpeg", "-t", "-w", "16", "-l", "16"])]
fax = [("g3", ["-c", "g3"]), ("g3-2d-fill", ["-c", "g3:2d:fill"]), ("g3-2d-rows1", ["-c", "g3:2d", "-r", "1"]), ("g4", ["-c", "g4"]), ("g4-lsb2msb", ["-c", "g4", "-f", "lsb2msb"]),
       ("g4-tiled", ["-c", "g4", "-t", "-w", "16", "-l", "16"])]
floats = [("lzw-predictor", ["-c", "lzw:3"]), ("zip-predictor", ["-c", "zip:3"]), ("zip", ["-c", "zip"])]
variants = {"rgb": [predictor, separate] + deflate + jpeg + structures, "rgba": [predictor, separate] + deflate + structures, "grey": [predictor] + jpeg + structures,
            "grey16": [predictor] + structures, "bilevel": fax + structures}
variants.update({name: floats + structures for name in float_images})
variants.update({name + "-separate": floats + untiled for name in float_images})
for name, chosen in variants.items():
    origin = os.path.join(tiffs, f"{name}.tiff" if name.startswith("float") else f"pillow-{name}.tiff")
    for variant, options in chosen:
        subprocess.run([tiffcp, *options, origin, os.path.join(tiffs, f"tiffcp-{name}-{variant}.tiff")], check=True)
for name in sorted(os.listdir(tiffs)):
    try:
        reference = tiff_reference(os.path.join(tiffs, name))
    except (OSError, ValueError):
        reference = None
    if reference:
        with open(os.path.join(out, "tiff-reference", name + ".pam"), "wb") as f:
            f.write(pam(*reference))
for name, (*_, expected) in float_images.items():
    for origin in (name + suffix for suffix in layouts):
        for fixture in [f"{origin}.tiff"] + [f"tiffcp-{origin}-{variant}.tiff" for variant, _ in variants.get(origin, [])]:
            with open(os.path.join(out, "tiff-reference", fixture + ".pam"), "wb") as f:
                f.write(pam(expected.size, expected.convert("RGBA").tobytes()))
rng = random.Random(20261202)
for bits in (32, 16):
    noise = [tuple(rng.uniform(-0.5, 1.5) for _ in range(4)) for _ in range(1024 * 1024)]
    for directory, suffix in [(os.path.join(out, "calibration"), ""), (work, "-separate")]:
        write_float_tiff(os.path.join(directory, f"worst-tiff-float{bits}-linear-display-p3-rgba{suffix}-1024x1024.tiff"), (1024, 1024), bits, 2, noise,
                         [(338, 3, [1]), (34675, 7, linear_rgb_profile(DISPLAY_P3_COLORANTS))], *layouts[suffix])
write_float_tiff(os.path.join(work, "flat-float32-linear-display-p3-rgba-2048x2048.tiff"), (2048, 2048), 32, 2, [(0.5, 0.25, 0.125, 0.75)] * (2048 * 2048),
                 [(338, 3, [1]), (34675, 7, linear_rgb_profile(DISPLAY_P3_COLORANTS))])

big = source.resize((16384, 16384), Image.BICUBIC)
big.save(os.path.join(largest, "largest-16384x16384.jpg"), quality=90)
big.save(os.path.join(largest, "largest-16384x16384-progressive.jpg"), quality=90, progressive=True)
source.resize((16383, 16383), Image.BICUBIC).save(os.path.join(work, "largest-16383x16383.ppm"))
source.resize((8192, 8192), Image.BICUBIC).save(os.path.join(work, "largest-8192x8192.ppm"))
write_png(os.path.join(largest, "largest-16384x16384-rgba16-paeth.png"), 16384, 4)
write_png(os.path.join(largest, "largest-16384x16384-rgba16.png"), 16384, 0)
write_png(os.path.join(largest, "paeth-8192x8192-rgba16.png"), 8192, 4)
write_png(os.path.join(largest, "paeth-4096x4096-rgba16.png"), 4096, 4)

wallpaper = source.resize((4320, 4320), Image.LANCZOS)
wallpaper.save(os.path.join(prepare, "photo-4320x4320.jpg"), quality=90)
wallpaper.save(os.path.join(prepare, "photo-4320x4320.png"))
Image.frombytes("RGB", (4320, 4320), random.Random(20261208).randbytes(4320 * 4320 * 3)).save(os.path.join(prepare, "noise-4320x4320.jpg"), quality=90)
source.resize((4032, 3024), Image.LANCZOS).save(os.path.join(prepare, "photo-4032x3024-progressive.jpg"), quality=90, progressive=True)
screen = Image.new("RGBA", (5120, 2880), (246, 246, 248, 255))
draw = ImageDraw.Draw(screen)
for y in range(60, 2840, 30):
    for x in range(80, 5000, 70):
        draw.rectangle((x, y, x + 20 + (x * 7 + y) % 40, y + 14), fill=(30, 30, 40, 255))
screen.save(os.path.join(prepare, "screenshot-5120x2880.png"))
window = Image.new("RGBA", (5120, 2880), (0, 0, 0, 0))
ImageDraw.Draw(window).rectangle((140, 140, 4980, 2740), fill=(0, 0, 0, 96))
window.paste(screen.crop((0, 0, 4800, 2560)), (160, 160))
window.save(os.path.join(prepare, "window-alpha-5120x2880.png"))

write_gradient_png("png-gradient-16384x16.png", 16384, 16)
write_gradient_png("png-gradient-16x16384.png", 16, 16384)
write_gradient_png("png-gradient-8641x3.png", 8641, 3)
with open(icc, "rb") as f:
    write_gradient_png("png-gradient-37x23-iccp.png", 37, 23, [(b"iCCP", b"ICC Profile\0\0" + zlib.compress(f.read()))])

stills = {}
for still in ["test.webp", "small_31x13.webp"]:
    with open(os.path.join(out, "webp", still), "rb") as f:
        stills[still] = f.read()
profile = bytes(i % 256 for i in range(1001))
payload = bytes(255 - i for i in range(101))
write_webp("webp-iccp-exif.webp", [vp8x(0x28, 128, 128), riff_chunk(b"ICCP", profile), stills["test.webp"][12:], riff_chunk(b"EXIF", payload)])
write_webp("webp-iccp-exif-without-flags.webp", [vp8x(0, 128, 128), riff_chunk(b"ICCP", profile), stills["test.webp"][12:], riff_chunk(b"EXIF", payload)])
animation("webp-animation-160x150.webp", 160, 150, [((16, 8), (128, 128), stills["test.webp"]), ((0, 0), (31, 13), stills["small_31x13.webp"])])
animation("webp-animation-37x13.webp", 37, 13, [((2, 0), (31, 13), stills["small_31x13.webp"])])

conformance = []
with open(os.path.join(out, "libwebp_tests.md5")) as f:
    for line in f:
        base, extension = os.path.splitext(line.split()[1])
        if extension in (".pam", ".ppm") and base not in conformance:
            conformance.append(base)
for k in range(0, len(conformance), 4):
    group = []
    for file in conformance[k : k + 4]:
        path = os.path.join(out, "webp", file)
        with open(path, "rb") as f:
            group.append((Image.open(path).size, image_chunks(f.read())))
    placed = list(zip([(0, 0), (2, 0), (0, 2), (4, 4)], [0, 1, 2, 3], [100, 0, 10, 1000], group))
    width = max(x + w for (x, _), _, _, ((w, _), _) in placed)
    height = max(y + h for (_, y), _, _, ((_, h), _) in placed)
    frames = [(offset, size, flags, duration, payload) for offset, flags, duration, (size, payload) in placed]
    webp_animation(f"webp-animation-conformance-{k // 4 + 1:02}.webp", width + width % 2, height + height % 2, 3, frames)

animations = os.path.join(out, "animations")
small = source.resize((480, 270), Image.LANCZOS)
fading = [Image.blend(small, small.transpose(Image.FLIP_LEFT_RIGHT), k / 20).convert("RGBA") for k in range(20)]
fading[0].save(os.path.join(animations, "photo-480x270.webp"), save_all=True, append_images=fading[1:], duration=50, loop=0, quality=80)
turning = [source.resize((1920, 1080), Image.LANCZOS).rotate(k, resample=Image.BICUBIC).convert("RGBA") for k in range(5)]
turning[0].save(os.path.join(animations, "photo-1920x1080-lossless.webp"), save_all=True, append_images=turning[1:], duration=100, loop=0, lossless=True)
square = [source.resize((1920, 1920), Image.LANCZOS).rotate(k * 3, resample=Image.BICUBIC).convert("RGBA") for k in range(4)]
square[0].save(os.path.join(animations, "photo-1920x1920.webp"), save_all=True, append_images=square[1:], duration=40, loop=2, quality=75)
mark = Image.open(logo).convert("RGBA")
moving = [Image.new("RGBA", mark.size) for _ in range(10)]
for k, frame in enumerate(moving):
    frame.paste(mark.resize((mark.width // 2, mark.height // 2)), (k * 80, k * 20))
moving[0].save(os.path.join(animations, "logo-1630x466-alpha.webp"), save_all=True, append_images=moving[1:], duration=[0, 10, 20, 100] * 2 + [5, 7], loop=0, quality=90)


def profile_tags(profile):
    tags = {}
    for k in range(int.from_bytes(profile[128:132], "big")):
        signature, offset, size = struct.unpack(">4sII", profile[132 + 12 * k : 144 + 12 * k])
        tags[signature] = profile[offset : offset + size]
    return tags


def colorant_matrix(profile):
    tags = profile_tags(profile)
    return [[struct.unpack(">i", tags[c + b"XYZ"][8 + 4 * i : 12 + 4 * i])[0] / 65536 for c in (b"r", b"g", b"b")] for i in range(3)]


def inverse3(m):
    cofactor = lambda i, j: m[(i + 1) % 3][(j + 1) % 3] * m[(i + 2) % 3][(j + 2) % 3] - m[(i + 1) % 3][(j + 2) % 3] * m[(i + 2) % 3][(j + 1) % 3]
    determinant = sum(m[0][j] * cofactor(0, j) for j in range(3))
    return [[cofactor(j, i) / determinant for j in range(3)] for i in range(3)]


def srgb_encoded(linear):
    magnitude = abs(linear)
    encoded = 12.92 * magnitude if magnitude <= 0.0031308 else 1.055 * magnitude ** (1 / 2.4) - 0.055
    return encoded if linear >= 0 else -encoded


def target_of(profile, srgb):
    if profile[16:20] == b"GRAY":
        return "grey"
    tags = profile_tags(profile)
    if b"A2B0" in tags or b"A2B1" in tags:
        return "any"
    to_xyz, from_xyz = colorant_matrix(profile), inverse3(colorant_matrix(srgb))
    for corner in [(1, 0, 0), (0, 1, 0), (0, 0, 1), (0, 1, 1), (1, 0, 1), (1, 1, 0)]:
        xyz = [sum(row[c] * corner[c] for c in range(3)) for row in to_xyz]
        if any(not -0.5 / 255 <= srgb_encoded(sum(row[c] * xyz[c] for c in range(3))) <= 1 + 0.5 / 255 for row in from_xyz):
            return "p3"
    return "srgb"


colours = os.path.join(out, "colour")
with open(os.path.join(compact, "sRGB-v4.icc"), "rb") as f:
    srgb_v4 = f.read()
chart = Image.frombytes("HSV", (64, 48), bytes(v for y in range(48) for x in range(64) for v in (x * 4, 255 - (y % 24) * 8, 255 if y < 24 else 255 - (y - 24) * 8))).convert("RGB")
translucent_chart = chart.copy()
translucent_chart.putalpha(Image.linear_gradient("L").resize(chart.size))
skcms_profiles = os.path.join("JuicyPixels-sandbox", "guest", "skcms", "profiles")
rgb_profiles = [os.path.join(compact, f"{name}.icc") for name in ("AdobeCompat-v4", "ProPhoto-v4", "ProPhoto-v2-micro", "Rec2020-v4", "DCI-P3-v4", "WideGamutCompat-v4", "Rec709-v4",
                                                                  "Rec601NTSC-v4", "AppleCompat-v4", "ColorMatchCompat-v4", "scRGB-v2", "sRGB-v4", "DisplayP3-v4")]
rgb_profiles += [os.path.join(skcms_profiles, name) for name in ("misc/AdobeRGB.icc", "misc/Generic_RGB_Gamma_18.icc", "misc/HD_709.icc", "mobile/iPhone7p.icc", "mobile/Display_P3_LUT.icc",
                                                                 "mobile/sRGB_LUT.icc", "color.org/sRGB_v4_ICC_preference.icc", "misc/Phase_One_P25.icc")] + [icc]
grey_profiles = [os.path.join(compact, "sGrey-v4.icc")] + [os.path.join(skcms_profiles, name) for name in ("misc/Gray_Gamma_22.icc", "misc/Dot_Gain_20_Grayscale.icc")]
rgb_outputs = [("srgb", "sRGB-v4.icc"), ("p3", "DisplayP3-v4.icc")]
for path, image, formats, outputs in [(path, chart, ("png", "jpg", "webp", "tiff"), rgb_outputs) for path in rgb_profiles] + [(rgb_profiles[0], translucent_chart, ("png",), rgb_outputs)] + \
        [(path, chart.convert("L"), ("png", "jpg", "tiff"), [("grey", "sGrey-v4.icc")]) for path in grey_profiles]:
    with open(path, "rb") as f:
        profile = f.read()
    for extension in formats:
        name = f"colour-{os.path.splitext(os.path.basename(path))[0]}-{image.mode.lower()}-to-{target_of(profile, srgb_v4)}.{extension}"
        image.save(os.path.join(colours, name), icc_profile=profile, quality=95, lossless=True)
        with Image.open(os.path.join(colours, name)) as written:
            decoded = written.convert(image.mode)
        for label, output in outputs:
            converted = to_profile(decoded.convert("L" if image.mode == "L" else "RGB"), profile, output)
            if image.mode == "RGBA":
                converted.putalpha(decoded.getchannel("A"))
            with open(os.path.join(out, "colour-reference", f"{name}.{label}.pam"), "wb") as f:
                f.write(pam(converted.size, converted.convert("RGBA").tobytes()))

with open(os.path.join(skcms_profiles, "color.org", "sRGB_v4_ICC_preference.icc"), "rb") as f:
    lut_profile = f.read()
flashes = [Image.new("RGB", (1024, 1024), (255 * (k % 2),) * 3) for k in range(4)]
flashes[0].save(os.path.join(animations, "flat-lut-profile-1024x1024.webp"), save_all=True, append_images=flashes[1:], duration=100, loop=0, lossless=True, icc_profile=lut_profile)
