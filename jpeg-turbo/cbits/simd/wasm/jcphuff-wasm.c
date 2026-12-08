#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jsimd.h"

#include <wasm_simd128.h>

static v128_t load_coefs(const JCOEF *block, const int *order, int count)
{
  JCOEF lanes[DCTSIZE] = { 0 };
  int i;

  if (count >= DCTSIZE)
    return wasm_i16x8_make(block[order[0]], block[order[1]], block[order[2]], block[order[3]], block[order[4]], block[order[5]],
                           block[order[6]], block[order[7]]);
  for (i = 0; i < count; i++)
    lanes[i] = block[order[i]];
  return wasm_v128_load(lanes);
}

static void store_bits(size_t *bits, int index, unsigned long long mask)
{
#if SIZEOF_SIZE_T == 4
  bits[2 * index] = (size_t)mask;
  bits[2 * index + 1] = (size_t)(mask >> 32);
#else
  bits[index] = (size_t)mask;
#endif
}

GLOBAL(void)
jsimd_encode_mcu_AC_first_prepare_wasm(const JCOEF *block, const int *jpeg_natural_order_start, int Sl, int Al, UJCOEF *values,
                                       size_t *zerobits)
{
  const v128_t zero = wasm_i16x8_splat(0);
  unsigned long long nonzero = 0;
  int k;

  for (k = 0; k < Sl; k += DCTSIZE) {
    const v128_t coefs = load_coefs(block, jpeg_natural_order_start + k, Sl - k);
    const v128_t absolute = wasm_u16x8_shr(wasm_i16x8_abs(coefs), Al);

    wasm_v128_store(values + k, absolute);
    wasm_v128_store(values + DCTSIZE2 + k, wasm_v128_xor(absolute, wasm_i16x8_shr(coefs, 15)));
    nonzero |= (unsigned long long)(~wasm_i16x8_bitmask(wasm_i16x8_eq(absolute, zero)) & 0xFF) << k;
  }
  store_bits(zerobits, 0, nonzero);
}

GLOBAL(int)
jsimd_encode_mcu_AC_refine_prepare_wasm(const JCOEF *block, const int *jpeg_natural_order_start, int Sl, int Al, UJCOEF *absvalues,
                                        size_t *bits)
{
  const v128_t zero = wasm_i16x8_splat(0), one = wasm_i16x8_splat(1);
  unsigned long long nonzero = 0, positive = 0, ones = 0, lanes;
  int k;

  for (k = 0; k < Sl; k += DCTSIZE) {
    const v128_t coefs = load_coefs(block, jpeg_natural_order_start + k, Sl - k);
    const v128_t absolute = wasm_u16x8_shr(wasm_i16x8_abs(coefs), Al);

    wasm_v128_store(absvalues + k, absolute);
    lanes = ~wasm_i16x8_bitmask(wasm_i16x8_eq(absolute, zero)) & 0xFF;
    nonzero |= lanes << k;
    positive |= (lanes & ~(unsigned long long)wasm_i16x8_bitmask(coefs)) << k;
    ones |= (unsigned long long)wasm_i16x8_bitmask(wasm_i16x8_eq(absolute, one)) << k;
  }
  store_bits(bits, 0, nonzero);
  store_bits(bits, 1, positive);
  return ones ? 63 - __builtin_clzll(ones) : 0;
}
