import re
import sys

GLOBAL = re.compile(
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

source, target = sys.argv[1:]
text, count = GLOBAL.subn("", open(source).read())
open(target, "w").write(text)
print(f"budget checks removed: {count}; remaining references to the fuel global: {text.count('w2c_0x5F_fuel')}")
