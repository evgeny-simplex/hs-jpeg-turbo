import re
import sys

ACCESS = re.compile(r"\b(i32|i64|f32|f64|v128)\.(load|store)(\d+)?(x\d+_[su])?\S*\s.*\boffset=(\d+)")
TYPE_BYTES = {"i32": 4, "f32": 4, "i64": 8, "f64": 8, "v128": 16}


def access_bytes(kind, bits, lanes):
    if lanes:
        return 8
    if bits:
        return int(bits) // 8
    return TYPE_BYTES[kind]


def main():
    largest, line = 0, ""
    for text in open(sys.argv[1]):
        match = ACCESS.search(text)
        if match:
            kind, _, bits, lanes, offset = match.groups()
            end = int(offset) + access_bytes(kind, bits, lanes)
            if end > largest:
                largest, line = end, text.strip()
    print(f"largest end of a memory access beyond its address: {largest} bytes, {line}")
    if largest > 1 << 32:
        sys.exit("a memory access can end beyond 8 GiB of the base of the memory, the region that guard pages cover")


main()
