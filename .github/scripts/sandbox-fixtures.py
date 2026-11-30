import os
import shutil
import struct
import sys
import zlib

from PIL import Image

photo, logo, icc, out, work = sys.argv[1:]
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


def animation(name, width, height, frames):
    anmf = [riff_chunk(b"ANMF", le(3, x // 2) + le(3, y // 2) + le(3, w - 1) + le(3, h - 1) + le(3, 100) + b"\0" + still[12:]) for (x, y), (w, h), still in frames]
    write_webp(name, [vp8x(0x12, width, height), riff_chunk(b"ANIM", le(4, 0) + le(2, 0))] + anmf)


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
