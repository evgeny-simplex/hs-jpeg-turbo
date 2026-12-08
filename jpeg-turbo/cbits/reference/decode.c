#include <string.h>
#include "turbojpeg.h"

#define REFERENCE_ERROR_SIZE 200

static int failed(tjhandle jt, const char *message, char *error)
{
  strncpy(error, message ? message : tjGetErrorStr2(jt), REFERENCE_ERROR_SIZE - 1);
  error[REFERENCE_ERROR_SIZE - 1] = 0;
  return -1;
}

static int read_header(tjhandle jt, const unsigned char *jpeg, unsigned long size, int *width, int *height, int *colorspace, char *error)
{
  if (tj3Set(jt, TJPARAM_STOPONWARNING, 1) != 0 || tj3DecompressHeader(jt, jpeg, size) != 0)
    return failed(jt, NULL, error);
  *width = tj3Get(jt, TJPARAM_JPEGWIDTH);
  *height = tj3Get(jt, TJPARAM_JPEGHEIGHT);
  if (*width < 1 || *height < 1)
    return failed(jt, "no image in JPEG", error);
  if (tj3Get(jt, TJPARAM_PRECISION) != 8)
    return failed(jt, "unsupported data precision", error);
  if (tj3Get(jt, TJPARAM_LOSSLESS) != 0)
    return failed(jt, "unsupported lossless JPEG", error);
  *colorspace = tj3Get(jt, TJPARAM_COLORSPACE);
  return 0;
}

static int components(int colorspace)
{
  switch (colorspace) {
  case TJCS_GRAY:
    return 1;
  case TJCS_CMYK:
  case TJCS_YCCK:
    return 4;
  default:
    return 3;
  }
}

int reference_jpeg_header(const unsigned char *jpeg, unsigned long size, int *width, int *height, int *channels, char *error)
{
  tjhandle jt = tjInitDecompress();
  int colorspace, rc;

  if (!jt)
    return failed(NULL, NULL, error);
  rc = read_header(jt, jpeg, size, width, height, &colorspace, error);
  *channels = components(colorspace);
  tjDestroy(jt);
  return rc;
}

int reference_jpeg_decode(const unsigned char *jpeg, unsigned long size, int max_pixels, int max_memory_mb, int width, int height, unsigned char *pixels,
                          char *error)
{
  tjhandle jt = tjInitDecompress();
  int jpeg_width, jpeg_height, colorspace, format, rc;
  size_t i, count;

  if (!jt)
    return failed(NULL, NULL, error);
  rc = read_header(jt, jpeg, size, &jpeg_width, &jpeg_height, &colorspace, error);
  if (rc == 0 && (long long)jpeg_width * jpeg_height > max_pixels)
    rc = failed(jt, "image is too large", error);
  if (rc == 0 && tj3Set(jt, TJPARAM_MAXMEMORY, max_memory_mb) != 0)
    rc = failed(jt, NULL, error);
  format = colorspace == TJCS_GRAY ? TJPF_GRAY : colorspace == TJCS_CMYK || colorspace == TJCS_YCCK ? TJPF_CMYK : TJPF_RGB;
  if (rc == 0 && tjDecompress2(jt, jpeg, size, pixels, width, 0, height, format, TJFLAG_STOPONWARNING | TJFLAG_LIMITSCANS) != 0)
    rc = failed(jt, NULL, error);
  if (rc == 0 && colorspace == TJCS_YCCK)
    for (i = 0, count = (size_t)width * height * 4; i < count; i++)
      pixels[i] = (unsigned char)~pixels[i];
  tjDestroy(jt);
  return rc;
}
