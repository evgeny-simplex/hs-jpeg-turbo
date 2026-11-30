#include <stdio.h>
#include <stdlib.h>
#include <turbojpeg.h>

typedef unsigned char (*pixel_fn)(int x, int y, int c);

static unsigned hash(unsigned x, unsigned y, unsigned c)
{
  unsigned v = x * 374761393u + y * 668265263u + c * 2246822519u;
  v = (v ^ (v >> 13)) * 1274126177u;
  return v ^ (v >> 16);
}

static int noise(int x, int y, int c, int cell)
{
  int gx = x / cell, gy = y / cell, fx = x % cell, fy = y % cell;
  int top = (int)(hash(gx, gy, c) & 255) * (cell - fx) + (int)(hash(gx + 1, gy, c) & 255) * fx;
  int bottom = (int)(hash(gx, gy + 1, c) & 255) * (cell - fx) + (int)(hash(gx + 1, gy + 1, c) & 255) * fx;
  return (top * (cell - fy) + bottom * fy) / (cell * cell);
}

static unsigned char photo(int x, int y, int c)
{
  int v = (2 * noise(x, y, c, 256) + noise(x, y, c, 32) + noise(x, y, c, 4)) / 4 + (int)(hash(x, y, c) & 15) - 8;
  return (unsigned char)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static unsigned char gradient(int x, int y, int c)
{
  int v[3] = { x * 7 + y * 3, x * y, x + y * 11 };
  return (unsigned char)v[c];
}

static unsigned char pattern(int x, int y, int c)
{
  int v[3] = { ((x / 8 + y / 8) & 1) ? 230 : 20, (x + y) % 64 < 32 ? 200 : 40, (x * x + y * y) / 1000 };
  return (unsigned char)v[c];
}

static const struct {
  const char *name;
  int width, height;
  pixel_fn pixel;
} images[] = {
  { "photo", 4000, 3000, photo },
  { "gradient", 37, 23, gradient },
  { "pattern", 1001, 999, pattern }
};

static const int qualities[] = { 20, 50, 85, 95, 100 };

int jpeg_turbo_encode(const unsigned char *pixels, int width, int height,
                      int pixelFormat, int quality, const unsigned char *icc,
                      unsigned int iccSize, unsigned char **jpeg,
                      size_t *jpegSize, char *error);

static int save(const char *path, const unsigned char *data, size_t size)
{
  FILE *f = fopen(path, "wb");

  if (!f || fwrite(data, 1, size, f) != size || fclose(f) != 0) {
    perror(path);
    return 1;
  }
  return 0;
}

int main(int argc, char **argv)
{
  size_t i, q;

  if (argc != 2) {
    fprintf(stderr, "usage: %s DIRECTORY\n", argv[0]);
    return 2;
  }
  for (i = 0; i < sizeof(images) / sizeof(images[0]); i++) {
    int w = images[i].width, h = images[i].height, x, y, c;
    unsigned char *rgb = malloc((size_t)w * h * 3);

    if (!rgb) {
      perror("malloc");
      return 1;
    }
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        for (c = 0; c < 3; c++)
          rgb[((size_t)y * w + x) * 3 + c] = images[i].pixel(x, y, c);
    for (q = 0; q < sizeof(qualities) / sizeof(qualities[0]); q++) {
      unsigned char *jpeg = NULL;
      size_t size = 0;
      char path[4096], error[200];

      if (jpeg_turbo_encode(rgb, w, h, TJPF_RGB, qualities[q], NULL, 0, &jpeg, &size, error) != 0) {
        fprintf(stderr, "%s q%d: %s\n", images[i].name, qualities[q], error);
        return 1;
      }
      snprintf(path, sizeof(path), "%s/%s-q%d-mozjpeg.jpg", argv[1], images[i].name, qualities[q]);
      if (save(path, jpeg, size))
        return 1;
      free(jpeg);
    }
    free(rgb);
  }
  return 0;
}
