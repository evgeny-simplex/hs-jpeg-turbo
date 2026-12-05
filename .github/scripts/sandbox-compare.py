import collections
import hashlib
import os
import re
import sys

FULL = "16384"
LARGEST = "4320"
LIMITS = {-8: "the memory limit"}
COLOUR_TOLERANCE = 2
TABLE_SHARE = 0.99


def title(size):
    if size == FULL:
        return "full size"
    if size == LARGEST:
        return "the largest picked images, sides of at most 4320"
    if "x" in size:
        return f"at most {size}"
    return f"sides of at most {size}"


def directories(out, variant, name):
    pattern = re.compile(rf"check-{re.escape(variant)}-{re.escape(name)}-(\d+(?:x\d+)?)")
    found = {}
    for entry in sorted(os.listdir(out)):
        match = pattern.fullmatch(entry)
        if match:
            found[match.group(1)] = os.path.join(out, entry)
    return found


def read(path):
    with open(path, "rb") as f:
        header = f.readline()
        payload = f.read()
    status, image_width, image_height, width, height, channels, icc, exif, duration = map(int, header.split())
    samples = width * height * channels
    return {
        "status": status,
        "image": (image_width, image_height),
        "size": (width, height, channels),
        "duration": duration,
        "samples": payload[:samples],
        "metadata": (payload[samples : samples + icc], payload[samples + icc : samples + icc + exif]),
        "message": payload.decode(errors="replace") if status else "",
    }


def kind(file):
    return file[: -len(".out")].split("#")[0].rsplit(".", 1)[-1].upper()


def outputs(out, name):
    for size, sandbox in directories(out, "sandbox", name).items():
        for file in sorted(os.listdir(sandbox)):
            with open(os.path.join(sandbox, file), "rb") as f:
                data = f.read()
            yield (size, file), (data.split(b"\n", 1)[0].decode(), hashlib.sha256(data).hexdigest())


def manifest(out, name):
    for (size, file), (header, digest) in outputs(out, name):
        print(f"{size}\t{file}\t{header}\t{digest}")
    return 0


def reference(path, out, name):
    expected = {}
    for line in open(path):
        size, file, header, digest = line.rstrip("\n").split("\t")
        expected[(size, file)] = (header, digest)
    actual = dict(outputs(out, name))
    missing = sorted(key for key in expected if key not in actual)
    different = sorted(key for key in expected if key in actual and actual[key] != expected[key])
    extra = sum(1 for key in actual if key not in expected)
    if not expected:
        print(f"- reference outputs: none in {path}")
        return 1
    print(f"- reference outputs: {len(expected) - len(missing) - len(different)} of {len(expected)} identical, {len(different)} different, {len(missing)} missing; {extra} outputs without a reference")
    for size, file in different:
        print(f"  - {file}, {title(size)}: header {actual[(size, file)][0]}, reference {expected[(size, file)][0]}")
    for size, file in missing:
        print(f"  - {file}, {title(size)}: missing")
    return 1 if missing or different else 0


def refusals(out, name, path):
    expected = dict(line.rstrip("\n").split("\t") for line in open(path))
    directory = directories(out, "sandbox", name)[FULL]
    statuses = {file[: -len(".out")]: str(read(os.path.join(directory, file))["status"]) for file in os.listdir(directory) if "#" not in file}
    different = [
        f"{file}: status {statuses[file]}, expected {expected.get(file, '0')}" if file in statuses else f"{file}: missing"
        for file in sorted(set(statuses) | set(expected))
        if statuses.get(file) != expected.get(file, "0")
    ]
    refused = sum(1 for status in statuses.values() if status != "0")
    print(f"- sandbox, full size: {len(statuses)} unchanged inputs, {refused} refused; {len(different)} with another status than in {os.path.basename(path)}")
    for note in different:
        print(f"  - {note}")
    return 1 if different else 0


def rescaler_sums_past_int32(source, output):
    (source_width, source_height), (width, height) = source, output
    if source_height < height:
        return False
    row = 255 * source_width + width // 2 if source_width >= width else 255 * (width - 1)
    return 2**31 <= row * (-(-source_height // height) + 1) < 2**32


def tolerance(file, native, simd, arm):
    if not arm:
        return 0
    if kind(file) == "JPG" and "#" in file and simd:
        return 255
    if kind(file) in ("WEBP", "GIF", "BMP", "TIF", "TIFF") and native["image"] != native["size"][:2]:
        return 255 if rescaler_sums_past_int32(native["image"], native["size"][:2]) else 3
    return 0


def compare(file, native, sandbox, simd, arm):
    changed = "#" in file
    if native["status"] and sandbox["status"]:
        same = native["status"] == sandbox["status"] and (native["message"] == sandbox["message"] or changed and kind(file) == "JPG")
        if (sandbox["status"] == -7 or not changed) and not same:
            return "different refusals", f"native {native['status']} {native['message']!r}, sandbox {sandbox['status']} {sandbox['message']!r}", True
        return "both refused", None, False
    if native["status"]:
        return "native refused", f"native {native['message']!r}", True
    if sandbox["status"]:
        if changed:
            return "sandbox refused a changed input", None, False
        if sandbox["status"] in LIMITS:
            return f"sandbox stopped at {LIMITS[sandbox['status']]}", f"sandbox {sandbox['message']!r}", False
        return "sandbox refused", f"sandbox status {sandbox['status']} {sandbox['message']!r}", True
    if native["image"] != sandbox["image"] or native["size"] != sandbox["size"]:
        return "different sizes", f"native {native['image']} {native['size']}, sandbox {sandbox['image']} {sandbox['size']}", True
    if native["duration"] != sandbox["duration"]:
        return "different durations", f"native {native['duration']} ms, sandbox {sandbox['duration']} ms", True
    if native["metadata"] != sandbox["metadata"]:
        return "different metadata", "the ICC profiles or EXIF payloads differ", True
    if native["samples"] == sandbox["samples"]:
        return "identical", None, False
    largest = max(abs(a - b) for a, b in zip(native["samples"], sandbox["samples"]))
    allowed = tolerance(file, native, simd, arm)
    count = sum(1 for a, b in zip(native["samples"], sandbox["samples"]) if a != b)
    note = f"{count} of {len(native['samples'])} samples differ, by up to {largest}"
    if largest <= allowed:
        return f"within {allowed}", None, False
    return "different", note, True


def native(out, name, machine):
    arm = machine.lower().startswith(("aarch64", "arm"))
    sandboxes = directories(out, "sandbox", name)
    failed = False
    for variant, simd in [("native", True), ("native-c", False)]:
        for size, native_dir in directories(out, variant, name).items():
            counts, notes = {}, []
            for file in sorted(os.listdir(native_dir)):
                sandbox_path = os.path.join(sandboxes.get(size, ""), file)
                entry = counts.setdefault(kind(file), {})
                if not os.path.isfile(sandbox_path):
                    outcome, note, failure = "missing in the sandbox", "missing", True
                else:
                    outcome, note, failure = compare(file, read(os.path.join(native_dir, file)), read(sandbox_path), simd, arm)
                entry[outcome] = entry.get(outcome, 0) + 1
                failed = failed or (failure and size != LARGEST)
                if note:
                    notes.append(f"{file}: {outcome}, {note}")
            print(f"- {variant}, {title(size)}{', differences not counted as failures' if size == LARGEST else ''}: " + "; ".join(f"{k}: {sum(e.values())} files, " + ", ".join(f"{v} {o}" for o, v in sorted(e.items())) for k, e in sorted(counts.items())))
            for note in notes:
                print(f"  - {note}")
    return 1 if failed else 0


def netpbm(output):
    width, height, channels = output["size"]
    if channels == 1:
        return "pgm", f"P5\n{width} {height}\n255\n".encode() + output["samples"]
    if channels == 3:
        return "ppm", f"P6\n{width} {height}\n255\n".encode() + output["samples"]
    return "pam", f"P7\nWIDTH {width}\nHEIGHT {height}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n".encode() + output["samples"]


def md5(out, name, *lists):
    failed = False
    for path in lists:
        expected = {}
        for line in open(path):
            digest, file = line.split()
            base, extension = file.rsplit(".", 1)
            if extension in ("pam", "ppm", "pgm"):
                expected.setdefault(base, {})[extension] = digest
        for variant in ("sandbox", "native", "native-c"):
            directory = directories(out, variant, name).get(FULL)
            if not directory:
                continue
            bases = [base for base in sorted(expected) if variant != "native-c" or os.path.isfile(os.path.join(directory, f"{base}.out"))]
            if not bases:
                continue
            different = []
            for base in bases:
                output_path = os.path.join(directory, f"{base}.out")
                if not os.path.isfile(output_path):
                    different.append(f"{base}: missing")
                    continue
                output = read(output_path)
                if output["status"]:
                    different.append(f"{base}: refused, {output['message']!r}")
                    continue
                extension, data = netpbm(output)
                if expected[base].get(extension) != hashlib.md5(data).hexdigest():
                    different.append(f"{base}: the md5 of the {extension} output differs from {os.path.basename(path)}")
            print(f"- {variant}, full size: {len(bases) - len(different)} of {len(bases)} outputs equal to {os.path.basename(path)}")
            for note in different:
                print(f"  - {note}")
            failed = failed or bool(different)
    return 1 if failed else 0


def premultiplied(samples):
    return bytes(s if i % 4 == 3 else (s * samples[i | 3] + 127) // 255 for i, s in enumerate(samples))


def pam(path):
    with open(path, "rb") as f:
        header, samples = f.read().split(b"ENDHDR\n", 1)
    fields = dict(line.split(b" ", 1) for line in header.split(b"\n")[1:-1])
    return (int(fields[b"WIDTH"]), int(fields[b"HEIGHT"]), int(fields[b"DEPTH"])), samples


def images(out, name, references, source):
    failed = False
    files = sorted(os.listdir(references))
    for variant in ("sandbox", "native"):
        directory = directories(out, variant, name).get(FULL)
        if not directory:
            continue
        within, different = [], []
        for file in files:
            size, samples = pam(os.path.join(references, file))
            output_path = os.path.join(directory, f"{file[: -len('.pam')]}.out")
            if not os.path.isfile(output_path):
                different.append(f"{file}: missing")
                continue
            output = read(output_path)
            if output["status"]:
                different.append(f"{file}: refused, {output['message']!r}")
                continue
            if output["size"] != size:
                different.append(f"{file}: size {output['size']}, reference {size}")
                continue
            differences = [abs(a - b) for a, b in zip(premultiplied(output["samples"]), premultiplied(samples))]
            note = f"{file}: {sum(1 for d in differences if d)} of {len(differences)} samples differ, by up to {max(differences)}"
            if max(differences) == 1:
                within.append(note)
            elif max(differences) > 1:
                different.append(note)
        print(f"- {variant}, full size: {len(files) - len(within) - len(different)} of {len(files)} outputs equal to the reference images of {source} after premultiplication, {len(within)} within 1")
        for note in within + different:
            print(f"  - {note}")
        failed = failed or bool(different)
    return 1 if failed else 0


def rgba(output):
    width, height, channels = output["size"]
    samples = output["samples"]
    return b"".join(bytes(samples[i * channels : i * channels + min(channels, 3)] * (3 if channels == 1 else 1)) + bytes(samples[i * 4 + 3 : i * 4 + 4] if channels == 4 else [255])
                    for i in range(width * height))


def colours(out, name, references, profiles):
    directory = directories(out, "sandbox", name)[FULL]
    outputs = {}
    for label, file in (("srgb", "sRGB-v4.icc"), ("p3", "DisplayP3-v4.icc"), ("grey", "sGrey-v4.icc")):
        with open(os.path.join(profiles, file), "rb") as f:
            outputs[f.read()] = label
    expected = {}
    for file in sorted(os.listdir(references)):
        fixture, label, _ = file.rsplit(".", 2)
        expected.setdefault(fixture, {})[label] = pam(os.path.join(references, file))
    largest, within, different = {}, [], []
    for fixture, conversions in expected.items():
        output = read(os.path.join(directory, f"{fixture}.out"))
        target = fixture.rsplit("-to-", 1)[1].split(".")[0]
        converted = outputs.get(output["metadata"][0], "kept")
        if output["status"]:
            different.append(f"{fixture}: refused, {output['message']!r}")
        elif output["size"][:2] != next(iter(conversions.values()))[0][:2]:
            different.append(f"{fixture}: size {output['size'][:2]}")
        elif target != "any" and converted not in (target, "kept"):
            different.append(f"{fixture}: converted into {converted}, expected {target}")
        else:
            labels = [target] if target != "any" else [converted] if converted != "kept" else list(conversions)
            samples = rgba(output)
            label = min(labels, key=lambda label: max(abs(a - b) for a, b in zip(samples, conversions[label][1])))
            differences = [abs(a - b) for a, b in zip(samples, conversions[label][1])]
            largest[fixture] = max(differences)
            if largest[fixture] > COLOUR_TOLERANCE:
                share = sum(1 for d in differences if d <= COLOUR_TOLERANCE) / len(differences)
                pixel = differences.index(largest[fixture]) // 4
                note = (f"{fixture}: {'kept' if converted == 'kept' else f'converted into {converted}'}, {share:.2%} of the samples within {COLOUR_TOLERANCE}, "
                        f"up to {largest[fixture]} at ({pixel % output['size'][0]}, {pixel // output['size'][0]}): {tuple(samples[4 * pixel : 4 * pixel + 4])}, "
                        f"ImageCms {tuple(conversions[label][1][4 * pixel : 4 * pixel + 4])}")
                (within if target == "any" and share >= TABLE_SHARE else different).append(note)
    print(f"- sandbox, full size: {len(expected) - len(different)} of {len(expected)} pictures with colour profiles equal to the conversions of Pillow's ImageCms within {COLOUR_TOLERANCE}, "
          f"those with tables at {TABLE_SHARE:.0%} of their samples, as skcms interpolates tables multilinearly and Little CMS tetrahedrally; "
          + ", ".join(f"{n} within {d}" for d, n in sorted(collections.Counter(largest.values()).items())))
    for note in within + different:
        print(f"  - {note}")
    return 1 if different else 0


mode, *arguments = sys.argv[1:]
sys.exit({"manifest": manifest, "reference": reference, "refusals": refusals, "native": native, "md5": md5, "images": images, "colours": colours}[mode](*arguments))
