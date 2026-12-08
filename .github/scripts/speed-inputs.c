#include <stdio.h>
#include <stdlib.h>
#include <string.h>

unsigned long rgb_jpeg(const unsigned char *pixels, int width, int height, int restart_rows, unsigned char **jpeg);
int jpeg_turbo_encode(const unsigned char *pixels, int width, int height, int pixelFormat, int quality, const unsigned char *icc, unsigned int iccSize,
                      unsigned char **jpeg, size_t *jpegSize, char *error);

static unsigned char *photo(long w, long h)
{
  unsigned char *pixels = malloc((size_t)w * h * 3);
  long x, y, c, level;

  if (!pixels)
    exit(1);
  for (y = 0; y < h; y++)
    for (x = 0; x < w; x++)
      for (c = 0; c < 3; c++) {
        level = c == 0 ? x / 20 : c == 1 ? y / 20 : (x + y) / 40;
        pixels[(y * w + x) * 3 + c] = (unsigned char)(level + (((((y * w + x) * 3 + c) * 2654435761L) >> 27) & 31));
      }
  return pixels;
}

static void save(const char *dir, const char *name, const unsigned char *bytes, size_t size)
{
  char path[4096];
  FILE *f;

  snprintf(path, sizeof(path), "%s/%s", dir, name);
  if (!(f = fopen(path, "wb")) || fwrite(bytes, 1, size, f) != size || fclose(f))
    exit(1);
}

int main(int argc, char **argv)
{
  unsigned char *pixels, *jpeg;
  size_t size;
  char error[200];

  if (argc != 2)
    return 2;
  pixels = photo(4321, 3001);
  size = rgb_jpeg(pixels, 4321, 3001, 0, &jpeg);
  save(argv[1], "photo-4321x3001.jpg", jpeg, size);
  free(jpeg);
  free(pixels);
  pixels = photo(1600, 1200);
  if (jpeg_turbo_encode(pixels, 1600, 1200, 0, 90, NULL, 0, &jpeg, &size, error))
    return 1;
  save(argv[1], "progressive-1600x1200.jpg", jpeg, size);
  free(jpeg);
  free(pixels);
  pixels = photo(900, 700);
  save(argv[1], "photo-900x700.rgb", pixels, (size_t)900 * 700 * 3);
  free(pixels);
  return 0;
}
