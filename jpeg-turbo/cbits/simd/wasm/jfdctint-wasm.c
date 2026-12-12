#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jsimd.h"
#include "jdct.h"

#include <wasm_simd128.h>

#define CONST_BITS  13
#define PASS1_BITS  2

#define F_0_298  2446
#define F_0_390  3196
#define F_0_541  4433
#define F_0_765  6270
#define F_0_899  7373
#define F_1_175  9633
#define F_1_501  12299
#define F_1_847  15137
#define F_1_961  16069
#define F_2_053  16819
#define F_2_562  20995
#define F_3_072  25172

typedef struct {
  v128_t low, high;
} products;

static inline products times(v128_t x, int16_t c)
{
  const v128_t splat = wasm_i16x8_splat(c);
  products p = { wasm_i32x4_extmul_low_i16x8(x, splat), wasm_i32x4_extmul_high_i16x8(x, splat) };

  return p;
}

static inline products plus(products a, products b)
{
  products p = { wasm_i32x4_add(a.low, b.low), wasm_i32x4_add(a.high, b.high) };

  return p;
}

static inline v128_t descale(products p, int n)
{
  const v128_t round = wasm_i32x4_splat(1 << (n - 1));

  return wasm_i16x8_narrow_i32x4(wasm_i32x4_shr(wasm_i32x4_add(p.low, round), n), wasm_i32x4_shr(wasm_i32x4_add(p.high, round), n));
}

static inline void transpose(v128_t v[DCTSIZE])
{
  const v128_t a0 = wasm_i16x8_shuffle(v[0], v[1], 0, 8, 1, 9, 2, 10, 3, 11), a1 = wasm_i16x8_shuffle(v[0], v[1], 4, 12, 5, 13, 6, 14, 7, 15);
  const v128_t a2 = wasm_i16x8_shuffle(v[2], v[3], 0, 8, 1, 9, 2, 10, 3, 11), a3 = wasm_i16x8_shuffle(v[2], v[3], 4, 12, 5, 13, 6, 14, 7, 15);
  const v128_t a4 = wasm_i16x8_shuffle(v[4], v[5], 0, 8, 1, 9, 2, 10, 3, 11), a5 = wasm_i16x8_shuffle(v[4], v[5], 4, 12, 5, 13, 6, 14, 7, 15);
  const v128_t a6 = wasm_i16x8_shuffle(v[6], v[7], 0, 8, 1, 9, 2, 10, 3, 11), a7 = wasm_i16x8_shuffle(v[6], v[7], 4, 12, 5, 13, 6, 14, 7, 15);
  const v128_t b0 = wasm_i32x4_shuffle(a0, a2, 0, 4, 1, 5), b1 = wasm_i32x4_shuffle(a0, a2, 2, 6, 3, 7);
  const v128_t b2 = wasm_i32x4_shuffle(a1, a3, 0, 4, 1, 5), b3 = wasm_i32x4_shuffle(a1, a3, 2, 6, 3, 7);
  const v128_t b4 = wasm_i32x4_shuffle(a4, a6, 0, 4, 1, 5), b5 = wasm_i32x4_shuffle(a4, a6, 2, 6, 3, 7);
  const v128_t b6 = wasm_i32x4_shuffle(a5, a7, 0, 4, 1, 5), b7 = wasm_i32x4_shuffle(a5, a7, 2, 6, 3, 7);

  v[0] = wasm_i64x2_shuffle(b0, b4, 0, 2);
  v[1] = wasm_i64x2_shuffle(b0, b4, 1, 3);
  v[2] = wasm_i64x2_shuffle(b1, b5, 0, 2);
  v[3] = wasm_i64x2_shuffle(b1, b5, 1, 3);
  v[4] = wasm_i64x2_shuffle(b2, b6, 0, 2);
  v[5] = wasm_i64x2_shuffle(b2, b6, 1, 3);
  v[6] = wasm_i64x2_shuffle(b3, b7, 0, 2);
  v[7] = wasm_i64x2_shuffle(b3, b7, 1, 3);
}

static inline v128_t rounded_shift(v128_t x, int n)
{
  return wasm_i16x8_add(wasm_i16x8_shr(x, n), wasm_v128_and(wasm_i16x8_shr(x, n - 1), wasm_i16x8_splat(1)));
}

static __attribute__((always_inline)) inline void pass(v128_t v[DCTSIZE], int first)
{
  const int descale_bits = first ? CONST_BITS - PASS1_BITS : CONST_BITS + PASS1_BITS;
  const v128_t tmp0 = wasm_i16x8_add(v[0], v[7]), tmp7 = wasm_i16x8_sub(v[0], v[7]);
  const v128_t tmp1 = wasm_i16x8_add(v[1], v[6]), tmp6 = wasm_i16x8_sub(v[1], v[6]);
  const v128_t tmp2 = wasm_i16x8_add(v[2], v[5]), tmp5 = wasm_i16x8_sub(v[2], v[5]);
  const v128_t tmp3 = wasm_i16x8_add(v[3], v[4]), tmp4 = wasm_i16x8_sub(v[3], v[4]);
  const v128_t tmp10 = wasm_i16x8_add(tmp0, tmp3), tmp13 = wasm_i16x8_sub(tmp0, tmp3);
  const v128_t tmp11 = wasm_i16x8_add(tmp1, tmp2), tmp12 = wasm_i16x8_sub(tmp1, tmp2);
  const products z1 = times(wasm_i16x8_add(tmp12, tmp13), F_0_541);
  const v128_t z3 = wasm_i16x8_add(tmp4, tmp6), z4 = wasm_i16x8_add(tmp5, tmp7);
  const products z5 = plus(times(z3, F_1_175), times(z4, F_1_175));
  const products odd1 = times(wasm_i16x8_add(tmp4, tmp7), -F_0_899), odd2 = times(wasm_i16x8_add(tmp5, tmp6), -F_2_562);
  const products odd3 = plus(times(z3, -F_1_961), z5), odd4 = plus(times(z4, -F_0_390), z5);

  if (first) {
    v[0] = wasm_i16x8_shl(wasm_i16x8_add(tmp10, tmp11), PASS1_BITS);
    v[4] = wasm_i16x8_shl(wasm_i16x8_sub(tmp10, tmp11), PASS1_BITS);
  } else {
    v[0] = rounded_shift(wasm_i16x8_add(tmp10, tmp11), PASS1_BITS);
    v[4] = rounded_shift(wasm_i16x8_sub(tmp10, tmp11), PASS1_BITS);
  }
  v[2] = descale(plus(z1, times(tmp13, F_0_765)), descale_bits);
  v[6] = descale(plus(z1, times(tmp12, -F_1_847)), descale_bits);
  v[7] = descale(plus(plus(times(tmp4, F_0_298), odd1), odd3), descale_bits);
  v[5] = descale(plus(plus(times(tmp5, F_2_053), odd2), odd4), descale_bits);
  v[3] = descale(plus(plus(times(tmp6, F_3_072), odd2), odd3), descale_bits);
  v[1] = descale(plus(plus(times(tmp7, F_1_501), odd1), odd4), descale_bits);
}

GLOBAL(void)
jsimd_fdct_islow_wasm(DCTELEM *data)
{
  v128_t v[DCTSIZE];
  int i;

  for (i = 0; i < DCTSIZE; i++)
    v[i] = wasm_v128_load(data + i * DCTSIZE);
  transpose(v);
  pass(v, 1);
  transpose(v);
  pass(v, 0);
  for (i = 0; i < DCTSIZE; i++)
    wasm_v128_store(data + i * DCTSIZE, v[i]);
}
