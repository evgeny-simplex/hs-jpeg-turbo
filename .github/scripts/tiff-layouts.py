import os
import struct
import sys

SIZES = {1: "B", 2: "B", 3: "H", 4: "I", 5: "II", 6: "b", 7: "B", 8: "h", 9: "i", 10: "ii", 11: "f", 12: "d", 13: "I"}
COMPRESSIONS = {1: "none", 2: "CCITT RLE", 3: "CCITT T.4", 4: "CCITT T.6", 5: "LZW", 6: "old JPEG", 7: "JPEG", 8: "Adobe Deflate", 32773: "PackBits", 32946: "Deflate", 34712: "JPEG 2000"}
PHOTOMETRICS = {0: "min-is-white", 1: "min-is-black", 2: "RGB", 3: "palette", 4: "mask", 5: "separated", 6: "YCbCr", 8: "CIELab", 9: "ICCLab", 10: "ITULab", 32844: "LogL", 32845: "LogLuv"}
EXTRA_SAMPLES = {0: "unspecified", 1: "associated alpha", 2: "unassociated alpha"}
SAMPLE_FORMATS = {1: "uint", 2: "int", 3: "float", 4: "void"}
SHOWN = {254, 256, 257, 258, 259, 262, 273, 274, 277, 278, 279, 284, 317, 322, 323, 324, 325, 338, 339, 34675}


def directory(data, order, offset):
    count = struct.unpack_from(order + "H", data, offset)[0]
    tags = {}
    for k in range(count):
        tag, kind, n, value = struct.unpack_from(order + "HHI4s", data, offset + 2 + 12 * k)
        fields = SIZES.get(kind, "B")
        size = struct.calcsize(order + fields) * n
        raw = value[:size] if size <= 4 else data[struct.unpack(order + "I", value)[0] :][:size]
        tags[tag] = struct.unpack(order + fields * (len(raw) // struct.calcsize(order + fields)), raw)
    return tags, struct.unpack_from(order + "I", data, offset + 2 + 12 * count)[0]


def layout(path):
    with open(path, "rb") as f:
        data = f.read()
    order = {b"II*\0": "<", b"MM\0*": ">"}.get(data[:4])
    if not order:
        return [os.path.basename(path), str(len(data)), f"not a classic TIFF, {data[:4]!r}"]
    offsets, offset = [], struct.unpack_from(order + "I", data, 4)[0]
    while offset and offset not in offsets and len(offsets) < 100:
        offsets.append(offset)
        offset = directory(data, order, offset)[1]
    tags = directory(data, order, offsets[0])[0]

    def first(tag, default=None):
        return tags[tag][0] if tag in tags else default

    tiles = f"tiles {first(322)}x{first(323)}" if 322 in tags else f"{len(tags.get(273, ()))} strips of {first(278, 'all')} rows"
    return [
        os.path.basename(path),
        str(len(data)),
        "II" if order == "<" else "MM",
        str(len(offsets)),
        f"{first(256)}x{first(257)}",
        COMPRESSIONS.get(first(259, 1), str(first(259))),
        PHOTOMETRICS.get(first(262), str(first(262))),
        "/".join(map(str, tags.get(258, (1,)))),
        str(first(277, 1)),
        ", ".join(EXTRA_SAMPLES.get(v, str(v)) for v in tags.get(338, ())) or "-",
        SAMPLE_FORMATS.get(first(339, 1), str(first(339))),
        {1: "contiguous", 2: "separate"}.get(first(284, 1), str(first(284))),
        tiles,
        str(first(317, 1)),
        str(first(274, "-")),
        str(len(tags.get(34675, ()))),
        " ".join(str(tag) for tag in sorted(tags) if tag not in SHOWN),
    ]


directory_path = sys.argv[1]
header = ["File", "Bytes", "Order", "Directories", "Size", "Compression", "Photometric", "Bits", "Samples", "Extra samples", "Sample format", "Planar", "Strips or tiles", "Predictor", "Orientation", "ICC bytes", "Other tags"]
print("### TIFF files and their first directories")
print()
print("| " + " | ".join(header) + " |")
print("|---" * len(header) + "|")
for name in sorted(os.listdir(directory_path)):
    if name.endswith((".tif", ".tiff")):
        print("| " + " | ".join(layout(os.path.join(directory_path, name))) + " |")
notes = os.path.join(directory_path, "notes.txt")
if os.path.isfile(notes):
    print()
    print("```")
    with open(notes) as f:
        print(f.read().rstrip())
    print("```")
