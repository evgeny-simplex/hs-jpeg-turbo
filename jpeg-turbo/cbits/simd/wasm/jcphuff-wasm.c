#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jsimd.h"

#include <wasm_simd128.h>

typedef struct {
  JCOEF zigzag[DCTSIZE2 + DCTSIZE];
  ptrdiff_t start;
  const JCOEF *block;
  const int *order;
} Coefficients;

static void read_coefficients(Coefficients *c, const JCOEF *block, const int *jpeg_natural_order_start)
{
  JCOEF *zigzag = c->zigzag;
  v128_t row[DCTSIZE];
  int i;

  c->block = block;
  c->order = jpeg_natural_order_start;
  c->start = jpeg_natural_order_start - jpeg_natural_order;
  if (c->start < 0 || c->start >= DCTSIZE2) {
    c->start = -1;
    return;
  }
  for (i = 0; i < DCTSIZE; i++)
    row[i] = wasm_v128_load(block + DCTSIZE * i);
  wasm_v128_store(zigzag + 0, wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[0], row[1], 0, 1, 8, 0, 9, 2, 3, 10), row[2], 0, 1, 2, 8, 4, 5, 6, 7));
  wasm_v128_store(zigzag + 8, wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[2], row[3], 1, 8, 0, 9, 2, 0, 0, 0), row[4], 0, 1, 8, 3, 4, 5, 6, 7),
                                                                    row[1], 0, 1, 2, 3, 4, 11, 6, 7),
                                                 row[0], 0, 1, 2, 3, 4, 5, 12, 13));
  wasm_v128_store(zigzag + 16,
                  wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[1], row[2], 4, 11, 0, 0, 0, 0, 0, 0), row[3], 0, 1, 10, 3, 4, 5, 6, 7),
                                                                           row[4], 0, 1, 2, 9, 4, 5, 6, 10),
                                                        row[5], 0, 1, 2, 3, 8, 5, 9, 7),
                                     row[6], 0, 1, 2, 3, 4, 8, 6, 7));
  wasm_v128_store(zigzag + 24, wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[3], row[2], 3, 12, 0, 0, 0, 0, 13, 4), row[1], 0, 1, 13, 3, 4, 14, 6, 7), row[0], 0, 1, 2,
                                                 14, 15, 5, 6, 7));
  wasm_v128_store(zigzag + 32, wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[4], row[5], 3, 10, 0, 0, 0, 0, 11, 4), row[6], 0, 1, 9, 3, 4, 10, 6, 7), row[7], 0, 1, 2,
                                                 8, 9, 5, 6, 7));
  wasm_v128_store(zigzag + 40,
                  wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[3], row[2], 5, 14, 0, 15, 6, 0, 0, 0), row[1], 0, 1, 15, 3, 4, 5, 6, 7),
                                                                           row[4], 0, 1, 2, 3, 4, 13, 6, 7),
                                                        row[5], 0, 1, 2, 3, 4, 5, 12, 7),
                                     row[6], 0, 1, 2, 3, 4, 5, 6, 11));
  wasm_v128_store(zigzag + 48, wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[7], row[6], 2, 3, 12, 0, 0, 0, 0, 0), row[5], 0, 1, 2, 13, 4, 5, 6, 14),
                                                                    row[4], 0, 1, 2, 3, 14, 5, 15, 7),
                                                 row[3], 0, 1, 2, 3, 4, 15, 6, 7));
  wasm_v128_store(zigzag + 56, wasm_i16x8_shuffle(wasm_i16x8_shuffle(row[6], row[7], 5, 12, 13, 6, 0, 7, 14, 15), row[5], 0, 1, 2, 3, 15, 5, 6, 7));
  wasm_v128_store(zigzag + DCTSIZE2, wasm_i16x8_splat(0));
}

static v128_t coefficients_at(const Coefficients *c, int k, int count)
{
  JCOEF lanes[DCTSIZE] = { 0 };
  int i;

  if (c->start >= 0)
    return wasm_v128_and(wasm_v128_load(c->zigzag + c->start + k), wasm_i16x8_lt(wasm_i16x8_make(0, 1, 2, 3, 4, 5, 6, 7), wasm_i16x8_splat(count)));
  if (count >= DCTSIZE)
    return wasm_i16x8_make(c->block[c->order[k]], c->block[c->order[k + 1]], c->block[c->order[k + 2]], c->block[c->order[k + 3]], c->block[c->order[k + 4]],
                           c->block[c->order[k + 5]], c->block[c->order[k + 6]], c->block[c->order[k + 7]]);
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
  const v128_t zero = wasm_i16x8_splat(0);
  unsigned long long nonzero = 0;
  Coefficients c;
  int k;

  read_coefficients(&c, block, jpeg_natural_order_start);
  for (k = 0; k < Sl; k += DCTSIZE) {
    const v128_t coefs = coefficients_at(&c, k, Sl - k);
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
  Coefficients c;
  int k;

  read_coefficients(&c, block, jpeg_natural_order_start);
  for (k = 0; k < Sl; k += DCTSIZE) {
    const v128_t coefs = coefficients_at(&c, k, Sl - k);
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
