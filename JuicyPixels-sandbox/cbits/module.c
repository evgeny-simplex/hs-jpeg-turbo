#include "wasm-rt.h"

#if !WASM_RT_MEMCHECK_BOUNDS_CHECK || !WASM_RT_STACK_DEPTH_COUNT
#error "JuicyPixels-sandbox requires WASM_RT_MEMCHECK_BOUNDS_CHECK=1 and WASM_RT_STACK_DEPTH_COUNT=1"
#endif

#define wasm_rt_call_stack_depth (*w2c_image_depth(instance))
#define wasm_rt_grow_memory sandbox_grow_memory

uint64_t sandbox_grow_memory(wasm_rt_memory_t *memory, uint64_t delta);

#ifdef __clang__
struct w2c_env;

__attribute__((cold)) uint32_t w2c_env_refuel(struct w2c_env *env);
#endif

#include "image-wasm.c"
