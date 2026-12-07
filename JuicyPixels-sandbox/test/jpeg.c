#include <stdio.h>
#include "jpeglib.h"

typedef struct {
  struct jpeg_compress_struct cinfo;
  struct jpeg_error_mgr jerr;
  unsigned long size;
} Encoder;

static void start_jpeg(Encoder *encoder, unsigned char **jpeg, int width, int height, int components, J_COLOR_SPACE space)
{
  encoder->size = 0;
  encoder->cinfo.err = jpeg_std_error(&encoder->jerr);
  jpeg_create_compress(&encoder->cinfo);
  *jpeg = NULL;
  jpeg_mem_dest(&encoder->cinfo, jpeg, &encoder->size);
  encoder->cinfo.image_width = width;
  encoder->cinfo.image_height = height;
  encoder->cinfo.input_components = components;
  encoder->cinfo.in_color_space = space;
  jpeg_c_set_int_param(&encoder->cinfo, JINT_COMPRESS_PROFILE, JCP_FASTEST);
  jpeg_set_defaults(&encoder->cinfo);
}

static unsigned long finish_jpeg(Encoder *encoder, const unsigned char *pixels)
{
  const size_t stride = (size_t)encoder->cinfo.image_width * encoder->cinfo.input_components;
  JSAMPROW row;

  jpeg_start_compress(&encoder->cinfo, TRUE);
  while (encoder->cinfo.next_scanline < encoder->cinfo.image_height) {
    row = (JSAMPROW)(pixels + encoder->cinfo.next_scanline * stride);
    jpeg_write_scanlines(&encoder->cinfo, &row, 1);
  }
  jpeg_finish_compress(&encoder->cinfo);
  jpeg_destroy_compress(&encoder->cinfo);
  return encoder->size;
}

static const unsigned char grey[64];

unsigned long progressive_jpeg(unsigned char **jpeg)
{
  jpeg_scan_info scans[2] = { { 1, { 0 }, 0, 0, 0, 0 }, { 1, { 0 }, 1, 63, 0, 0 } };
  Encoder encoder;

  start_jpeg(&encoder, jpeg, 8, 8, 1, JCS_GRAYSCALE);
  encoder.cinfo.scan_info = scans;
  encoder.cinfo.num_scans = 2;
  return finish_jpeg(&encoder, grey);
}

unsigned long lossless_jpeg(unsigned char **jpeg)
{
  Encoder encoder;

  start_jpeg(&encoder, jpeg, 8, 8, 1, JCS_GRAYSCALE);
  jpeg_enable_lossless(&encoder.cinfo, 1, 0);
  return finish_jpeg(&encoder, grey);
}

unsigned long rgb_jpeg(const unsigned char *pixels, int width, int height, int restart_rows, unsigned char **jpeg)
{
  Encoder encoder;

  start_jpeg(&encoder, jpeg, width, height, 3, JCS_RGB);
  jpeg_set_quality(&encoder.cinfo, 90, TRUE);
  encoder.cinfo.restart_in_rows = restart_rows;
  return finish_jpeg(&encoder, pixels);
}

unsigned long sampled_jpeg(const unsigned char *pixels, int width, int height, int components, int h_sampling, int v_sampling, int progressive,
                           unsigned char **jpeg)
{
  Encoder encoder;

  start_jpeg(&encoder, jpeg, width, height, components, components == 1 ? JCS_GRAYSCALE : JCS_RGB);
  jpeg_set_quality(&encoder.cinfo, 90, TRUE);
  encoder.cinfo.comp_info[0].h_samp_factor = h_sampling;
  encoder.cinfo.comp_info[0].v_samp_factor = v_sampling;
  if (progressive)
    jpeg_simple_progression(&encoder.cinfo);
  return finish_jpeg(&encoder, pixels);
}

unsigned long cmyk_jpeg(const unsigned char *pixels, int width, int height, int ycck, unsigned char **jpeg)
{
  Encoder encoder;

  start_jpeg(&encoder, jpeg, width, height, 4, JCS_CMYK);
  if (ycck)
    jpeg_set_colorspace(&encoder.cinfo, JCS_YCCK);
  jpeg_set_quality(&encoder.cinfo, 90, TRUE);
  return finish_jpeg(&encoder, pixels);
}
