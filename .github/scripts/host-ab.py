import collections
import glob
import math
import os
import sys

directory = sys.argv[1]
times = collections.defaultdict(dict)
for path in sorted(glob.glob(os.path.join(directory, "*.tsv"))):
    round_, build, kind = os.path.basename(path)[: -len(".tsv")].split("-", 2)
    for line in open(path):
        fields = line.rstrip("\n").split("\t")
        if kind.startswith("decode"):
            key, median = (kind, fields[0]), float(fields[8])
        else:
            key, median = (kind, f"{fields[0]} {fields[1]} {fields[2]} {fields[3]}"), float(fields[9])
        times[(int(round_), build)][key] = median

rounds = sorted({r for r, _ in times})


def geomean(values):
    return math.exp(sum(math.log(v) for v in values) / len(values))


print("| calls | thread | after / before per round | median | median difference per call | files |")
print("|---|---|---|---|---|---|")
for kind in sorted({k[0] for value in times.values() for k in value}):
    ratios, differences, count = [], [], 0
    for r in rounds:
        a, b = times[(r, "before")], times[(r, "after")]
        keys = [k for k in a if k[0] == kind and k in b]
        count = len(keys)
        ratios.append(geomean([b[k] / a[k] for k in keys]))
        differences.append(sorted(b[k] - a[k] for k in keys)[len(keys) // 2] / 1e3)
    ratios.sort()
    differences.sort()
    calls, thread = kind.rsplit("-", 1)
    print(f"| {calls} | {'256 KiB' if thread == 'worker' else 'main'} | {', '.join(f'{x:.3f}' for x in ratios)} | {ratios[len(ratios) // 2]:.3f} | "
          f"{differences[len(differences) // 2]:.1f} µs | {count} |")
