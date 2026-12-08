import re
import sys

title, native_path, sandbox_path, hsc_path, host_path = sys.argv[1:]
FORMATS = {1: "JPEG", 2: "PNG", 3: "WebP", 4: "GIF", 5: "BMP", 6: "TIFF"}
hsc = open(hsc_path).read()
host = open(host_path).read()
base = int(re.search(r"defaultBudget = Budget \{base = (\d+)", hsc).group(1))
per_byte = int(re.search(r"defaultBudget = Budget \{base = \d+, perByte = (\d+)", hsc).group(1))
per_pixel = {kind: int(rate) for kind, rate in re.findall(r"^  (JPEG|PNG|WebP|GIF|BMP|TIFF) -> (\d+)$", hsc, re.M)}
prepare_rate = 1 << int(re.search(r"#define PREPARE_RATE \(1ull << (\d+)\)", host).group(1))
prepare_base = 1 << int(re.search(r"#define PREPARE_BASE \(1ull << (\d+)\)", host).group(1))
fitted_side = int(re.search(r"#define MAX_PREPARED_SIDE (\d+)", host).group(1))


def read(path):
    rows = {}
    for line in open(path):
        name, side, options, limit, kind, w, h, size, minimum, median, memory, iterations, output, status, message = line.rstrip("\n").split("\t")
        rows[(name, int(side), int(options), int(limit))] = (int(kind), int(w), int(h), int(size), float(median), int(memory), int(iterations), int(output),
                                                             int(status), message)
    return rows


def box(side, options):
    return ("fitted within " if options & 2 else "halved within ") + str(side) + (", square" if options & 1 else "")


native, sandbox = read(native_path), read(sandbox_path)
rates, slowest, failed = [], 0.0, []
print(f"### {title}: pictures prepared, one call each, ms")
print()
print("| Image | Box | Limit | Pixels | Native | Sandbox | Sandbox ÷ native | Output bytes | Linear memory MiB | Iterations | Rate needed | Status |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|")
for key, (kind, w, h, size, median, _, _, output, status, message) in native.items():
    name, side, options, limit = key
    s_kind, _, _, _, sandboxed, memory, iterations, s_output, s_status, s_message = sandbox[key]
    pixels = w * h
    fitted = pixels if FORMATS.get(s_kind) == "PNG" else min(pixels, fitted_side * fitted_side)
    needed = (iterations - base - prepare_base - per_byte * size - per_pixel.get(FORMATS.get(s_kind), 0) * 2 * pixels) / max(fitted, 1)
    if s_status == 0:
        rates.append((needed, name, box(side, options), limit))
        slowest = max(slowest, sandboxed)
    if status != s_status:
        failed.append(f"{name}, {box(side, options)}, {limit}: native status {status} {message}, sandbox status {s_status} {s_message}")
    outcome = "ok" if s_status == 0 else f"{s_status} {s_message}"
    print(f"| {name} | {box(side, options)} | {limit} | {w}x{h} | {median / 1e6:.0f} | {sandboxed / 1e6:.0f} | {sandboxed / median:.2f} | {output} / {s_output} "
          f"| {memory / 1048576:.1f} | {iterations} | {needed:.0f} | {outcome} |")
print()
if rates:
    needed, name, where, limit = max(rates)
    print(f"Largest rate needed: {needed:.0f} iterations per fitted pixel and output, by {name}, {where}, {limit} bytes; PREPARE_RATE {prepare_rate}, "
          f"margin {prepare_rate / needed:.2f}. Slowest prepare in the sandbox: {slowest / 1e6:.0f} ms.")
    print()
for failure in failed:
    print(f"- {failure}")
if failed or (rates and max(rates)[0] > prepare_rate):
    sys.exit(1)
