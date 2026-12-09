import re
import sys

GUARD = 2 << 20
LARGEST_ACCESS = 16
ACCESS = re.compile(r"\b\w+?(_default32)?\(wasm_rt_local_memory_base, wasm_rt_local_memory_size, [^,]+, \(u64\)\(\w+\)(?: \+ (\d+)u)?")


def main():
    guarded, checked, beyond = [], 0, []
    for line in open(sys.argv[1]):
        for match in ACCESS.finditer(line):
            default32, offset = match.group(1), int(match.group(2) or 0)
            if default32:
                guarded.append(offset)
            else:
                checked += 1
                if offset + LARGEST_ACCESS > GUARD:
                    beyond.append(offset)
    if not guarded:
        sys.exit("no memory access of the module found")
    print(f"memory accesses of the module: {len(guarded) + checked}; checked by the guard pages: {len(guarded)}, with offsets up to {max(guarded)} bytes; "
          f"bounds-checked: {checked}, {len(beyond)} of them for an offset that reaches beyond {GUARD} bytes: {sorted(set(beyond))}")
    if max(guarded) + LARGEST_ACCESS > GUARD:
        sys.exit(f"an access checked by the guard pages can end beyond {GUARD} bytes past 4 GiB, the reserved region")


main()
