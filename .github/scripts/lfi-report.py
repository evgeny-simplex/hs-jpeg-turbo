import math
import os
import sys

arch, out = sys.argv[1], sys.argv[2]
variants = sys.argv[3:]
reference = "native-gcc"
current = "wasm2c-gcc-O2"


def geomean(values):
    return math.exp(sum(map(math.log, values)) / len(values)) if values else float("nan")


def read_decodes(variant):
    rows = {}
    for line in open(os.path.join(out, f"time-{variant}.tsv")):
        fields = line.rstrip("\n").split("\t")
        rows[fields[0]] = float(fields[8])
    return rows


def read_preparations(variant):
    rows = {}
    for line in open(os.path.join(out, f"prepare-{variant}.tsv")):
        fields = line.rstrip("\n").split("\t")
        rows[(fields[0], fields[1], fields[2])] = (float(fields[9]), int(fields[13]))
    return rows


def same_files(variant, kind):
    reference_dir = os.path.join(out, f"{kind}-{reference}")
    variant_dir = os.path.join(out, f"{kind}-{variant}")
    names = sorted(os.listdir(reference_dir))
    differing = [
        name
        for name in names
        if not os.path.exists(os.path.join(variant_dir, name))
        or open(os.path.join(reference_dir, name), "rb").read() != open(os.path.join(variant_dir, name), "rb").read()
    ]
    return len(names), differing


decodes = {v: read_decodes(v) for v in variants}
preparations = {v: read_preparations(v) for v in variants}
memory = {}
for line in open(os.path.join(out, "memory.tsv")):
    fields = line.rstrip("\n").split("\t")
    if len(fields) == 3 and fields[0] in variants and fields[2].isdigit():
        memory[(fields[0], fields[1])] = int(fields[2])


def decode_ratio(v, b):
    if b not in decodes:
        return float("nan")
    return geomean([decodes[v][k] / decodes[b][k] for k in decodes[b] if k in decodes[v]])


def prepare_ratio(v, b):
    if b not in preparations:
        return float("nan")
    return geomean([preparations[v][k][0] / preparations[b][k][0] for k in preparations[b] if preparations[b][k][1] == 0 and k in preparations[v]])


print(f"### {arch}: outputs compared byte for byte with {reference}")
print()
print("| Variant | Decoded workloads equal | Prepared pictures equal | Differing |")
print("|---|---|---|---|")
for v in variants:
    decoded, decoded_diff = same_files(v, "check")
    prepared, prepared_diff = same_files(v, "prepared")
    print(f"| {v} | {decoded - len(decoded_diff)} of {decoded} | {prepared - len(prepared_diff)} of {prepared} | {', '.join(decoded_diff + prepared_diff)} |")
print()

print(f"### {arch}: geometric means of time ratios")
print()
print(f"| Variant | Decode ÷ {reference} | Prepare ÷ {reference} | Decode ÷ {current} | Prepare ÷ {current} |")
print("|---|---|---|---|---|")
for v in variants:
    print(f"| {v} | {decode_ratio(v, reference):.2f} | {prepare_ratio(v, reference):.2f} | {decode_ratio(v, current):.2f} | {prepare_ratio(v, current):.2f} |")
print()

print(f"### {arch}: decode at full size, median of 9, ms")
print()
print("| Image | " + " | ".join(variants) + " |")
print("|---|" + "---|" * len(variants))
for name in decodes[reference]:
    print(f"| {name} | " + " | ".join(f"{decodes[v][name] / 1e6:.2f}" if name in decodes[v] else "-" for v in variants) + " |")
print()

print(f"### {arch}: pictures prepared, median of 3, ms")
print()
print("| Picture | Box | " + " | ".join(variants) + " |")
print("|---|---|" + "---|" * len(variants))
for key in preparations[reference]:
    name, side, options = key
    box = ("fitted within " if int(options) & 2 else "halved within ") + side
    print(f"| {name} | {box} | " + " | ".join(f"{preparations[v][key][0] / 1e6:.1f}" if key in preparations[v] else "-" for v in variants) + " |")
print()

print(f"### {arch}: peak resident memory of one preparation within 4320, MiB")
print()
files = sorted({name for _, name in memory})
print("| Picture | " + " | ".join(variants) + " |")
print("|---|" + "---|" * len(variants))
for name in files:
    print(f"| {name} | " + " | ".join(f"{memory.get((v, name), 0) / 1024:.1f}" for v in variants) + " |")
print()
