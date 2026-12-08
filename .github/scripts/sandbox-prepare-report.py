import sys

title, native_path, sandbox_path = sys.argv[1:]


def read(path):
    rows = {}
    for line in open(path):
        name, side, options, limit, kind, w, h, size, minimum, median, memory, output, status, message = line.rstrip("\n").split("\t")
        rows[(name, int(side), int(options), int(limit))] = (int(kind), int(w), int(h), int(size), float(median), int(memory), int(output), int(status), message)
    return rows


def box(side, options):
    return ("fitted within " if options & 2 else "halved within ") + str(side) + (", square" if options & 1 else "")


native, sandbox = read(native_path), read(sandbox_path)
slowest, failed = 0.0, []
print(f"### {title}: pictures prepared, one call each, ms")
print()
print("| Image | Box | Limit | Pixels | Native | Sandbox | Sandbox ÷ native | Output bytes | Linear memory MiB | Status |")
print("|---|---|---|---|---|---|---|---|---|---|")
for key, (kind, w, h, size, median, _, output, status, message) in native.items():
    name, side, options, limit = key
    _, _, _, _, sandboxed, memory, s_output, s_status, s_message = sandbox[key]
    if s_status == 0:
        slowest = max(slowest, sandboxed)
    if status != s_status:
        failed.append(f"{name}, {box(side, options)}, {limit}: native status {status} {message}, sandbox status {s_status} {s_message}")
    outcome = "ok" if s_status == 0 else f"{s_status} {s_message}"
    print(f"| {name} | {box(side, options)} | {limit} | {w}x{h} | {median / 1e6:.0f} | {sandboxed / 1e6:.0f} | {sandboxed / median:.2f} | {output} / {s_output} "
          f"| {memory / 1048576:.1f} | {outcome} |")
print()
print(f"Slowest prepare in the sandbox: {slowest / 1e6:.0f} ms.")
print()
for failure in failed:
    print(f"- {failure}")
if failed:
    sys.exit(1)
