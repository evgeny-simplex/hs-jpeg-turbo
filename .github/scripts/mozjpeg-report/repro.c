#include <stdio.h>
#include <stdlib.h>
#include "jpeglib.h"

enum { SIDE = 64 };

typedef struct {
  const char *name;
  int (*white)(int x, int y);
} Pattern;

static int vertical_edge(int x, int y)
{
  (void)y;
  return x % 8 >= 4;
}

static int columns_0167(int x, int y)
{
  (void)y;
  x %= 8;
  return x < 2 || x > 5;
}

static int columns_0347(int x, int y)
{
  (void)y;
  x %= 8;
  return x == 0 || x == 3 || x == 4 || x == 7;
}

static int rows_0167(int x, int y)
{
  (void)x;
  y %= 8;
  return y < 2 || y > 5;
}

static int rows_0347(int x, int y)
{
  (void)x;
  y %= 8;
  return y == 0 || y == 3 || y == 4 || y == 7;
}

static int horizontal_edge(int x, int y)
{
  (void)x;
  return y % 8 >= 4;
}

static const Pattern patterns[] = {
  {"vertical-edge", vertical_edge}, {"columns-0167", columns_0167}, {"columns-0347", columns_0347},
  {"rows-0167", rows_0167},         {"rows-0347", rows_0347},       {"horizontal-edge", horizontal_edge},
};

static unsigned long encode(const unsigned char *pixels, int quality, unsigned char **jpeg)
{
  struct jpeg_compress_struct cinfo;
  struct jpeg_error_mgr jerr;
  unsigned long size = 0;
  JSAMPROW row;

  cinfo.err = jpeg_std_error(&jerr);
  jpeg_create_compress(&cinfo);
  jpeg_mem_dest(&cinfo, jpeg, &size);
  cinfo.image_width = SIDE;
  cinfo.image_height = SIDE;
  cinfo.input_components = 1;
  cinfo.in_color_space = JCS_GRAYSCALE;
  jpeg_set_defaults(&cinfo);
  jpeg_set_quality(&cinfo, quality, TRUE);
  jpeg_start_compress(&cinfo, TRUE);
  while (cinfo.next_scanline < cinfo.image_height) {
    row = (JSAMPROW)&pixels[cinfo.next_scanline * SIDE];
    jpeg_write_scanlines(&cinfo, &row, 1);
  }
  jpeg_finish_compress(&cinfo);
  jpeg_destroy_compress(&cinfo);
  return size;
}

static void decode(const unsigned char *jpeg, unsigned long size, unsigned char *pixels)
{
  struct jpeg_decompress_struct cinfo;
  struct jpeg_error_mgr jerr;
  JSAMPROW row;

  cinfo.err = jpeg_std_error(&jerr);
  jpeg_create_decompress(&cinfo);
  jpeg_mem_src(&cinfo, jpeg, size);
  jpeg_read_header(&cinfo, TRUE);
  jpeg_start_decompress(&cinfo);
  while (cinfo.output_scanline < cinfo.output_height) {
    row = &pixels[cinfo.output_scanline * SIDE];
    jpeg_read_scanlines(&cinfo, &row, 1);
  }
  jpeg_finish_decompress(&cinfo);
  jpeg_destroy_decompress(&cinfo);
}

int main(void)
{
  static const int qualities[] = {25, 50, 75, 90};
  unsigned char source[SIDE * SIDE], decoded[SIDE * SIDE];
  unsigned char *jpeg;
  unsigned long size;
  size_t p, q;
  int i, error, largest, inverted;

  for (p = 0; p < sizeof(patterns) / sizeof(patterns[0]); p++)
    for (q = 0; q < sizeof(qualities) / sizeof(qualities[0]); q++) {
      for (i = 0; i < SIDE * SIDE; i++)
        source[i] = patterns[p].white(i % SIDE, i / SIDE) ? 255 : 0;
      jpeg = NULL;
      size = encode(source, qualities[q], &jpeg);
      decode(jpeg, size, decoded);
      largest = inverted = 0;
      for (i = 0; i < SIDE * SIDE; i++) {
        error = abs(decoded[i] - source[i]);
        largest = error > largest ? error : largest;
        inverted += error > 127;
      }
      printf("%-16s quality %2d: %5lu bytes, largest pixel error %3d, %4d of %d pixels off by more than 127\n", patterns[p].name, qualities[q], size,
             largest, inverted, SIDE * SIDE);
      free(jpeg);
    }
  return 0;
}
