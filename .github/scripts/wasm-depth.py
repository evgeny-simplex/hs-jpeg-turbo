import re
import sys

GLOBAL = "  (global $__depth (mut i32) (i32.const 0))"

EXPORT = '  (export "depth" (global $__depth))'


def insert_after_last(lines, prefix, item):
    index = max(i for i, line in enumerate(lines) if line.startswith(prefix))
    lines.insert(index + 1, item)


def main():
    source, target = sys.argv[1:]
    text = open(source).read()
    if re.search(r"\$__depth\b", text):
        sys.exit("the module already names $__depth")
    lines = text.split("\n")
    insert_after_last(lines, "  (global ", GLOBAL)
    insert_after_last(lines, "  (export ", EXPORT)
    open(target, "w").write("\n".join(lines))


main()
