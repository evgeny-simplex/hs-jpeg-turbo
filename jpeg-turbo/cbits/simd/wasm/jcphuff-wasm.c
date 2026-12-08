#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jsimd.h"

#include <wasm_simd128.h>

typedef struct {
  const JCOEF *block;
  const int *order;
  int start, end;
  int contiguous;
} Coefficients;

static Coefficients coefficients_of(const JCOEF *block, const int *jpeg_natural_order_start, int Sl)
{
  const JUINTPTR at = (JUINTPTR)jpeg_natural_order_start, identity = (JUINTPTR)jpeg_identity_order;
  const int contiguous = at >= identity && at <= identity + (DCTSIZE2 - DCTSIZE) * sizeof(int);
  const int start = contiguous ? (int)((at - identity) / sizeof(int)) : 0;
  Coefficients c = { block, jpeg_natural_order_start, start, start + Sl, contiguous };

  return c;
}

static int position_of(const Coefficients *c, int k)
{
  return c->contiguous && c->start + k > DCTSIZE2 - DCTSIZE ? DCTSIZE2 - DCTSIZE : c->start + k;
}

static v128_t coefficients_at(const Coefficients *c, int k, int position)
{
  const int count = c->end - position;
  JCOEF lanes[DCTSIZE] = { 0 };
  int i;

  if (c->contiguous)
    return wasm_v128_and(wasm_v128_load(c->block + position), wasm_i16x8_lt(wasm_i16x8_make(0, 1, 2, 3, 4, 5, 6, 7), wasm_i16x8_splat(count)));
  if (count >= DCTSIZE)
    return wasm_i16x8_make(c->block[c->order[k]], c->block[c->order[k + 1]], c->block[c->order[k + 2]], c->block[c->order[k + 3]],
                           c->block[c->order[k + 4]], c->block[c->order[k + 5]], c->block[c->order[k + 6]], c->block[c->order[k + 7]]);
  for (i = 0; i < count; i++)
    lanes[i] = c->block[c->order[k + i]];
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
  const Coefficients c = coefficients_of(block, jpeg_natural_order_start, Sl);
  const v128_t zero = wasm_i16x8_splat(0);
  unsigned long long nonzero = 0;
  int k;

  for (k = 0; k < Sl; k += DCTSIZE) {
    const int position = position_of(&c, k), offset = position - c.start;
    const v128_t coefs = coefficients_at(&c, k, position);
    const v128_t absolute = wasm_u16x8_shr(wasm_i16x8_abs(coefs), Al);

    wasm_v128_store(values + offset, absolute);
    wasm_v128_store(values + DCTSIZE2 + offset, wasm_v128_xor(absolute, wasm_i16x8_shr(coefs, 15)));
    nonzero |= (unsigned long long)(~wasm_i16x8_bitmask(wasm_i16x8_eq(absolute, zero)) & 0xFF) << offset;
  }
  store_bits(zerobits, 0, nonzero);
}

GLOBAL(int)
jsimd_encode_mcu_AC_refine_prepare_wasm(const JCOEF *block, const int *jpeg_natural_order_start, int Sl, int Al, UJCOEF *absvalues,
                                        size_t *bits)
{
  const Coefficients c = coefficients_of(block, jpeg_natural_order_start, Sl);
  const v128_t zero = wasm_i16x8_splat(0), one = wasm_i16x8_splat(1);
  unsigned long long nonzero = 0, positive = 0, ones = 0, lanes;
  int k;

  for (k = 0; k < Sl; k += DCTSIZE) {
    const int position = position_of(&c, k), offset = position - c.start;
    const v128_t coefs = coefficients_at(&c, k, position);
    const v128_t absolute = wasm_u16x8_shr(wasm_i16x8_abs(coefs), Al);

    wasm_v128_store(absvalues + offset, absolute);
    lanes = ~wasm_i16x8_bitmask(wasm_i16x8_eq(absolute, zero)) & 0xFF;
    nonzero |= lanes << offset;
    positive |= (lanes & ~(unsigned long long)wasm_i16x8_bitmask(coefs)) << offset;
    ones |= (unsigned long long)wasm_i16x8_bitmask(wasm_i16x8_eq(absolute, one)) << offset;
  }
  store_bits(bits, 0, nonzero);
  store_bits(bits, 1, positive);
  return ones ? 63 - __builtin_clzll(ones) : 0;
}
