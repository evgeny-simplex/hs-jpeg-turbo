import re
import sys

CHECK = [
    "local.get $__f",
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

LOAD = ["global.get $__fuel", "local.set $__f"]

STORE = ["local.get $__f", "global.set $__fuel"]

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


def leaves_function(tokens, depth):
    return tokens[0] == "return" or (tokens[0] in ("br", "br_if", "br_table") and any(t.isdigit() and int(t) == depth for t in tokens[1:]))


def instrument(lines):
    out, counts, function = [], {"loops": 0, "functions": 0, "bulk": 0, "calls": 0, "exits": 0}, None
    for line in lines:
        stripped = line.lstrip()
        if function is None:
            out.append(line)
            if stripped.startswith("(func ") and balance(line) > 0:
                function = {"indent": line[: len(line) - len(stripped)] + "  ", "balance": balance(line), "body": False, "depth": 0}
            continue
        if not function["body"]:
            if stripped.startswith("(local"):
                out.append(line)
                function["balance"] += balance(line)
                if function["balance"] <= 0:
                    function = None
                continue
            out.append(function["indent"] + "(local $__f i32)")
            out.extend(function["indent"] + check for check in LOAD + CHECK)
            counts["functions"] += 1
            function["body"] = True
        line, replaced = re.subn(r"^(\s*)memory\.(fill|copy)\b", r"\1call $__\2", line)
        counts["bulk"] += replaced
        stripped = line.lstrip()
        indent = line[: len(line) - len(stripped)]
        function["balance"] += balance(line)
        if function["balance"] < 0 or (function["balance"] == 0 and not line.endswith(")")):
            sys.exit(f"unexpected end of a function: {line}")
        instruction = line[:-1] if function["balance"] == 0 else line
        tokens = instruction.split() or [""]
        if tokens[0] in ("return_call", "return_call_indirect"):
            sys.exit(f"tail calls are not instrumented: {line}")
        if tokens[0] in ("call", "call_indirect"):
            out.extend(indent + check for check in STORE)
            out.append(instruction)
            out.extend(indent + check for check in LOAD)
            counts["calls"] += 1
        elif leaves_function(tokens, function["depth"]):
            out.extend(indent + check for check in STORE)
            out.append(instruction)
            counts["exits"] += 1
        else:
            out.append(instruction)
        if tokens[0] in ("block", "loop", "if"):
            function["depth"] += 1
        elif tokens[0] == "end":
            function["depth"] -= 1
        if tokens[0] == "loop":
            out.extend(indent + "  " + check for check in CHECK)
            counts["loops"] += 1
        if function["balance"] == 0:
            if function["depth"] != 0:
                sys.exit(f"unbalanced blocks at the end of a function: {line}")
            out.extend(function["indent"] + check for check in STORE)
            out[-1] += ")"
            counts["exits"] += 1
            function = None
    return out, counts


def insert_after_last(lines, prefix, items):
    index = max(i for i, line in enumerate(lines) if line.startswith(prefix))
    lines[index + 1 : index + 1] = items


def main():
    source, target = sys.argv[1:]
    text = open(source).read()
    if re.search(r"\$__(f|fuel|depth|refuel|fill|copy)\b", text):
        sys.exit("the module already names $__f, $__fuel, $__depth, $__refuel, $__fill or $__copy")
    lines, counts = instrument(text.split("\n"))
    insert_after_last(lines, "  (import ", IMPORTS)
    insert_after_last(lines, "  (global ", GLOBALS)
    insert_after_last(lines, "  (export ", EXPORTS)
    open(target, "w").write("\n".join(lines))
    print(
        f"budget checks at {counts['loops']} loop headers and {counts['functions']} function entries, "
        f"{counts['bulk']} memory.fill and memory.copy through the host; the counter is kept in a local of each function "
        f"and stored to the global before {counts['calls']} calls and at {counts['exits']} exits"
    )


main()
