import math
import os
import re
import sys

LINE = re.compile(r"^(?:\s*prepareSameAsReference:\s+)?(?P<label>.*): (?P<s>[0-9.e-]+) s in the sandbox, (?P<n>[0-9.e-]+) s with the native reference$")


def geomean(values):
    return math.exp(sum(math.log(v) for v in values) / len(values)) if values else float("nan")


def cases(path):
    found = {}
    for line in open(path, errors="replace"):
        m = LINE.match(line.rstrip("\n"))
        if m:
            found[m.group("label").strip()] = (float(m.group("s")), float(m.group("n")))
    return found


def result(path):
    text = open(path, errors="replace").read()
    if "All 1 tests passed" in text:
        return "passed"
    mismatches = [line for line in text.splitlines() if "from the reference" in line]
    return f"failed, {len(mismatches)} differing outputs" if mismatches else "failed"


out, names = sys.argv[1], sys.argv[2:]
runs = {name: cases(os.path.join(out, f"gate-{name}.log")) for name in names}
base = runs[names[0]]
print(f"### The gate prepareSameAsReference: each build against master's native pipeline in the same process")
print()
print(f"| Build | Result | Cases | Sandbox ÷ native, geometric mean | Sandbox ÷ native, totals | Sandbox ÷ {names[0]}, geometric mean | Sandbox total s | Native total s | Peak RSS of the test, MiB |")
print("|---|---|---|---|---|---|---|---|---|")
for name in names:
    run = runs[name]
    common = [k for k in run if k in base]
    rss_path = os.path.join(out, f"rss-{name}.txt")
    rss = open(rss_path).read().strip().splitlines()[-1] if os.path.exists(rss_path) else ""
    rss_mib = f"{int(rss) / 1024:.0f}" if rss.isdigit() else "-"
    sandbox_total = sum(s for s, _ in run.values())
    native_total = sum(n for _, n in run.values())
    print(
        f"| {name} | {result(os.path.join(out, f'gate-{name}.log'))} | {len(run)} | {geomean([s / n for s, n in run.values()]):.3f} | "
        f"{sandbox_total / native_total if native_total else float('nan'):.3f} | {geomean([run[k][0] / base[k][0] for k in common]):.3f} | "
        f"{sandbox_total:.2f} | {native_total:.2f} | {rss_mib} |"
    )
print()
print("### The gate's slowest cases, sandbox s and native s")
print()
slowest = sorted(base, key=lambda k: -base[k][1])[:12]
print("| Case | " + " | ".join(names) + " | native |")
print("|---|" + "---|" * (len(names) + 1))
for k in slowest:
    print(f"| {k} | " + " | ".join(f"{runs[n][k][0]:.3f}" if k in runs[n] else "-" for n in names) + f" | {base[k][1]:.3f} |")
print()
