#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "turbojpeg.h"

typedef struct {
  const char *dir;
  int width, height;
  unsigned char *rgb, *grey, *cmyk;
} Source;

static void save(const Source *source, const char *name, const unsigned char *data, size_t size)
{
  char path[4096];
  FILE *out;

  snprintf(path, sizeof(path), "%s/%s", source->dir, name);
  if (!(out = fopen(path, "wb")) || fwrite(data, 1, size, out) != size || fclose(out) != 0) {
    perror(path);
    exit(1);
  }
  printf("%s: %zu bytes\n", name, size);
}

static size_t marker(const unsigned char *jpeg, size_t size, unsigned char code)
{
  size_t i;

  for (i = 0; i + 1 < size; i++)
    if (jpeg[i] == 0xFF && jpeg[i + 1] == code)
      return i;
  return size;
}

static void compress(const Source *source, const char *name, int format, int subsamp, int colorspace, int progressive, int lossless, int sampling)
{
  const unsigned char *pixels = format == TJPF_GRAY ? source->grey : format == TJPF_CMYK ? source->cmyk : source->rgb;
  tjhandle tj = tj3Init(TJINIT_COMPRESS);
  unsigned char *jpeg = NULL;
  size_t size = 0, i;

  if (!tj || tj3Set(tj, TJPARAM_QUALITY, 90) || tj3Set(tj, TJPARAM_SUBSAMP, subsamp) || (colorspace >= 0 && tj3Set(tj, TJPARAM_COLORSPACE, colorspace)) ||
      tj3Set(tj, TJPARAM_PROGRESSIVE, progressive) || tj3Set(tj, TJPARAM_LOSSLESS, lossless) ||
      tj3Compress8(tj, pixels, source->width, 0, source->height, format, &jpeg, &size)) {
    fprintf(stderr, "%s: %s\n", name, tj3GetErrorStr(tj));
    exit(1);
  }
  if (sampling) {
    if ((i = marker(jpeg, size, 0xC0)) + 17 >= size) {
      fprintf(stderr, "%s: no SOF0 marker\n", name);
      exit(1);
    }
    jpeg[i + 17] = (unsigned char)sampling;
  }
  save(source, name, jpeg, size);
  tj3Free(jpeg);
  tj3Destroy(tj);
}

int main(int argc, char **argv)
{
  Source source = {NULL, 0, 0, NULL, NULL, NULL};
  tjhandle tj;
  int format = TJPF_RGB;
  size_t i, pixels;

  if (argc != 3 || !(tj = tj3Init(TJINIT_COMPRESS))) {
    fprintf(stderr, "usage: %s PPM DIRECTORY\n", argv[0]);
    return 2;
  }
  if (!(source.rgb = tj3LoadImage8(tj, argv[1], &source.width, 1, &source.height, &format))) {
    fprintf(stderr, "%s: %s\n", argv[1], tj3GetErrorStr(tj));
    return 1;
  }
  source.dir = argv[2];
  pixels = (size_t)source.width * source.height;
  if (!(source.grey = malloc(pixels)) || !(source.cmyk = malloc(pixels * 4))) {
    perror("malloc");
    return 1;
  }
  for (i = 0; i < pixels; i++) {
    const unsigned char *p = source.rgb + i * 3;

    source.grey[i] = (unsigned char)((p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8);
    source.cmyk[i * 4] = (unsigned char)(255 - p[0]);
    source.cmyk[i * 4 + 1] = (unsigned char)(255 - p[1]);
    source.cmyk[i * 4 + 2] = (unsigned char)(255 - p[2]);
    source.cmyk[i * 4 + 3] = (unsigned char)((255 - source.grey[i]) / 2);
  }
  compress(&source, "turbojpeg-ycck-444.jpg", TJPF_CMYK, TJSAMP_444, -1, 0, 0, 0);
  compress(&source, "turbojpeg-ycck-420-progressive.jpg", TJPF_CMYK, TJSAMP_420, -1, 1, 0, 0);
  compress(&source, "turbojpeg-cmyk-444.jpg", TJPF_CMYK, TJSAMP_444, TJCS_CMYK, 0, 0, 0);
  compress(&source, "turbojpeg-rgb-444.jpg", TJPF_RGB, TJSAMP_444, TJCS_RGB, 0, 0, 0);
  compress(&source, "turbojpeg-420-progressive.jpg", TJPF_RGB, TJSAMP_420, -1, 1, 0, 0);
  compress(&source, "turbojpeg-444-progressive.jpg", TJPF_RGB, TJSAMP_444, -1, 1, 0, 0);
  compress(&source, "turbojpeg-422.jpg", TJPF_RGB, TJSAMP_422, -1, 0, 0, 0);
  compress(&source, "turbojpeg-440.jpg", TJPF_RGB, TJSAMP_440, -1, 0, 0, 0);
  compress(&source, "turbojpeg-411.jpg", TJPF_RGB, TJSAMP_411, -1, 0, 0, 0);
  compress(&source, "turbojpeg-441.jpg", TJPF_RGB, TJSAMP_441, -1, 0, 0, 0);
  compress(&source, "turbojpeg-420-unknown-sampling.jpg", TJPF_RGB, TJSAMP_420, -1, 0, 0, 0x21);
  compress(&source, "turbojpeg-grey.jpg", TJPF_GRAY, TJSAMP_GRAY, -1, 0, 0, 0);
  compress(&source, "turbojpeg-grey-progressive.jpg", TJPF_GRAY, TJSAMP_GRAY, -1, 1, 0, 0);
  compress(&source, "turbojpeg-lossless.jpg", TJPF_RGB, TJSAMP_444, -1, 0, 1, 0);
  tj3Free(source.rgb);
  free(source.grey);
  free(source.cmyk);
  tj3Destroy(tj);
  return 0;
}
