#include <stdio.h>
#include <stdlib.h>

unsigned long rgb_jpeg(const unsigned char *pixels, int width, int height, int restart_rows, unsigned char **jpeg);

int main(int argc, char **argv)
{
  const long w = atol(argv[1]), h = atol(argv[2]);
  unsigned char *pixels = malloc((size_t)w * h * 3), *jpeg;
  unsigned long size;
  long x, y, c, level;
  FILE *f;

  if (argc != 4 || !pixels)
    return 1;
  for (y = 0; y < h; y++)
    for (x = 0; x < w; x++)
      for (c = 0; c < 3; c++) {
        level = c == 0 ? x / 20 : c == 1 ? y / 20 : (x + y) / 40;
        pixels[(y * w + x) * 3 + c] = (unsigned char)(level + (((((y * w + x) * 3 + c) * 2654435761L) >> 27) & 31));
      }
  size = rgb_jpeg(pixels, (int)w, (int)h, 0, &jpeg);
  if (!(f = fopen(argv[3], "wb")) || fwrite(jpeg, 1, size, f) != size || fclose(f))
    return 1;
  return 0;
}
