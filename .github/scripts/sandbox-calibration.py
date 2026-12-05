import itertools
import os
import random
import struct
import sys
import zlib

from PIL import Image

work, calibration = sys.argv[1:]
rng = random.Random(20261127)
ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def paeth_rows(width, height, pixel_bits, zero):
    row_bytes = (width * pixel_bits + 7) // 8
    return [bytes([4]) + (bytes(row_bytes) if zero else rng.randbytes(row_bytes)) for _ in range(height)]


def write_png(name, width, height, depth, color_type, pixel_bits, interlaced=False, extra=(), idat_bytes=None, zero=False):
    if interlaced:
        rows = []
        for x0, y0, dx, dy in ADAM7:
            w, h = (width - x0 + dx - 1) // dx, (height - y0 + dy - 1) // dy
            if w > 0 and h > 0:
                rows += paeth_rows(w, h, pixel_bits, zero)
    else:
        rows = paeth_rows(width, height, pixel_bits, zero)
    data = zlib.compress(b"".join(rows), 6)
    step = idat_bytes or len(data)
    with open(os.path.join(calibration, name), "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n")
        f.write(chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, depth, color_type, 0, 0, 1 if interlaced else 0)))
        for kind, body in extra:
            f.write(chunk(kind, body))
        for i in range(0, len(data), step):
            f.write(chunk(b"IDAT", data[i : i + step]))
        f.write(chunk(b"IEND", b""))


def write_bmp(name, width, height, bit_count, compression, table, pixels):
    info = struct.pack("<IiiHHIIiiII", 40, width, height, 1, bit_count, compression, len(pixels), 0, 0, 0, 0)
    offset = 14 + len(info) + len(table)
    with open(os.path.join(calibration, name), "wb") as f:
        f.write(b"BM" + struct.pack("<IHHI", offset + len(pixels), 0, 0, offset) + info + table + pixels)


def rle(codes_per_row, rows, code):
    return b"".join(b"".join(code() for _ in range(codes_per_row)) + b"\0\0" for _ in range(rows)) + b"\0\1"


def write_tiff(name, width, height, bits, photometric, chunks, tags=(), tiled=False):
    sizes = list(map(len, chunks))
    tags = sorted([(256, 4, [width]), (257, 4, [height]), (258, 3, bits), (262, 3, [photometric]), (277, 3, [len(bits)]),
                   (324 if tiled else 273, 4, list(itertools.accumulate(sizes, initial=8))[:-1]), (325 if tiled else 279, 4, sizes)] + list(tags))
    ifd = 8 + sum(map(len, chunks))
    outside = ifd + 6 + 12 * len(tags)
    entries, values = b"", b""
    for tag, kind, numbers in tags:
        data = struct.pack(f"<{len(numbers)}{'H' if kind == 3 else 'I'}", *numbers)
        if len(data) > 4:
            entries += struct.pack("<HHII", tag, kind, len(numbers), outside + len(values))
            values += data
        else:
            entries += struct.pack("<HHI", tag, kind, len(numbers)) + data.ljust(4, b"\0")
    with open(os.path.join(calibration, name), "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", ifd) + b"".join(chunks) + struct.pack("<H", len(tags)) + entries + b"\0\0\0\0" + values)


def sgilog_literals(planes):
    return b"".join(bytes([len(part)]) + part for plane in planes for part in (plane[i : i + 127] for i in range(0, len(plane), 127)))


def sgilog_runs(values, width):
    return b"".join(bytes([count + 126, value]) for value in values for count in [129] * (width // 129) + [width % 129])


def write_netpbm(name, width, height, channels, flat=False):
    with open(os.path.join(work, name), "wb") as f:
        f.write(b"P6" if channels == 3 else b"P5")
        f.write(f"\n{width} {height}\n255\n".encode())
        f.write(bytes([128]) * (width * height * channels) if flat else rng.randbytes(width * height * channels))


def write_scans(name, components):
    lines = [" ".join(map(str, range(components))) + ": 0 0 0 10;"]
    lines += [" ".join(map(str, range(components))) + f": 0 0 {a} {a - 1};" for a in range(10, 0, -1)]
    for c in range(components):
        lines.append(f"{c}: 1 63 0 10;")
        lines += [f"{c}: 1 63 {a} {a - 1};" for a in range(10, 0, -1)]
    with open(os.path.join(work, name), "w") as f:
        f.write("\n".join(lines) + "\n")


write_png("worst-png-rgba16-paeth-1024x1024.png", 1024, 1024, 16, 6, 64)
write_png("worst-png-rgba16-adam7-1024x1024.png", 1024, 1024, 16, 6, 64, interlaced=True)
write_png("worst-png-rgba16-paeth-1x16384.png", 1, 16384, 16, 6, 64)
write_png("worst-png-rgba16-paeth-16384x1.png", 16384, 1, 16, 6, 64)
write_png("worst-png-rgba8-idat1-256x256.png", 256, 256, 8, 6, 32, idat_bytes=1)
write_png("worst-png-palette-trns-1024x1024.png", 1024, 1024, 8, 3, 8, extra=[(b"PLTE", rng.randbytes(768)), (b"tRNS", rng.randbytes(256))])
write_png("worst-png-grey1-adam7-4096x4096.png", 4096, 4096, 1, 0, 1, interlaced=True)
write_png("worst-png-grey1-adam7-zero-4096x4096.png", 4096, 4096, 1, 0, 1, interlaced=True, zero=True)
write_png("worst-png-rgba16-adam7-zero-2048x2048.png", 2048, 2048, 16, 6, 64, interlaced=True, zero=True)
write_png("worst-png-rgba16-paeth-zero-2048x2048.png", 2048, 2048, 16, 6, 64, zero=True)
write_png("worst-png-palette-trns-zero-2048x2048.png", 2048, 2048, 8, 3, 8, extra=[(b"PLTE", rng.randbytes(768)), (b"tRNS", rng.randbytes(256))], zero=True)

write_netpbm("noise-1024x1024.ppm", 1024, 1024, 3)
write_netpbm("noise-8x16384.ppm", 8, 16384, 3)
write_netpbm("noise-16384x8.ppm", 16384, 8, 3)
write_netpbm("noise-1024x1024.pgm", 1024, 1024, 1)
write_netpbm("flat-1024x1024.ppm", 1024, 1024, 3, flat=True)
Image.frombytes("CMYK", (1024, 1024), rng.randbytes(1024 * 1024 * 4)).save(os.path.join(work, "noise-cmyk-1024x1024.jpg"), quality=100, subsampling=0)
Image.frombytes("CMYK", (1024, 1024), bytes([128]) * (1024 * 1024 * 4)).save(os.path.join(work, "flat-cmyk-1024x1024.jpg"), quality=100, subsampling=0)
Image.frombytes("RGBA", (1024, 1024), bytes([128]) * (1024 * 1024 * 4)).save(os.path.join(work, "flat-rgba-1024x1024.png"))
write_scans("refine-3.txt", 3)
write_scans("refine-4.txt", 4)
with open(os.path.join(work, "scans-64-grey.txt"), "w") as f:
    f.write("0: 0 0 0 0;\n" + "".join(f"0: {k} {k} 0 0;\n" for k in range(1, 64)))

for width, height, name in [(1024, 1024, "1024x1024"), (1, 16383, "1x16383"), (16383, 1, "16383x1")]:
    Image.frombytes("RGBA", (width, height), rng.randbytes(width * height * 4)).save(os.path.join(work, f"noise-rgba-{name}.png"))

write_bmp("worst-bmp-bitfields16-1bit-1024x1024.bmp", 1024, 1024, 16, 6, struct.pack("<4I", 1, 2, 4, 8), rng.randbytes(1024 * 1024 * 2))
write_bmp("worst-bmp-pal1-4096x4096.bmp", 4096, 4096, 1, 0, rng.randbytes(8), rng.randbytes(4096 * 4096 // 8))
write_bmp("worst-bmp-rle4-runs-1024x1024.bmp", 1024, 1024, 4, 2, rng.randbytes(64), rle(1024, 1024, lambda: bytes([1, rng.randrange(256)])))
write_bmp("worst-bmp-rle8-runs-1024x1024.bmp", 1024, 1024, 8, 1, rng.randbytes(1024), rle(1024, 1024, lambda: bytes([1, rng.randrange(256)])))
write_bmp("worst-bmp-rle8-literals-1024x1024.bmp", 1024, 1024, 8, 1, rng.randbytes(1024), rle(341, 1024, lambda: b"\0\3" + rng.randbytes(3) + b"\0"))
write_bmp("worst-bmp-rle8-deltas-1024x1024.bmp", 1024, 1024, 8, 1, rng.randbytes(1024), rle(1024, 1024, lambda: b"\0\2\1\0"))
for width, height in [(1, 16383), (16383, 1)]:
    write_bmp(f"worst-bmp-rgb24-{width}x{height}.bmp", width, height, 24, 0, b"", rng.randbytes((width * 3 + 3) // 4 * 4 * height))

write_tiff("worst-tiff-rows1-rgb-1x16383.tiff", 1, 16383, [8, 8, 8], 2, [rng.randbytes(3) for _ in range(16383)], [(278, 3, [1])])
write_tiff("worst-tiff-rgb-16383x1.tiff", 16383, 1, [8, 8, 8], 2, [rng.randbytes(16383 * 3)])
write_tiff("worst-tiff-tiles16-bilevel-4096x4096.tiff", 4096, 4096, [1], 1, [rng.randbytes(32) for _ in range(256 * 256)], [(322, 3, [16]), (323, 3, [16])], tiled=True)
write_tiff("worst-tiff-packbits-runs-rgba-1024x1024.tiff", 1024, 1024, [8, 8, 8, 8], 2, [b"".join(bytes([0x81, rng.randrange(256)]) for _ in range(32 * 1024))], [(259, 3, [32773]), (338, 3, [2])])
write_tiff("worst-tiff-packbits-literals-rgba-1024x1024.tiff", 1024, 1024, [8, 8, 8, 8], 2, [b"".join(b"\x7f" + rng.randbytes(128) for _ in range(32 * 1024))], [(259, 3, [32773]), (338, 3, [2])])
write_tiff("worst-tiff-separate-rgba16-1024x1024.tiff", 1024, 1024, [16] * 4, 2, [rng.randbytes(1024 * 1024 * 2) for _ in range(4)], [(284, 3, [2]), (338, 3, [2])])
write_tiff("worst-tiff-palette1-4096x4096.tiff", 4096, 4096, [1], 3, [rng.randbytes(4096 * 4096 // 8)], [(320, 3, [rng.randrange(65536) for _ in range(6)])])
write_tiff("worst-tiff-ycbcr44-1024x1024.tiff", 1024, 1024, [8, 8, 8], 6, [rng.randbytes(1024 * 1024 // 16 * 18)], [(530, 3, [4, 4])])
write_tiff("worst-tiff-cmyk-1024x1024.tiff", 1024, 1024, [8] * 4, 5, [rng.randbytes(1024 * 1024 * 4)])
write_tiff("worst-tiff-cielab16-1024x1024.tiff", 1024, 1024, [16] * 3, 8, [rng.randbytes(1024 * 1024 * 6)])
Image.frombytes("RGB", (1024, 1024), rng.randbytes(1024 * 1024 * 3)).save(os.path.join(calibration, "worst-tiff-lzw-noise-rgb-1024x1024.tiff"), compression="tiff_lzw")
Image.new("RGBA", (2048, 2048)).save(os.path.join(calibration, "worst-tiff-lzw-zero-rgba-2048x2048.tiff"), compression="tiff_lzw")
Image.frombytes("RGB", (1024, 1024), rng.randbytes(1024 * 1024 * 3)).save(os.path.join(calibration, "worst-tiff-deflate-noise-rgb-1024x1024.tiff"), compression="tiff_adobe_deflate")
Image.new("RGBA", (2048, 2048)).save(os.path.join(calibration, "worst-tiff-deflate-zero-rgba-2048x2048.tiff"), compression="tiff_adobe_deflate")
checker = Image.frombytes("1", (4096, 4096), b"".join(bytes([0x55 if y % 2 else 0xAA]) * 512 for y in range(4096)))
white = Image.new("1", (4096, 4096), 1)
for compression, name in [("tiff_ccitt", "ccitt-rle"), ("tiff_raw_16", "ccitt-rlew"), ("group3", "g3"), ("group4", "g4")]:
    checker.save(os.path.join(calibration, f"worst-tiff-{name}-checker-4096x4096.tiff"), compression=compression)
    white.save(os.path.join(calibration, f"worst-tiff-{name}-flat-4096x4096.tiff"), compression=compression)
checker.save(os.path.join(work, "checker-4096x4096.tiff"))
Image.frombytes("1", (16383, 1), bytes([0x55]) * 2048).save(os.path.join(calibration, "worst-tiff-g4-checker-16383x1.tiff"), compression="group4")
Image.frombytes("1", (1, 16383), bytes([0x80, 0]) * 8191 + bytes([0x80])).save(os.path.join(work, "column-1x16383.tiff"))
write_tiff("worst-tiff-next-runs1-1024x1024.tiff", 1024, 1024, [2], 1, [bytes([0x81, 0xC1] * 512) * 1024], [(259, 3, [32766])])
write_tiff("worst-tiff-next-flat-1024x1024.tiff", 1024, 1024, [2], 1, [bytes([0xBF] * 16 + [0x90]) * 1024], [(259, 3, [32766])])
for name, photometric, samples, flat in [("logluv", 32845, 3, [0x3E, 0x00, 0x80, 0x80]), ("logl", 32844, 1, [0x3E, 0x00])]:
    tags = [(259, 3, [34676]), (339, 3, [3] * samples)]
    write_tiff(f"worst-tiff-sgilog-{name}-noise-1024x1024.tiff", 1024, 1024, [32] * samples, photometric,
               [b"".join(sgilog_literals([rng.randbytes(1024) for _ in flat]) for _ in range(1024))], tags)
    write_tiff(f"worst-tiff-sgilog-{name}-flat-1024x1024.tiff", 1024, 1024, [32] * samples, photometric, [sgilog_runs(flat, 1024) * 1024], tags)
write_tiff("worst-tiff-sgilog24-noise-1024x1024.tiff", 1024, 1024, [32] * 3, 32845, [rng.randbytes(1024 * 1024 * 3)], [(259, 3, [34677]), (339, 3, [3] * 3)])

with open(os.path.join("JuicyPixels-sandbox", "guest", "skcms", "profiles", "color.org", "sRGB_v4_ICC_preference.icc"), "rb") as f:
    lut_profile = f.read()
write_png("worst-png-rgb8-paeth-zero-lut-profile-2048x2048.png", 2048, 2048, 8, 2, 24, extra=[(b"iCCP", b"sRGB v4 preference\0\0" + zlib.compress(lut_profile))], zero=True)
flat = Image.new("RGB", (2048, 2048))
flat.save(os.path.join(calibration, "worst-jpeg-flat-lut-profile-2048x2048.jpg"), quality=100, subsampling=0, icc_profile=lut_profile)
flat.save(os.path.join(calibration, "worst-webp-lossless-flat-lut-profile-2048x2048.webp"), lossless=True, icc_profile=lut_profile)
flat.save(os.path.join(calibration, "worst-tiff-deflate-zero-lut-profile-2048x2048.tiff"), compression="tiff_adobe_deflate", icc_profile=lut_profile)
