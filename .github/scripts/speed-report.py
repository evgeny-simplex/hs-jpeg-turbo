import math
import os
import re
import sys

out, platform, frequency = sys.argv[1], sys.argv[2], float(sys.argv[3])
ms_per_sample = 1000 / frequency

COLUMNS = ["native", "native-c", "native-clang", "native-trellis", "checked", "checked-O3", "checked-clang", "checked-clang-O3", "local", "local-O3",
           "local-clang", "local-clang-O3", "loops", "loops-O3", "loops-clang", "local-trellis", "nofuel", "guard", "local-guard", "nodepth", "bare", "grow",
           "local-grow", "grow-clang-O3", "local-grow-clang-O3", "wabt", "wabt-grow", "wabt-grow-clang-O3", "guest-O3", "guest-O3-clang", "bitbuf"]
PERF = ["checked", "local", "loops", "local-trellis", "bitbuf", "nofuel", "guard", "nodepth", "bare"]
LINE = re.compile(r"^\s+([\d.]+)%\s+(?:([\d.]+)%\s+)?(\d+)\s+\[(.)\]\s+(.+?)\s*$")


def geomean(values):
    return math.exp(sum(math.log(v) for v in values) / len(values)) if values else float("nan")


times, iterations, sizes, failures = {}, {}, {}, []
for line in open(os.path.join(out, "times.tsv")):
    fields = line.rstrip("\n").split("\t")
    if len(fields) < 17 or fields[15] != "0":
        failures.append(line.rstrip("\n"))
        continue
    label, case = fields[0], fields[1]
    times[(case, label)] = float(fields[11]) / 1e6
    iterations[(case, label)] = fields[13]
    sizes[(case, label)] = fields[14]
cases = list(dict.fromkeys(case for case, _ in times))
columns = [c for c in COLUMNS if any((case, c) in times for case in cases)]

print(f"### {platform}: prepared pictures, median of 3, ms")
print()
print("| case | " + " | ".join(columns) + " |")
print("|---|" + "---|" * len(columns))
for case in cases:
    print(f"| {case} | " + " | ".join(f"{times[(case, c)]:.0f}" if (case, c) in times else "" for c in columns) + " |")
print()
print(f"### {platform}: time of each build ÷ time of `checked` (gcc-11 -O2, bounds checks, budget in the global), geometric mean over the cases")
print()
for c in columns:
    ratios = [times[(case, c)] / times[(case, "checked")] for case in cases if (case, c) in times and (case, "checked") in times]
    print(f"- {c}: {geomean(ratios):.3f}")
print()
print(f"### {platform}: sandbox ÷ native of the same compiler, geometric mean over the cases")
print()
for sandbox, native in [("checked", "native"), ("local", "native"), ("loops", "native"), ("checked-O3", "native"), ("local-O3", "native"),
                        ("loops-O3", "native"), ("checked", "native-c"), ("local", "native-c"), ("checked-clang", "native-clang"),
                        ("local-clang", "native-clang"), ("loops-clang", "native-clang"), ("local-clang-O3", "native-clang"),
                        ("grow-clang-O3", "native-clang"), ("local-grow-clang-O3", "native-clang"), ("native-trellis", "native"),
                        ("local-trellis", "local"), ("local-trellis", "native"), ("local-grow", "local"), ("wabt-grow", "local-grow"),
                        ("wabt", "local"), ("local-grow-clang-O3", "local-clang-O3"), ("wabt-grow-clang-O3", "local-grow-clang-O3"),
                        ("guest-O3", "local"), ("guest-O3-clang", "local-clang"), ("bitbuf", "local")]:
    ratios = [times[(case, sandbox)] / times[(case, native)] for case in cases if (case, sandbox) in times and (case, native) in times]
    print(f"- {sandbox} ÷ {native}: {geomean(ratios):.3f}")
print()
print(f"### {platform}: iterations and output sizes that differ from `checked`")
print()
for case in cases:
    for c in columns:
        if c.startswith("native") or (case, c) not in times:
            continue
        if iterations[(case, c)] != iterations[(case, "checked")] and not c.startswith(("nofuel", "bare")):
            print(f"- {case}, {c}: {iterations[(case, c)]} iterations, {iterations[(case, 'checked')]} in checked")
        if sizes[(case, c)] != sizes[(case, "checked")]:
            print(f"- {case}, {c}: {sizes[(case, c)]} bytes, {sizes[(case, 'checked')]} in checked")
for line in failures:
    print(f"- failed: `{line}`")
print()


def profile(exe, group, kind):
    path = os.path.join(out, f"{exe}-{group}-{kind}.txt")
    rows = []
    if os.path.exists(path):
        for line in open(path, errors="replace"):
            m = LINE.match(line)
            if m:
                rows.append((m.group(5), float(m.group(1)), int(m.group(3))))
    return rows


for group in ["photo-fitted", "progressive-halved", "png-halved"]:
    selfs = {variant: {name: samples for name, _, samples in profile(f"sandbox-perf-{variant}", group, "self")} for variant in PERF}
    selfs = {variant: rows for variant, rows in selfs.items() if rows}
    native = {name: samples for name, _, samples in profile("native-perf-checked", group, "self")}
    natives = {variant: {name: samples for name, _, samples in profile(variant, group, "self")} for variant in ["native-perf-checked", "native-perf-trellis"]}
    totals = {variant: sum(rows.values()) * ms_per_sample for variant, rows in selfs.items()}
    print(f"### {platform}, {group}: sampled time by function, ms (perf, cpu-clock at {frequency:.0f} Hz, gcc-11 -O2 with frame pointers)")
    print()
    print("Totals: " + ", ".join(f"{v} {totals[v]:.0f}" for v in selfs) + ", " + ", ".join(f"{v} {sum(rows.values()) * ms_per_sample:.0f}" for v, rows in natives.items()))
    if all(v in totals for v in ["checked", "nofuel", "local", "loops", "guard", "nodepth", "bare"]):
        print()
        print(f"Shares of `checked`: budget {(totals['checked'] - totals['nofuel']) / totals['checked']:.1%}, budget with locals in every function "
              f"{(totals['local'] - totals['nofuel']) / totals['checked']:.1%}, in functions with loops {(totals['loops'] - totals['nofuel']) / totals['checked']:.1%}, "
              f"bounds checks {(totals['checked'] - totals['guard']) / totals['checked']:.1%}, "
              f"call depth {(totals['checked'] - totals['nodepth']) / totals['checked']:.1%}, all three {(totals['checked'] - totals['bare']) / totals['checked']:.1%}")
    print()
    print("| function | " + " | ".join(selfs) + " | native | native-trellis |")
    print("|---|" + "---|" * (len(selfs) + 2))
    for name, samples in sorted(selfs.get("checked", {}).items(), key=lambda item: -item[1])[:30]:
        plain = name[len("w2c_image_"):] if name.startswith("w2c_image_") else None
        cells = [f"{selfs[v].get(name, 0) * ms_per_sample:.0f}" for v in selfs]
        print(f"| `{name}` | " + " | ".join(cells) + " | " + " | ".join(f"{rows.get(plain, 0) * ms_per_sample:.0f}" for rows in natives.values()) + " |")
    print()
    print("Native, top functions by self time, ms:")
    print()
    print("```")
    for name, samples in sorted(native.items(), key=lambda item: -item[1])[:20]:
        print(f"{samples * ms_per_sample:8.0f}  {name}")
    print("```")
    print()
    print(f"Inclusive time in `checked`, top entries:")
    print()
    print("```")
    for name, percent, _ in profile("sandbox-perf-checked", group, "children")[:25]:
        print(f"{percent:6.2f}%  {name}")
    print("```")
    print()
    print(f"Inclusive time in native, top entries:")
    print()
    print("```")
    for name, percent, _ in profile("native-perf-checked", group, "children")[:25]:
        print(f"{percent:6.2f}%  {name}")
    print("```")
    print()
