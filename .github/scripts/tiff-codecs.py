import lzma
import os
import struct
import sys
import zlib

WIDTH, HEIGHT = 8, 2
out = sys.argv[1]


def write_tiff(name, compression, photometric, bits, data, sample_format=1):
    padded = data + bytes(len(data) % 2)
    tags = [(256, 3, [WIDTH]), (257, 3, [HEIGHT]), (258, 3, bits), (259, 3, [compression]), (262, 3, [photometric]), (273, 4, [8]), (277, 3, [len(bits)]),
            (278, 3, [HEIGHT]), (279, 4, [len(data)]), (339, 3, [sample_format] * len(bits))]
    ifd = 8 + len(padded)
    outside = ifd + 2 + 12 * len(tags) + 4
    entries, values = b"", b""
    for tag, kind, numbers in tags:
        raw = struct.pack(f"<{len(numbers)}{'H' if kind == 3 else 'I'}", *numbers)
        entries += struct.pack("<HHI", tag, kind, len(numbers)) + (raw.ljust(4, b"\0") if len(raw) <= 4 else struct.pack("<I", outside + len(values)))
        values += raw if len(raw) > 4 else b""
    with open(os.path.join(out, name), "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", ifd) + padded + struct.pack("<H", len(tags)) + entries + bytes(4) + values)


def two_bit(levels):
    return bytes(levels[i] << 6 | levels[i + 1] << 4 | levels[i + 2] << 2 | levels[i + 3] for i in range(0, len(levels), 4))


def logluv24(log_l16, uv):
    log_l10 = max(0, log_l16 // 4 - 3328)
    return (log_l10 << 14 | uv).to_bytes(3, "big")


rows = {2: [[0, 1, 2, 3, 3, 2, 1, 0], [3, 3, 0, 0, 1, 1, 2, 2]], 4: [[0, 2, 4, 6, 8, 10, 12, 14], [15, 13, 11, 9, 7, 5, 3, 1]], 8: [[0, 36, 73, 109, 146, 182, 219, 255], [255, 219, 182, 146, 109, 73, 36, 0]]}
log_l16_rows = [[0, 15360, 15616, 15872, 16000, 16128, 16256, 16384], [16384, 16256, 16128, 16000, 15872, 15616, 15360, 0]]
for compression, name in [(2, "rle"), (32771, "rlew")]:
    write_tiff(f"codec-ccitt-{name}-1bit.tiff", compression, 0, [1], bytes([0x7A, 0x00, 0x1C, 0xDC]))
write_tiff("codec-next-2bit.tiff", 32766, 1, [2], b"".join(b"\0" + two_bit(row) for row in rows[2]))
write_tiff("codec-thunderscan-4bit.tiff", 32809, 1, [4], bytes(0xC0 | level for row in rows[4] for level in row))
write_tiff("codec-lzma-8bit.tiff", 34925, 1, [8], lzma.compress(b"".join(map(bytes, rows[8])), format=lzma.FORMAT_XZ, check=lzma.CHECK_NONE))
write_tiff("codec-pixarlog-8bit-black.tiff", 32909, 1, [8], zlib.compress(bytes(2 * WIDTH * HEIGHT)))
write_tiff("codec-sgilog-logl-float.tiff", 34676, 32844, [32], b"".join(bytes([WIDTH]) + bytes(le >> shift & 0xFF for le in row) for row in log_l16_rows for shift in (8, 0)), 3)
write_tiff("codec-sgilog24-logluv-float.tiff", 34677, 32845, [32] * 3, b"".join(logluv24(le, 8000 + 37 * x) for row in log_l16_rows for x, le in enumerate(row)), 3)
