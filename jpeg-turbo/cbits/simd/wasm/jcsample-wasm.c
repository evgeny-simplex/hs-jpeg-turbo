#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jsimd.h"

#include <wasm_simd128.h>

static void expand_right_edge(JSAMPARRAY image_data, int num_rows, JDIMENSION input_cols, JDIMENSION output_cols)
{
  int row;

  if (output_cols > input_cols)
    for (row = 0; row < num_rows; row++)
      memset(image_data[row] + input_cols, image_data[row][input_cols - 1], output_cols - input_cols);
}

GLOBAL(void)
jsimd_h2v1_downsample_wasm(JDIMENSION image_width, int max_v_samp_factor, JDIMENSION v_samp_factor, JDIMENSION width_in_blocks,
                           JSAMPARRAY input_data, JSAMPARRAY output_data)
{
  const JDIMENSION output_cols = width_in_blocks * DCTSIZE;
  const v128_t bias = wasm_i32x4_splat(0x00010000);
  JDIMENSION outrow, outcol;

  expand_right_edge(input_data, max_v_samp_factor, image_width, output_cols * 2);
  for (outrow = 0; outrow < v_samp_factor; outrow++) {
    JSAMPROW inptr = input_data[outrow], outptr = output_data[outrow];

    for (outcol = 0; outcol < output_cols; outcol += 8) {
      const v128_t sums = wasm_i16x8_add(wasm_u16x8_extadd_pairwise_u8x16(wasm_v128_load(inptr + 2 * outcol)), bias);

      wasm_v128_store64_lane(outptr + outcol, wasm_u8x16_narrow_i16x8(wasm_u16x8_shr(sums, 1), sums), 0);
    }
  }
}

GLOBAL(void)
jsimd_h2v2_downsample_wasm(JDIMENSION image_width, int max_v_samp_factor, JDIMENSION v_samp_factor, JDIMENSION width_in_blocks,
                           JSAMPARRAY input_data, JSAMPARRAY output_data)
{
  const JDIMENSION output_cols = width_in_blocks * DCTSIZE;
  const v128_t bias = wasm_i32x4_splat(0x00020001);
  JDIMENSION outrow, outcol;

  expand_right_edge(input_data, max_v_samp_factor, image_width, output_cols * 2);
  for (outrow = 0; outrow < v_samp_factor; outrow++) {
    JSAMPROW inptr0 = input_data[2 * outrow], inptr1 = input_data[2 * outrow + 1], outptr = output_data[outrow];

    for (outcol = 0; outcol < output_cols; outcol += 8) {
      const v128_t sums = wasm_i16x8_add(wasm_i16x8_add(wasm_u16x8_extadd_pairwise_u8x16(wasm_v128_load(inptr0 + 2 * outcol)),
                                                        wasm_u16x8_extadd_pairwise_u8x16(wasm_v128_load(inptr1 + 2 * outcol))),
                                         bias);

      wasm_v128_store64_lane(outptr + outcol, wasm_u8x16_narrow_i16x8(wasm_u16x8_shr(sums, 2), sums), 0);
    }
  }
}
