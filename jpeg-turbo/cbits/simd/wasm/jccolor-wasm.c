#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jsimd.h"

#include <wasm_simd128.h>

#define F_0_298  19595
#define F_0_587  38470
#define F_0_113  7471
#define F_0_168  11059
#define F_0_331  21709
#define F_0_500  32768
#define F_0_418  27439
#define F_0_081  5329
#define Y_BIAS  32768
#define C_BIAS  ((128 << 16) + 32767)

typedef struct {
  v128_t low, high;
} samples16;

static inline v128_t times(v128_t x, int low, uint16_t c)
{
  return low ? wasm_u32x4_extmul_low_u16x8(x, wasm_u16x8_splat(c)) : wasm_u32x4_extmul_high_u16x8(x, wasm_u16x8_splat(c));
}

static inline v128_t luma(v128_t r, v128_t g, v128_t b, int low)
{
  return wasm_i32x4_add(wasm_i32x4_add(times(r, low, F_0_298), times(g, low, F_0_587)), wasm_i32x4_add(times(b, low, F_0_113), wasm_i32x4_splat(Y_BIAS)));
}

static inline v128_t blue_chroma(v128_t r, v128_t g, v128_t b, int low)
{
  return wasm_i32x4_sub(wasm_i32x4_add(wasm_i32x4_splat(C_BIAS), times(b, low, F_0_500)), wasm_i32x4_add(times(r, low, F_0_168), times(g, low, F_0_331)));
}

static inline v128_t red_chroma(v128_t r, v128_t g, v128_t b, int low)
{
  return wasm_i32x4_sub(wasm_i32x4_add(wasm_i32x4_splat(C_BIAS), times(r, low, F_0_500)), wasm_i32x4_add(times(g, low, F_0_418), times(b, low, F_0_081)));
}

static inline v128_t pack(v128_t q0, v128_t q1, v128_t q2, v128_t q3)
{
  return wasm_u8x16_narrow_i16x8(wasm_i16x8_narrow_i32x4(wasm_u32x4_shr(q0, 16), wasm_u32x4_shr(q1, 16)),
                                 wasm_i16x8_narrow_i32x4(wasm_u32x4_shr(q2, 16), wasm_u32x4_shr(q3, 16)));
}

static inline samples16 widen(v128_t bytes)
{
  samples16 s = { wasm_u16x8_extend_low_u8x16(bytes), wasm_u16x8_extend_high_u8x16(bytes) };

  return s;
}

static inline v128_t byte_of_pixels(const JSAMPLE *inptr, int offset)
{
  return wasm_v128_and(wasm_u32x4_shr(wasm_v128_load(inptr), 8 * offset), wasm_i32x4_splat(0xFF));
}

static inline samples16 channel4(const JSAMPLE *inptr, int offset)
{
  samples16 s = { wasm_i16x8_narrow_i32x4(byte_of_pixels(inptr, offset), byte_of_pixels(inptr + 16, offset)),
                  wasm_i16x8_narrow_i32x4(byte_of_pixels(inptr + 32, offset), byte_of_pixels(inptr + 48, offset)) };

  return s;
}

static __attribute__((always_inline)) inline void convert16(const JSAMPLE *inptr, JSAMPLE *outptr0, JSAMPLE *outptr1, JSAMPLE *outptr2,
                                                            int pixel_size, int red, int green, int blue)
{
  samples16 planes[4], r, g, b;

  if (pixel_size == 3) {
    const v128_t v0 = wasm_v128_load(inptr), v1 = wasm_v128_load(inptr + 16), v2 = wasm_v128_load(inptr + 32);

    planes[0] = widen(wasm_i8x16_shuffle(wasm_i8x16_shuffle(v0, v1, 0, 3, 6, 9, 12, 15, 18, 21, 24, 27, 30, 0, 0, 0, 0, 0), v2,
                                         0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 17, 20, 23, 26, 29));
    planes[1] = widen(wasm_i8x16_shuffle(wasm_i8x16_shuffle(v0, v1, 1, 4, 7, 10, 13, 16, 19, 22, 25, 28, 31, 0, 0, 0, 0, 0), v2,
                                         0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 18, 21, 24, 27, 30));
    planes[2] = widen(wasm_i8x16_shuffle(wasm_i8x16_shuffle(v0, v1, 2, 5, 8, 11, 14, 17, 20, 23, 26, 29, 0, 0, 0, 0, 0, 0), v2,
                                         0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 19, 22, 25, 28, 31));
  } else {
    planes[0] = channel4(inptr, 0);
    planes[1] = channel4(inptr, 1);
    planes[2] = channel4(inptr, 2);
    planes[3] = channel4(inptr, 3);
  }
  r = planes[red];
  g = planes[green];
  b = planes[blue];
  wasm_v128_store(outptr0, pack(luma(r.low, g.low, b.low, 1), luma(r.low, g.low, b.low, 0), luma(r.high, g.high, b.high, 1),
                                luma(r.high, g.high, b.high, 0)));
  wasm_v128_store(outptr1, pack(blue_chroma(r.low, g.low, b.low, 1), blue_chroma(r.low, g.low, b.low, 0), blue_chroma(r.high, g.high, b.high, 1),
                                blue_chroma(r.high, g.high, b.high, 0)));
  wasm_v128_store(outptr2, pack(red_chroma(r.low, g.low, b.low, 1), red_chroma(r.low, g.low, b.low, 0), red_chroma(r.high, g.high, b.high, 1),
                                red_chroma(r.high, g.high, b.high, 0)));
}

static __attribute__((always_inline)) inline void convert(JDIMENSION image_width, JSAMPARRAY input_buf, JSAMPIMAGE output_buf, JDIMENSION output_row,
                                                          int num_rows, int pixel_size, int red, int green, int blue)
{
  JSAMPLE tail_in[16 * 4] = { 0 }, tail_out[3][16];
  JSAMPROW inptr, outptr0, outptr1, outptr2;
  JDIMENSION col, remaining;

  while (--num_rows >= 0) {
    inptr = *input_buf++;
    outptr0 = output_buf[0][output_row];
    outptr1 = output_buf[1][output_row];
    outptr2 = output_buf[2][output_row];
    output_row++;
    for (col = 0; image_width - col >= 16; col += 16)
      convert16(inptr + col * pixel_size, outptr0 + col, outptr1 + col, outptr2 + col, pixel_size, red, green, blue);
    remaining = image_width - col;
    if (remaining) {
      memcpy(tail_in, inptr + col * pixel_size, remaining * pixel_size);
      convert16(tail_in, tail_out[0], tail_out[1], tail_out[2], pixel_size, red, green, blue);
      memcpy(outptr0 + col, tail_out[0], remaining);
      memcpy(outptr1 + col, tail_out[1], remaining);
      memcpy(outptr2 + col, tail_out[2], remaining);
    }
  }
}

GLOBAL(void)
jsimd_rgb_ycc_convert_wasm(j_compress_ptr cinfo, JSAMPARRAY input_buf, JSAMPIMAGE output_buf, JDIMENSION output_row, int num_rows)
{
  const JDIMENSION width = cinfo->image_width;

  switch (cinfo->in_color_space) {
  case JCS_EXT_RGB:
    convert(width, input_buf, output_buf, output_row, num_rows, EXT_RGB_PIXELSIZE, EXT_RGB_RED, EXT_RGB_GREEN, EXT_RGB_BLUE);
    break;
  case JCS_EXT_RGBX:
  case JCS_EXT_RGBA:
    convert(width, input_buf, output_buf, output_row, num_rows, EXT_RGBX_PIXELSIZE, EXT_RGBX_RED, EXT_RGBX_GREEN, EXT_RGBX_BLUE);
    break;
  case JCS_EXT_BGR:
    convert(width, input_buf, output_buf, output_row, num_rows, EXT_BGR_PIXELSIZE, EXT_BGR_RED, EXT_BGR_GREEN, EXT_BGR_BLUE);
    break;
  case JCS_EXT_BGRX:
  case JCS_EXT_BGRA:
    convert(width, input_buf, output_buf, output_row, num_rows, EXT_BGRX_PIXELSIZE, EXT_BGRX_RED, EXT_BGRX_GREEN, EXT_BGRX_BLUE);
    break;
  case JCS_EXT_XBGR:
  case JCS_EXT_ABGR:
    convert(width, input_buf, output_buf, output_row, num_rows, EXT_XBGR_PIXELSIZE, EXT_XBGR_RED, EXT_XBGR_GREEN, EXT_XBGR_BLUE);
    break;
  case JCS_EXT_XRGB:
  case JCS_EXT_ARGB:
    convert(width, input_buf, output_buf, output_row, num_rows, EXT_XRGB_PIXELSIZE, EXT_XRGB_RED, EXT_XRGB_GREEN, EXT_XRGB_BLUE);
    break;
  default:
    convert(width, input_buf, output_buf, output_row, num_rows, RGB_PIXELSIZE, RGB_RED, RGB_GREEN, RGB_BLUE);
    break;
  }
}
