#include <stdio.h>
#include "jpeglib.h"

typedef struct {
  struct jpeg_compress_struct cinfo;
  struct jpeg_error_mgr jerr;
  unsigned long size;
} Grey;

static void start_grey(Grey *grey, unsigned char **jpeg)
{
  grey->size = 0;
  grey->cinfo.err = jpeg_std_error(&grey->jerr);
  jpeg_create_compress(&grey->cinfo);
  *jpeg = NULL;
  jpeg_mem_dest(&grey->cinfo, jpeg, &grey->size);
  grey->cinfo.image_width = 8;
  grey->cinfo.image_height = 8;
  grey->cinfo.input_components = 1;
  grey->cinfo.in_color_space = JCS_GRAYSCALE;
  jpeg_c_set_int_param(&grey->cinfo, JINT_COMPRESS_PROFILE, JCP_FASTEST);
  jpeg_set_defaults(&grey->cinfo);
}

static unsigned long finish_grey(Grey *grey)
{
  JSAMPLE row[8] = { 0 };
  JSAMPROW rows[8] = { row, row, row, row, row, row, row, row };

  jpeg_start_compress(&grey->cinfo, TRUE);
  jpeg_write_scanlines(&grey->cinfo, rows, 8);
  jpeg_finish_compress(&grey->cinfo);
  jpeg_destroy_compress(&grey->cinfo);
  return grey->size;
}

unsigned long progressive_jpeg(unsigned char **jpeg)
{
  jpeg_scan_info scans[2] = { { 1, { 0 }, 0, 0, 0, 0 }, { 1, { 0 }, 1, 63, 0, 0 } };
  Grey grey;

  start_grey(&grey, jpeg);
  grey.cinfo.scan_info = scans;
  grey.cinfo.num_scans = 2;
  return finish_grey(&grey);
}

unsigned long lossless_jpeg(unsigned char **jpeg)
{
  Grey grey;

  start_grey(&grey, jpeg);
  jpeg_enable_lossless(&grey.cinfo, 1, 0);
  return finish_grey(&grey);
}
