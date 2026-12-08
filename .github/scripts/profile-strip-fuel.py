import re
import sys

GLOBAL_CHECK = re.compile(
    r"(?P<i>[ ]*)var_i(?P<a>\d+) = instance->w2c_0x5F_fuel;\n"
    r"(?P=i)var_i(?P<b>\d+) = 1u;\n"
    r"(?P=i)var_i(?P=a) -= var_i(?P=b);\n"
    r"(?P=i)instance->w2c_0x5F_fuel = var_i(?P=a);\n"
    r"(?P=i)var_i(?P=a) = instance->w2c_0x5F_fuel;\n"
    r"(?P=i)var_i(?P=b) = 0u;\n"
    r"(?P=i)var_i(?P=a) = \(u32\)\(\(s32\)var_i(?P=a) < \(s32\)var_i(?P=b)\);\n"
    r"(?P=i)if \(var_i(?P=a)\) \{\n"
    r"(?P=i)  var_i(?P=a) = w2c_env_refuel\(instance->w2c_env_instance\);\n"
    r"(?:(?P=i)  wasm_rt_local_memory_size = \(instance->w2c_env_memory\)->size;\n)?"
    r"(?P=i)  instance->w2c_0x5F_fuel = var_i(?P=a);\n"
    r"(?P=i)\}\n"
)

LOCAL_CHECK = re.compile(
    r"(?P<i>[ ]*)var_i(?P<a>\d+) = var_0x5F_f;\n"
    r"(?P=i)var_i(?P<b>\d+) = 1u;\n"
    r"(?P=i)var_i(?P=a) -= var_i(?P=b);\n"
    r"(?P=i)var_0x5F_f = var_i(?P=a);\n"
    r"(?P=i)var_i(?P=b) = 0u;\n"
    r"(?P=i)var_i(?P=a) = \(u32\)\(\(s32\)var_i(?P=a) < \(s32\)var_i(?P=b)\);\n"
    r"(?P=i)if \(var_i(?P=a)\) \{\n"
    r"(?P=i)  var_i(?P=a) = w2c_env_refuel\(instance->w2c_env_instance\);\n"
    r"(?:(?P=i)  wasm_rt_local_memory_size = \(instance->w2c_env_memory\)->size;\n)?"
    r"(?P=i)  var_0x5F_f = var_i(?P=a);\n"
    r"(?P=i)\}\n"
)

LOAD = re.compile(r"(?P<i>[ ]*)var_i(?P<a>\d+) = instance->w2c_0x5F_fuel;\n(?P=i)var_0x5F_f = var_i(?P=a);\n")

STORE = re.compile(r"(?P<i>[ ]*)var_i(?P<a>\d+) = var_0x5F_f;\n(?P=i)instance->w2c_0x5F_fuel = var_i(?P=a);\n")

source, target = sys.argv[1:]
text = open(source).read()
counts = []
for pattern in (GLOBAL_CHECK, LOCAL_CHECK, LOAD, STORE):
    text, count = pattern.subn("", text)
    counts.append(count)
open(target, "w").write(text)
print(f"removed: {counts[0]} global checks, {counts[1]} local checks, {counts[2]} loads, {counts[3]} stores; "
      f"remaining references to the fuel global: {text.count('w2c_0x5F_fuel')}, to the local: {text.count('var_0x5F_f')}")
