import sys

ANCHOR = "// When using guard pages, reads have to be immediately consumed"
UNCHECKED = "#undef MEMCHECK_DEFAULT32\n#define MEMCHECK_DEFAULT32(mem, local_memory_size, a, t)\n#undef MEMCHECK_GENERAL\n#define MEMCHECK_GENERAL(mem, a, t)\n\n"

source, target = sys.argv[1:]
text = open(source).read()
if text.count(ANCHOR) != 1:
    sys.exit("the memory check macros were not found")
open(target, "w").write(text.replace(ANCHOR, UNCHECKED + ANCHOR))
print("memory bounds checks removed")
