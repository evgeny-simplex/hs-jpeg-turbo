import math
import os
import re
import sys

LINE = re.compile(r"(?P<label>.*): (?P<s>[0-9.e-]+) s in the sandbox, (?P<n>[0-9.e-]+) s with the native reference$")


def geomean(values):
    return math.exp(sum(math.log(v) for v in values) / len(values))


def cases(path):
    found = {}
    for line in open(path, errors="replace"):
        line = re.sub(r"^\s*prepareSameAsReference:\s+", "", line.rstrip("\n"))
        m = LINE.search(line)
        if m:
            found[m.group("label").strip()] = (float(m.group("s")), float(m.group("n")))
    return found


out, names = sys.argv[1], sys.argv[2:]
runs = {name: cases(os.path.join(out, f"gate-{name}.log")) for name in names}
base = runs[names[0]]
print("### The byte gate with each module and level: sandbox ÷ native reference")
print()
print("| build | cases | geometric mean of sandbox ÷ native | sandbox total s | native total s | sandbox time ÷ the first build, geometric mean | slowest 3 cases, s |")
print("|---|---|---|---|---|---|---|")
for name in names:
    run = runs[name]
    common = [k for k in run if k in base]
    slowest = sorted(run, key=lambda k: -run[k][0])[:3]
    print(
        f"| {name} | {len(run)} | {geomean([s / n for s, n in run.values()]):.3f} | {sum(s for s, _ in run.values()):.2f} | {sum(n for _, n in run.values()):.2f} | "
        f"{geomean([run[k][0] / base[k][0] for k in common]):.3f} | " + ", ".join(f"{run[k][0]:.2f}" for k in slowest) + " |"
    )
print()
