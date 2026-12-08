import sys

source, target, kind, level, lfi = sys.argv[1:]
text = open(source).read()


def replace(old, new):
    global text
    if text.count(old) != 1:
        sys.exit(f"the cabal file has {text.count(old)} copies of {old!r}")
    text = text.replace(old, new)


options = "  cc-options: -O2 -ffp-contract=off -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128\n"
if kind == "wasm2c":
    replace(options, options.replace("-O2", f"-{level}"))
elif kind == "guard":
    replace(options, options.replace("-O2", f"-{level}").replace("-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1", "-DWASM_RT_MEMCHECK_GUARD_PAGES=1 -DWASM_RT_SKIP_SIGNAL_RECOVERY=1"))
elif kind == "lfi":
    replace(options, options.replace("-O2", f"-{level}"))
    replace("      cbits/host.c\n      cbits/module.c\n      cbits/wasm2c/wasm-rt-mem-impl.c\n", "      cbits/lfi-host.c\n      cbits/lfi-image.c\n")
    replace("    , vector\n  if os(android)", f"    , vector\n  extra-libraries: lfi stdc++\n  extra-lib-dirs: {lfi}/lib\n  if os(android)")
else:
    sys.exit(f"unknown kind {kind}")
open(target, "w").write(text)
