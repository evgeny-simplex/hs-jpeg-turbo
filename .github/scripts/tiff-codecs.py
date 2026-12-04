import lzma
import os
import struct
import sys
import zlib

WIDTH, HEIGHT = 8, 2
out = sys.argv[1]


def write_tiff(name, bits, compression, data):
    padded = data + bytes(len(data) % 2)
    tags = [(256, 3, WIDTH), (257, 3, HEIGHT), (258, 3, bits), (259, 3, compression), (262, 3, 1), (273, 4, 8), (277, 3, 1), (278, 3, HEIGHT), (279, 4, len(data))]
    entries = b"".join(struct.pack("<HHI", tag, kind, 1) + struct.pack("<H" if kind == 3 else "<I", value).ljust(4, b"\0") for tag, kind, value in tags)
    with open(os.path.join(out, name), "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", 8 + len(padded)) + padded + struct.pack("<H", len(tags)) + entries + bytes(4))


def two_bit(levels):
    return bytes(levels[i] << 6 | levels[i + 1] << 4 | levels[i + 2] << 2 | levels[i + 3] for i in range(0, len(levels), 4))


rows = {2: [[0, 1, 2, 3, 3, 2, 1, 0], [3, 3, 0, 0, 1, 1, 2, 2]], 4: [[0, 2, 4, 6, 8, 10, 12, 14], [15, 13, 11, 9, 7, 5, 3, 1]], 8: [[0, 36, 73, 109, 146, 182, 219, 255], [255, 219, 182, 146, 109, 73, 36, 0]]}
write_tiff("codec-next-2bit.tiff", 2, 32766, b"".join(b"\0" + two_bit(row) for row in rows[2]))
write_tiff("codec-thunderscan-4bit.tiff", 4, 32809, bytes(0xC0 | level for row in rows[4] for level in row))
write_tiff("codec-lzma-8bit.tiff", 8, 34925, lzma.compress(b"".join(map(bytes, rows[8])), format=lzma.FORMAT_XZ, check=lzma.CHECK_NONE))
write_tiff("codec-pixarlog-8bit-black.tiff", 8, 32909, zlib.compress(bytes(2 * WIDTH * HEIGHT)))
