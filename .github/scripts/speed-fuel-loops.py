import re
import sys

CHECK = [
    "global.get $__fuel",
    "i32.const 1",
    "i32.sub",
    "global.set $__fuel",
    "global.get $__fuel",
    "i32.const 0",
    "i32.lt_s",
    "if",
    "call $__refuel",
    "global.set $__fuel",
    "end",
]

ENTRY = [
    "global.get $__fuel",
    "i32.const 1",
    "i32.sub",
    "local.tee $__f",
    "i32.const 0",
    "i32.lt_s",
    "if",
    "call $__refuel",
    "local.set $__f",
    "end",
]

LOOP = ["local.get $__f"] + ENTRY[1:]

STORE = ["local.get $__f", "global.set $__fuel"]

LOAD = ["global.get $__fuel", "local.set $__f"]

IMPORTS = [
    '  (import "env" "refuel" (func $__refuel (result i32)))',
    '  (import "env" "fill" (func $__fill (param i32 i32 i32)))',
    '  (import "env" "copy" (func $__copy (param i32 i32 i32)))',
]

GLOBALS = [
    "  (global $__fuel (mut i32) (i32.const 0))",
    "  (global $__depth (mut i32) (i32.const 0))",
]

EXPORTS = [
    '  (export "fuel" (global $__fuel))',
    '  (export "depth" (global $__depth))',
]


def balance(line):
    return line.count("(") - line.count(")")


def indent(line):
    return line[: len(line) - len(line.lstrip())]


def bulk(line, counts):
    line, replaced = re.subn(r"^(\s*)memory\.(fill|copy)\b", r"\1call $__\2", line)
    counts["bulk"] += replaced
    return line


def function_end(lines, start):
    depth = 0
    for i in range(start, len(lines)):
        depth += balance(lines[i])
        if depth <= 0:
            return i
    sys.exit(f"the function at line {start + 1} has no end")


def split_close(line, depth):
    body = line.rstrip()
    while depth + balance(body) < 1:
        if not body.endswith(")"):
            sys.exit(f"the function does not end with its parenthesis: {line}")
        body = body[:-1]
    return body, line.rstrip()[len(body) :]


def counted_in_global(header, locals_, body, counts):
    counts["functions"] += 1
    return [header] + locals_ + [indent(header) + "  " + item for item in CHECK] + [bulk(line, counts) for line in body]


def counted_in_local(header, locals_, body, depth, counts):
    inner = indent(header) + "  "
    results = " ".join(re.findall(r"\(result ([^()]*)\)", header))
    last, close = split_close(body[-1], depth)
    out = [header] + locals_ + [inner + item for item in ["(local $__f i32)"] + ENTRY + ["block" + (f" (result {results})" if results else "")]]
    for line in body[:-1] + ([last] if last.strip() else []):
        line = bulk(line, counts)
        instruction = line.lstrip()
        if instruction == "return":
            out += [indent(line) + item for item in STORE] + [line]
        elif re.match(r"call(_indirect)?\b", instruction):
            out += [indent(line) + item for item in STORE] + [line] + [indent(line) + item for item in LOAD]
            counts["calls"] += 1
        elif re.match(r"loop\b", instruction):
            out += [line] + [indent(line) + "  " + item for item in LOOP]
            counts["loops"] += 1
        else:
            out.append(line)
    out += [inner + item for item in ["end"] + STORE]
    out[-1] += close
    counts["functions"] += 1
    counts["local"] += 1
    return out


def instrument_function(lines, counts):
    header, rest = lines[0], lines[1:]
    if "(type " not in header:
        sys.exit(f"the function has no type on its first line: {header}")
    locals_ = []
    while rest and rest[0].lstrip().startswith("(local"):
        locals_.append(rest.pop(0))
    if not rest:
        return [header] + locals_
    if not any(re.match(r"loop\b", line.lstrip()) for line in rest):
        return counted_in_global(header, locals_, rest, counts)
    return counted_in_local(header, locals_, rest, sum(balance(line) for line in [header] + locals_ + rest[:-1]), counts)


def instrument(lines):
    out, counts, i = [], {"loops": 0, "functions": 0, "local": 0, "calls": 0, "bulk": 0}, 0
    while i < len(lines):
        if lines[i].lstrip().startswith("(func ") and balance(lines[i]) > 0:
            end = function_end(lines, i)
            out += instrument_function(lines[i : end + 1], counts)
            i = end + 1
        else:
            out.append(lines[i])
            i += 1
    return out, counts


def insert_after_last(lines, prefix, items):
    index = max(i for i, line in enumerate(lines) if line.startswith(prefix))
    lines[index + 1 : index + 1] = items


def main():
    source, target = sys.argv[1:]
    text = open(source).read()
    if re.search(r"\$__(fuel|depth|refuel|fill|copy|f)\b", text):
        sys.exit("the module already names $__fuel, $__depth, $__refuel, $__fill, $__copy or $__f")
    if re.search(r"^\s*(return_call\w*|try\w*|throw\w*|delegate|rethrow)\b", text, re.MULTILINE):
        sys.exit("the module has tail calls or exceptions, which leave a function without storing its budget")
    lines, counts = instrument(text.split("\n"))
    insert_after_last(lines, "  (import ", IMPORTS)
    insert_after_last(lines, "  (global ", GLOBALS)
    insert_after_last(lines, "  (export ", EXPORTS)
    open(target, "w").write("\n".join(lines))
    print(
        f"budget checks at {counts['loops']} loop headers and {counts['functions']} function entries, "
        f"{counts['local']} functions with loops counting in a local stored around {counts['calls']} calls, "
        f"{counts['bulk']} memory.fill and memory.copy through the host"
    )


main()
