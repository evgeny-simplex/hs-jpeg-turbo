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
  const JCOEF *b = block;
  JCOEF *z = c->zigzag;

  c->block = block;
  c->order = jpeg_natural_order_start;
  c->start = jpeg_natural_order_start - jpeg_natural_order;
  if (c->start < 0 || c->start >= DCTSIZE2) {
    c->start = -1;
    return;
  }
  z[0] = b[0], z[1] = b[1], z[2] = b[8], z[3] = b[16], z[4] = b[9], z[5] = b[2], z[6] = b[3], z[7] = b[10];
  z[8] = b[17], z[9] = b[24], z[10] = b[32], z[11] = b[25], z[12] = b[18], z[13] = b[11], z[14] = b[4], z[15] = b[5];
  z[16] = b[12], z[17] = b[19], z[18] = b[26], z[19] = b[33], z[20] = b[40], z[21] = b[48], z[22] = b[41], z[23] = b[34];
  z[24] = b[27], z[25] = b[20], z[26] = b[13], z[27] = b[6], z[28] = b[7], z[29] = b[14], z[30] = b[21], z[31] = b[28];
  z[32] = b[35], z[33] = b[42], z[34] = b[49], z[35] = b[56], z[36] = b[57], z[37] = b[50], z[38] = b[43], z[39] = b[36];
  z[40] = b[29], z[41] = b[22], z[42] = b[15], z[43] = b[23], z[44] = b[30], z[45] = b[37], z[46] = b[44], z[47] = b[51];
  z[48] = b[58], z[49] = b[59], z[50] = b[52], z[51] = b[45], z[52] = b[38], z[53] = b[31], z[54] = b[39], z[55] = b[46];
  z[56] = b[53], z[57] = b[60], z[58] = b[61], z[59] = b[54], z[60] = b[47], z[61] = b[55], z[62] = b[62], z[63] = b[63];
  wasm_v128_store(z + DCTSIZE2, wasm_i16x8_splat(0));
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
