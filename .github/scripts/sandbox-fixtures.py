import os
import re
import shutil
import struct
import subprocess
import sys
import zlib

from PIL import Image

photo, logo, icc, bmpsuite, tiffcp, out, work = sys.argv[1:]
workloads = os.path.join(out, "workloads")
largest = os.path.join(out, "largest")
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
        if image.info.get("compression") not in ("raw", "tiff_lzw", "packbits"):
            return None
        if image.mode.startswith("I;16"):
            return image.size, b"".join(bytes([v >> 8] * 3 + [255]) for v in image.getdata())
        if max(image.tag_v2.get(258, (1,))) > 8:
            return None
        if image.mode == "CMYK":
            return image.size, b"".join(bytes([(255 - v) * (255 - k) // 255 for v in (c, m, y)] + [255]) for c, m, y, k in image.getdata())
        if image.mode in ("1", "L", "LA", "P", "RGB", "RGBA", "RGBX"):
            return image.size, image.convert("RGBA").tobytes()
    return None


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
    for compression in ("tiff_lzw", "packbits", "tiff_adobe_deflate"):
        image.save(os.path.join(tiffs, f"pillow-{name}-{compression}.tiff"), compression=compression)
structures = [("tiled", ["-t", "-w", "16", "-l", "16"]), ("big-endian", ["-B"]), ("rows1", ["-r", "1"])]
predictor = ("lzw-predictor", ["-c", "lzw:2"])
separate = ("separate", ["-p", "separate"])
variants = {"rgb": [predictor, separate], "rgba": [predictor, separate], "grey": [predictor], "grey16": [predictor], "bilevel": []}
for name, extra in variants.items():
    for variant, options in extra + structures:
        subprocess.run([tiffcp, *options, os.path.join(tiffs, f"pillow-{name}.tiff"), os.path.join(tiffs, f"tiffcp-{name}-{variant}.tiff")], check=True)
for name in sorted(os.listdir(tiffs)):
    try:
        reference = tiff_reference(os.path.join(tiffs, name))
    except (OSError, ValueError):
        reference = None
    if reference:
        with open(os.path.join(out, "tiff-reference", name + ".pam"), "wb") as f:
            f.write(pam(*reference))

big = source.resize((16384, 16384), Image.BICUBIC)
big.save(os.path.join(largest, "largest-16384x16384.jpg"), quality=90)
big.save(os.path.join(largest, "largest-16384x16384-progressive.jpg"), quality=90, progressive=True)
source.resize((16383, 16383), Image.BICUBIC).save(os.path.join(work, "largest-16383x16383.ppm"))
source.resize((8192, 8192), Image.BICUBIC).save(os.path.join(work, "largest-8192x8192.ppm"))
write_png(os.path.join(largest, "largest-16384x16384-rgba16-paeth.png"), 16384, 4)
write_png(os.path.join(largest, "largest-16384x16384-rgba16.png"), 16384, 0)
write_png(os.path.join(largest, "paeth-8192x8192-rgba16.png"), 8192, 4)
write_png(os.path.join(largest, "paeth-4096x4096-rgba16.png"), 4096, 4)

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
