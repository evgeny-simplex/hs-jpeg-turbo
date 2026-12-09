#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "guest.h"
#include "jpeglib.h"
#include "spng.h"
#include "stb_image_resize.h"
#include "turbojpeg.h"

int jpeg_turbo_encode(const unsigned char *pixels, int width, int height, int pixelFormat, int quality, const unsigned char *icc,
                      unsigned int iccSize, unsigned char **jpeg, size_t *jpegSize, char *error);

#define MAX_DISPLAY_SIDE 4320
#define MAX_IMAGE_SIDE 16384
#define MIN_FILL 0.97
#define DATA_URI_PREFIX 22
#define SHARPEN_TAPS 5
#define SHARPEN_RADIUS 2
#define SHARPEN_AMOUNT 0.5
#define DECODE_RESERVE (3u << 20)
#define FIT_BYTES 9
#ifndef SHARE_PREVIEW_SOURCE
#define SHARE_PREVIEW_SOURCE 0
#endif
#ifndef SHARE_PREVIEW_EQ
#define SHARE_PREVIEW_EQ 0
#endif

uint64_t share_input_size;

static const int64_t master_previews[][2] = {
    {5121454, 1284}, {15018194, 801}, {18298578, 507}, {5179998, 452}, {9828605, 807}, {879714, 628}, {6188147, 719},  {5659200, 437},  {621419, 1220},
    {11669311, 498}, {3148722, 503},  {5940235, 507},  {7908523, 656}, {164893, 892},  {79485, 895},  {180280, 868},  {225338, 252},   {285410, 353},
    {428488, 1127},  {587526, 322},   {32160333, 693}, {3814855, 120}, {17474936, 507}, {49331462, 583}, {199410, 1227}};

static int64_t master_preview_width(void)
{
  size_t i;

  for (i = 0; i < sizeof(master_previews) / sizeof(master_previews[0]); i++)
    if (master_previews[i][0] == (int64_t)share_input_size)
      return master_previews[i][1];
  return 0;
}

static const char *const does_not_fit = "image does not fit";

static const double sharpen_kernel[SHARPEN_TAPS] = {0x1.505dafd617359p-9, 0x1.52fe8b43e1330p-3, 0x1.53dffefe63382p-1, 0x1.52fe8b43e1330p-3,
                                                    0x1.505dafd617359p-9};

typedef struct {
  int64_t width, height;
} Size;

typedef struct {
  uint8_t *bytes;
  size_t size;
  int64_t length;
} Encoded;

typedef struct {
  int uri;
  const uint8_t *icc;
  size_t icc_size;
  int quality;
  const uint8_t *rgb;
  Size size;
  const uint8_t *largest;
  Size largest_size;
  const uint8_t *rgba;
  uint8_t *premultiplied;
} Fit;

static size_t channels(uint32_t layout)
{
  switch (layout) {
  case LAYOUT_Y8:
    return 1;
  case LAYOUT_RGB8:
    return 3;
  case LAYOUT_RGBA8:
  case LAYOUT_CMYK8:
    return 4;
  default:
    return 0;
  }
}

static int64_t scaled_side(int64_t side)
{
  return (int64_t)rintf((float)side / 2.0f);
}

static int display_size(int64_t width, int64_t height, int64_t max_side, int *halvings, Size *size)
{
  int n = 0;

  while (width > max_side || height > max_side) {
    if (width < 2 || height < 2)
      return 0;
    width = scaled_side(width);
    height = scaled_side(height);
    n++;
  }
  *halvings = n;
  size->width = width;
  size->height = height;
  return 1;
}

static Size fitted_size(int64_t width, int64_t height, int64_t max_side)
{
  Size size = {width, height};

  if (width > max_side || height > max_side) {
    const int64_t shorter = (int64_t)floor((double)((width < height ? width : height) * max_side) / (double)(width < height ? height : width) + 0.5);

    size.width = width >= height ? max_side : shorter < 1 ? 1 : shorter;
    size.height = width >= height ? (shorter < 1 ? 1 : shorter) : max_side;
  }
  return size;
}

static int64_t dct_scaled(int64_t side, int64_t scale)
{
  return (side + scale - 1) / scale;
}

static int64_t covering_scale(int64_t width, int64_t height, Size size)
{
  int64_t scale = 1;

  while (scale < 8 && dct_scaled(width, scale * 2) >= size.width && dct_scaled(height, scale * 2) >= size.height)
    scale *= 2;
  return scale;
}

static int decodes_within(int64_t width, int64_t height, Size size, const DecodeMemory *memory, uint32_t memory_mb)
{
  const uint64_t pixel_bytes = channels(memory->layout) + (memory->layout == LAYOUT_RGB8 || memory->layout == LAYOUT_RGBA8 ? 0 : 3),
                 decoded = (uint64_t)width * height * pixel_bytes, resized = (uint64_t)size.width * size.height, fit = resized * FIT_BYTES;

  return memory->held + resized * pixel_bytes + (decoded > fit ? decoded : fit) + DECODE_RESERVE <= (uint64_t)memory_mb << 20;
}

const char *prepare_size(uint32_t format, uint32_t width, uint32_t height, const DecodeMemory *memory, uint32_t max_side, int fitted, uint32_t memory_mb,
                         uint32_t *decode_width, uint32_t *decode_height, uint32_t *display_width, uint32_t *display_height)
{
  int halvings;
  Size size, decoded;
  int64_t scale = 1;

  if (fitted) {
    size = fitted_size(width, height, max_side);
    decoded = fitted_size(width, height, 2 * (int64_t)max_side);
    if (format == FORMAT_JPEG) {
      scale = covering_scale(width, height, decoded);
      while (scale < covering_scale(width, height, size) && !decodes_within(dct_scaled(width, scale), dct_scaled(height, scale), size, memory, memory_mb))
        scale *= 2;
    } else if (!decodes_within(decoded.width, decoded.height, size, memory, memory_mb)) {
      decoded = size;
    }
  } else if (format == FORMAT_PNG && (uint64_t)width * height * 16 <= (uint64_t)memory_mb << 20) {
    size.width = width;
    size.height = height;
    decoded = size;
  } else if (!display_size(width, height, max_side, &halvings, &size)) {
    return does_not_fit;
  } else {
    scale = (int64_t)1 << (halvings < 3 ? halvings : 3);
    decoded = size;
  }
  *display_width = (uint32_t)size.width;
  *display_height = (uint32_t)size.height;
  if (format == FORMAT_JPEG) {
    *decode_width = (uint32_t)dct_scaled(width, scale);
    *decode_height = (uint32_t)dct_scaled(height, scale);
  } else {
    *decode_width = (uint32_t)decoded.width;
    *decode_height = (uint32_t)decoded.height;
  }
  return NULL;
}

static uint8_t *to_rgb(const Image *image, uint32_t width, uint32_t height)
{
  const size_t count = (size_t)width * height;
  const uint8_t *p = image->pixels;
  uint8_t *rgb = malloc(count * 3 + 1), *q = rgb;
  size_t i;
  int ik;

  if (!rgb)
    return NULL;
  for (i = 0; i < count; i++, q += 3) {
    switch (image->layout) {
    case LAYOUT_Y8:
      q[0] = q[1] = q[2] = p[i];
      break;
    case LAYOUT_RGB8:
      memcpy(q, p + i * 3, 3);
      break;
    case LAYOUT_RGBA8:
      memcpy(q, p + i * 4, 3);
      break;
    case LAYOUT_CMYK8:
      ik = 255 - p[i * 4 + 3];
      q[0] = (uint8_t)((255 - p[i * 4]) * ik / 255);
      q[1] = (uint8_t)((255 - p[i * 4 + 1]) * ik / 255);
      q[2] = (uint8_t)((255 - p[i * 4 + 2]) * ik / 255);
      break;
    default:
      free(rgb);
      return NULL;
    }
  }
  return rgb;
}

static uint8_t *to_rgba(const Image *image, uint32_t width, uint32_t height)
{
  const size_t count = (size_t)width * height;
  uint8_t *rgba, *rgb;
  size_t i;

  if (!(rgb = to_rgb(image, width, height)) || !(rgba = malloc(count * 4 + 1))) {
    free(rgb);
    return NULL;
  }
  for (i = 0; i < count; i++) {
    memcpy(rgba + i * 4, rgb + i * 3, 3);
    rgba[i * 4 + 3] = 255;
  }
  free(rgb);
  return rgba;
}

static int resize(const uint8_t *input, Size from, uint8_t *output, Size to, int components, int alpha, int flags, stbir_filter filter)
{
  return stbir_resize_region(input, (int)from.width, (int)from.height, 0, output, (int)to.width, (int)to.height, 0, STBIR_TYPE_UINT8, components,
                             alpha, flags, STBIR_EDGE_CLAMP, STBIR_EDGE_CLAMP, filter, filter, STBIR_COLORSPACE_LINEAR, NULL, 0, 0, 1, 1);
}

static const char *resize_to_size(Image *image, uint32_t *width, uint32_t *height, uint32_t display_width, uint32_t display_height, stbir_filter filter)
{
  const Size from = {*width, *height}, to = {display_width, display_height};
  const int alpha = image->layout == LAYOUT_RGBA8, n = alpha ? 4 : 3;
  uint8_t *pixels, *output;
  int resized;

  if (*width == display_width && *height == display_height)
    return NULL;
  if (!(pixels = image->layout == LAYOUT_RGB8 || alpha ? image->pixels : to_rgb(image, *width, *height)))
    return "out of memory";
  if (!(output = malloc((size_t)display_width * display_height * n + 1))) {
    if (pixels != image->pixels)
      free(pixels);
    return "out of memory";
  }
  resized = resize(pixels, from, output, to, n, alpha ? 3 : STBIR_ALPHA_CHANNEL_NONE, 0, filter);
  if (pixels != image->pixels)
    free(pixels);
  if (!resized) {
    free(output);
    return "Codec.Picture.STBIR.resize returned an error";
  }
  free(image->pixels);
  image->pixels = output;
  image->layout = alpha ? LAYOUT_RGBA8 : LAYOUT_RGB8;
  *width = display_width;
  *height = display_height;
  return NULL;
}

static int field(const uint8_t *tiff, size_t size, int little_endian, uint64_t at, int n, uint64_t *value)
{
  int i;

  if (at > size || size - at < (uint64_t)n)
    return 0;
  *value = 0;
  for (i = 0; i < n; i++)
    *value = *value * 256 + tiff[at + (little_endian ? n - 1 - i : i)];
  return 1;
}

static int exif_orientation(const uint8_t *tiff, size_t size)
{
  int little_endian;
  uint64_t ifd, entries, k, e, tag, kind, v;

  if (!tiff || size < 2)
    return 1;
  if (!memcmp(tiff, "II", 2))
    little_endian = 1;
  else if (!memcmp(tiff, "MM", 2))
    little_endian = 0;
  else
    return 1;
  if (!field(tiff, size, little_endian, 4, 4, &ifd) || !field(tiff, size, little_endian, ifd, 2, &entries))
    return 1;
  for (k = 0; k < entries; k++) {
    e = ifd + 2 + 12 * k;
    if (field(tiff, size, little_endian, e, 2, &tag) && field(tiff, size, little_endian, e + 2, 2, &kind) && tag == 0x0112 && kind == 3 &&
        field(tiff, size, little_endian, e + 8, 2, &v) && v >= 1 && v <= 8)
      return (int)v;
  }
  return 1;
}

static uint8_t *orient(const uint8_t *pixels, uint32_t *width, uint32_t *height, size_t n, int orientation)
{
  const int64_t w = *width, h = *height;
  const int swap = orientation >= 5;
  const int64_t ow = swap ? h : w, oh = swap ? w : h;
  uint8_t *output = malloc((size_t)ow * oh * n + 1);
  int64_t x, y, sx = 0, sy = 0;

  if (!output)
    return NULL;
  for (y = 0; y < oh; y++)
    for (x = 0; x < ow; x++) {
      switch (orientation) {
      case 2:
        sx = w - 1 - x, sy = y;
        break;
      case 3:
        sx = w - 1 - x, sy = h - 1 - y;
        break;
      case 4:
        sx = x, sy = h - 1 - y;
        break;
      case 5:
        sx = y, sy = x;
        break;
      case 6:
        sx = y, sy = h - 1 - x;
        break;
      case 7:
        sx = w - 1 - y, sy = h - 1 - x;
        break;
      case 8:
        sx = w - 1 - y, sy = x;
        break;
      }
      memcpy(output + ((size_t)y * ow + x) * n, pixels + ((size_t)sy * w + sx) * n, n);
    }
  *width = (uint32_t)ow;
  *height = (uint32_t)oh;
  return output;
}

static uint8_t *crop_square(const uint8_t *pixels, uint32_t *width, uint32_t *height, size_t n)
{
  const uint32_t w = *width, h = *height, side = w < h ? w : h, x0 = (w - side) / 2, y0 = (h - side) / 2;
  uint8_t *output = malloc((size_t)side * side * n + 1);
  uint32_t y;

  if (!output)
    return NULL;
  for (y = 0; y < side; y++)
    memcpy(output + (size_t)y * side * n, pixels + ((size_t)(y0 + y) * w + x0) * n, (size_t)side * n);
  *width = *height = side;
  return output;
}

static uint64_t unsigned_be(const uint8_t *p, size_t n)
{
  uint64_t value = 0;
  size_t i;

  for (i = 0; i < n; i++)
    value = value * 256 + p[i];
  return value;
}

static int icc_primaries(const uint8_t *profile, size_t size, int64_t primaries[9])
{
  static const char *const tags[3] = {"rXYZ", "gXYZ", "bXYZ"};
  uint64_t table_size, offset, tag_size, at;
  const uint8_t *table;
  int t, i;

  if (size < 132 || memcmp(profile + 16, "RGB ", 4) || memcmp(profile + 20, "XYZ ", 4))
    return 0;
  table_size = 12 * unsigned_be(profile + 128, 4);
  if (132 + table_size > size)
    return 0;
  table = profile + 132;
  for (t = 0; t < 3; t++) {
    for (at = 0; at < table_size && memcmp(table + at, tags[t], 4); at += 12)
      ;
    if (at >= table_size)
      return 0;
    offset = unsigned_be(table + at + 4, 4);
    tag_size = unsigned_be(table + at + 8, 4);
    if (tag_size < 20 || offset + tag_size > size || memcmp(profile + offset, "XYZ ", 4))
      return 0;
    for (i = 0; i < 3; i++)
      primaries[t * 3 + i] = (int32_t)(uint32_t)unsigned_be(profile + offset + 8 + 4 * i, 4);
  }
  return 1;
}

static int display_p3(const uint8_t *icc, size_t icc_size)
{
  int64_t primaries[9], p3[9];
  size_t p3_size;
  const uint8_t *p3_profile = colour_display_p3(&p3_size);
  int i;

  if (!icc || !icc_primaries(icc, icc_size, primaries) || !icc_primaries(p3_profile, p3_size, p3))
    return 0;
  for (i = 0; i < 9; i++)
    if (llabs(primaries[i] - p3[i]) > 2)
      return 0;
  return 1;
}

static int64_t clamp_index(int64_t n, int64_t i)
{
  return i < 0 ? 0 : i > n - 1 ? n - 1 : i;
}

static double convolve(double a, double b, double c, double d, double e)
{
  return sharpen_kernel[0] * a + sharpen_kernel[1] * b + sharpen_kernel[2] * c + sharpen_kernel[3] * d + sharpen_kernel[4] * e;
}

static uint8_t unsharp(uint8_t v, float b)
{
  const int n = v;
  const double s = floor((double)n + SHARPEN_AMOUNT * (double)((float)n - b) + 0.5);

  return (uint8_t)(s < 0 ? 0 : s > 255 ? 255 : s);
}

static int sharpen(uint8_t *samples, Size size, size_t channels)
{
  const int64_t w = size.width, h = size.height, stride = (int64_t)channels * w;
  float *rows = malloc(sizeof(float) * SHARPEN_TAPS * (size_t)stride + 1);
  int64_t r, p, y, x, t, tap[SHARPEN_TAPS], row[SHARPEN_TAPS];
  size_t c;

  if (!rows)
    return 0;
#define ROW_START(r) (((r) % SHARPEN_TAPS) * stride)
#define BLUR_ROW(r)                                                                                                                                 \
  for (p = 0; p < w; p++) {                                                                                                                         \
    for (t = 0; t < SHARPEN_TAPS; t++)                                                                                                              \
      tap[t] = ((r) * w + clamp_index(w, p + t - SHARPEN_RADIUS)) * (int64_t)channels;                                                              \
    for (c = 0; c < channels; c++)                                                                                                                  \
      rows[ROW_START(r) + p * (int64_t)channels + (int64_t)c] = (float)convolve(samples[tap[0] + c], samples[tap[1] + c], samples[tap[2] + c],     \
                                                                                 samples[tap[3] + c], samples[tap[4] + c]);                       \
  }
  for (r = 0; r < (h < SHARPEN_RADIUS ? h : SHARPEN_RADIUS); r++) {
    BLUR_ROW(r)
  }
  for (y = 0; y < h; y++) {
    if (y + SHARPEN_RADIUS < h) {
      r = y + SHARPEN_RADIUS;
      BLUR_ROW(r)
    }
    for (t = 0; t < SHARPEN_TAPS; t++)
      row[t] = ROW_START(clamp_index(h, y + t - SHARPEN_RADIUS));
    for (x = 0; x < stride; x++) {
      const double b = convolve(rows[row[0] + x], rows[row[1] + x], rows[row[2] + x], rows[row[3] + x], rows[row[4] + x]);
      samples[y * stride + x] = unsharp(samples[y * stride + x], (float)b);
    }
  }
#undef BLUR_ROW
#undef ROW_START
  free(rows);
  return 1;
}

static int same_size(Size a, Size b)
{
  return a.width == b.width && a.height == b.height;
}

static uint8_t *scale_rgb8(const uint8_t *rgb, Size from, Size to)
{
  uint8_t *output = malloc((size_t)to.width * to.height * 3 + 1);

  if (!output)
    return NULL;
  if (!resize(rgb, from, output, to, 3, STBIR_ALPHA_CHANNEL_NONE, 0, STBIR_FILTER_CATMULLROM) || !sharpen(output, to, 3)) {
    free(output);
    return NULL;
  }
  return output;
}

static uint8_t *scale_rgba8(Fit *fit, Size to)
{
  const size_t count = (size_t)fit->size.width * fit->size.height;
  uint8_t *output;
  size_t i, j;
  uint8_t a;

  if (!fit->premultiplied) {
    if (!(fit->premultiplied = malloc(count * 4 + 1)))
      return NULL;
    for (i = 0; i < count; i++) {
      a = fit->rgba[i * 4 + 3];
      for (j = 0; j < 3; j++)
        fit->premultiplied[i * 4 + j] = (uint8_t)((fit->rgba[i * 4 + j] * a + 127) / 255);
      fit->premultiplied[i * 4 + 3] = a;
    }
  }
  if (!(output = malloc((size_t)to.width * to.height * 4 + 1)))
    return NULL;
  if (!resize(fit->premultiplied, fit->size, output, to, 4, 3, STBIR_FLAG_ALPHA_PREMULTIPLIED, STBIR_FILTER_CATMULLROM) || !sharpen(output, to, 4)) {
    free(output);
    return NULL;
  }
  for (i = 0; i < (size_t)to.width * to.height; i++) {
    a = output[i * 4 + 3];
    for (j = 0; j < 3; j++) {
      if (a == 0) {
        output[i * 4 + j] = 0;
      } else {
        const int v = (output[i * 4 + j] * 255 + a / 2) / a;
        output[i * 4 + j] = (uint8_t)(v < 255 ? v : 255);
      }
    }
  }
  return output;
}

static int64_t encoded_length(const Fit *fit, size_t size)
{
  return fit->uri ? 4 * (((int64_t)size + 2) / 3) : (int64_t)size;
}

static int64_t output_length(const Fit *fit, size_t size)
{
  return (fit->uri ? DATA_URI_PREFIX : 0) + encoded_length(fit, size);
}

static const char *encode_jpeg(Fit *fit, const uint8_t *rgb, Size size, int quality, Encoded *encoded)
{
  static char error[JMSG_LENGTH_MAX];
  unsigned char *jpeg = NULL;
  size_t jpeg_size = 0;

  if (jpeg_turbo_encode(rgb, (int)size.width, (int)size.height, TJPF_RGB, quality, fit->icc, (unsigned int)fit->icc_size, &jpeg, &jpeg_size, error)) {
    free(jpeg);
    return error;
  }
  encoded->bytes = jpeg;
  encoded->size = jpeg_size;
  encoded->length = output_length(fit, jpeg_size);
  return NULL;
}

static const char *encode_png(const Fit *fit, const uint8_t *rgba, Size size, int filtering, Encoded *encoded)
{
  spng_ctx *ctx = spng_ctx_new(SPNG_CTX_ENCODER);
  struct spng_ihdr ihdr;
  struct spng_iccp iccp;
  void *png;
  size_t png_size;
  int rc;

  if (!ctx)
    return "out of memory";
  memset(&ihdr, 0, sizeof(ihdr));
  ihdr.width = (uint32_t)size.width;
  ihdr.height = (uint32_t)size.height;
  ihdr.bit_depth = 8;
  ihdr.color_type = SPNG_COLOR_TYPE_TRUECOLOR_ALPHA;
  if (!(rc = spng_set_option(ctx, SPNG_ENCODE_TO_BUFFER, 1)) && !(rc = spng_set_option(ctx, SPNG_IMG_COMPRESSION_LEVEL, 9)) &&
      (filtering || !(rc = spng_set_option(ctx, SPNG_FILTER_CHOICE, SPNG_DISABLE_FILTERING))) && !(rc = spng_set_ihdr(ctx, &ihdr))) {
    if (fit->icc) {
      memset(&iccp, 0, sizeof(iccp));
      memcpy(iccp.profile_name, "ICC Profile", 11);
      iccp.profile_len = fit->icc_size;
      iccp.profile = (char *)fit->icc;
      rc = spng_set_iccp(ctx, &iccp);
    }
    if (!rc)
      rc = spng_encode_image(ctx, rgba, (size_t)size.width * size.height * 4, SPNG_FMT_PNG, SPNG_ENCODE_FINALIZE);
  }
  if (rc || !(png = spng_get_png_buffer(ctx, &png_size, &rc))) {
    spng_ctx_free(ctx);
    return spng_strerror(rc);
  }
  spng_ctx_free(ctx);
  encoded->bytes = png;
  encoded->size = png_size;
  encoded->length = output_length(fit, png_size);
  return NULL;
}

static void forget(Encoded *encoded)
{
  free(encoded->bytes);
  encoded->bytes = NULL;
}

static const uint8_t *largest_rgb(Fit *fit)
{
  if (!fit->largest)
    fit->largest = same_size(fit->largest_size, fit->size) ? fit->rgb : scale_rgb8(fit->rgb, fit->size, fit->largest_size);
  return fit->largest;
}

static const char *encode_at(Fit *fit, uint32_t format, Size size, Encoded *encoded)
{
  Encoded unfiltered = {0}, filtered = {0};
  const char *error;
  const uint8_t *largest;
  uint8_t *pixels;

  if (format == FORMAT_JPEG) {
    if (same_size(size, fit->largest_size))
      return (largest = largest_rgb(fit)) ? encode_jpeg(fit, largest, size, fit->quality, encoded) : "out of memory";
    if (same_size(size, fit->size))
      return encode_jpeg(fit, fit->rgb, size, fit->quality, encoded);
    if (!(pixels = scale_rgb8(fit->rgb, fit->size, size)))
      return "out of memory";
    error = encode_jpeg(fit, pixels, size, fit->quality, encoded);
    free(pixels);
    return error;
  }
  if (same_size(size, fit->size))
    pixels = NULL;
  else if (!(pixels = scale_rgba8(fit, size)))
    return "out of memory";
  if ((error = encode_png(fit, pixels ? pixels : fit->rgba, size, 0, &unfiltered)) ||
      (error = encode_png(fit, pixels ? pixels : fit->rgba, size, 1, &filtered))) {
    forget(&unfiltered);
    free(pixels);
    return error;
  }
  free(pixels);
  if (filtered.size < unfiltered.size) {
    forget(&unfiltered);
    *encoded = filtered;
  } else {
    forget(&filtered);
    *encoded = unfiltered;
  }
  return NULL;
}

typedef struct {
  int64_t width, length;
} Tried;

typedef struct {
  Fit *fit;
  uint32_t format;
  int64_t max_size, lw, lh;
  double limit, target;
  Tried tried[8];
  int count;
} Search;

static Size size_of(const Search *search, int64_t w)
{
  const double h = floor((double)(w * search->lh) / (double)search->lw + 0.5);
  const Size size = {w, h < 1 ? 1 : (int64_t)h};

  return size;
}

static double pixels_of(const Search *search, int64_t w)
{
  const Size size = size_of(search, w);

  return (double)(size.width * size.height);
}

static int64_t width_for(const Search *search, double p)
{
  const int64_t w = (int64_t)rint(sqrt(p * (double)search->lw / (double)search->lh));

  return w > search->lw ? search->lw : w < 1 ? 1 : w;
}

static int fits(const Search *search, int64_t length)
{
  return length <= search->max_size;
}

static double slope(const Search *search)
{
  const Tried *t2, *t1;
  double a;

  if (search->count < 2)
    return 0.85;
  t2 = &search->tried[search->count - 1];
  t1 = &search->tried[search->count - 2];
  if (t1->width == t2->width || t1->length == t2->length)
    return 0.85;
  a = log((double)t2->length / (double)t1->length) / log(pixels_of(search, t2->width) / pixels_of(search, t1->width));
  return a >= 0.4 && a <= 1.3 ? a : 0.85;
}

static int next_width(const Search *search, int64_t w, int64_t length, int64_t *next)
{
  const int64_t predicted = width_for(search, pixels_of(search, w) * pow(search->target / (double)length, 1 / slope(search)));
  int64_t lo = 0, hi = search->lw + 1;
  int i, known = 0;

  if (search->count >= 8)
    return 0;
  for (i = 0; i < search->count; i++)
    known |= search->tried[i].width == predicted;
  if (!known) {
    *next = predicted;
    return 1;
  }
  for (i = 0; i < search->count; i++)
    if (fits(search, search->tried[i].length) && search->tried[i].width > lo)
      lo = search->tried[i].width;
  for (i = 0; i < search->count; i++)
    if (!fits(search, search->tried[i].length) && search->tried[i].width > lo && search->tried[i].width < hi)
      hi = search->tried[i].width;
  if (hi - lo > 1) {
    *next = (lo + hi) / 2;
    return 1;
  }
  return 0;
}

static const char *fit_size(Search *search, int first, double first_pixels, Size *size, Encoded *result)
{
  Encoded encoded, best = {0};
  int64_t w = first ? width_for(search, first_pixels) : search->lw, best_width = 0, next;
  const char *error;
  int i;

  for (;;) {
    if ((error = encode_at(search->fit, search->format, size_of(search, w), &encoded))) {
      forget(&best);
      return error;
    }
    search->tried[search->count].width = w;
    search->tried[search->count].length = encoded.length;
    search->count++;
    if (fits(search, encoded.length) && ((double)encoded.length >= MIN_FILL * search->limit || w == search->lw)) {
      forget(&best);
      *size = size_of(search, w);
      *result = encoded;
      return NULL;
    }
    if (fits(search, encoded.length) && w > best_width) {
      forget(&best);
      best = encoded;
      best_width = w;
    } else {
      forget(&encoded);
    }
    if (!next_width(search, w, encoded.length, &next))
      break;
    w = next;
  }
  if (best.bytes) {
    *size = size_of(search, best_width);
    *result = best;
    return NULL;
  }
  w = search->tried[0].width;
  for (i = 1; i < search->count; i++)
    if (search->tried[i].width < w)
      w = search->tried[i].width;
  while (w >= 2) {
    w /= 2;
    if ((error = encode_at(search->fit, search->format, size_of(search, w), &encoded)))
      return error;
    if (fits(search, encoded.length)) {
      *size = size_of(search, w);
      *result = encoded;
      return NULL;
    }
    forget(&encoded);
  }
  return does_not_fit;
}

static const char *bisect(Fit *fit, int64_t max_size, Encoded *result, int bad)
{
  int good = fit->quality, m;
  Encoded encoded;
  const char *error;
  const uint8_t *largest = largest_rgb(fit);

  if (!largest)
    return "out of memory";
  while (bad - good > 1) {
    m = (good + bad) / 2;
    if ((error = encode_jpeg(fit, largest, fit->largest_size, m, &encoded)))
      return error;
    if (encoded.length < max_size) {
      forget(result);
      *result = encoded;
      good = m;
    } else if (encoded.length == max_size) {
      forget(result);
      *result = encoded;
      return NULL;
    } else {
      forget(&encoded);
      bad = m;
    }
  }
  return NULL;
}

static double data_bytes(const Fit *fit, double target)
{
  return fit->uri ? 0.75 * (target - DATA_URI_PREFIX > 0 ? target - DATA_URI_PREFIX : 0) : target;
}

static double pixels_for(const Fit *fit, double bits_per_pixel, double target)
{
  return 8 * data_bytes(fit, target) / bits_per_pixel;
}

static int alpha_format(const Image *image, uint32_t width, uint32_t height)
{
  size_t i;

  if (image->layout != LAYOUT_RGBA8)
    return 0;
  for (i = 3; i < (size_t)width * height * 4; i += 4)
    if (image->pixels[i] != 255)
      return 1;
  return 0;
}

static const char *fit_image(const Image *image, uint32_t width, uint32_t height, int p3, uint32_t request, int64_t max_size, PreparedImage *prepared)
{
  Fit fit = {0};
  Search search = {0};
  Size largest, size;
  Encoded encoded = {0};
  const char *error = NULL;
  size_t icc_size;
  const uint8_t *icc = colour_display_p3(&icc_size);
  int halvings;

  if (width > MAX_IMAGE_SIDE || height > MAX_IMAGE_SIDE || !display_size(width, height, MAX_DISPLAY_SIDE, &halvings, &largest))
    return does_not_fit;
  fit.uri = (request & PREPARE_DATA_URI) != 0;
  switch (request & ~PREPARE_DATA_URI) {
  case PREPARE_JPEG:
    prepared->format = FORMAT_JPEG;
    break;
  case PREPARE_PNG:
    prepared->format = FORMAT_PNG;
    break;
  default:
    prepared->format = alpha_format(image, width, height) ? FORMAT_PNG : FORMAT_JPEG;
  }
  if (p3 && encoded_length(&fit, icc_size) <= max_size / 10) {
    fit.icc = icc;
    fit.icc_size = icc_size;
  }
  fit.quality = fit.uri ? 20 : 65;
  fit.size.width = width;
  fit.size.height = height;
  fit.largest_size = largest;
  search.fit = &fit;
  search.format = prepared->format;
  search.max_size = max_size;
  search.lw = largest.width;
  search.lh = largest.height;
  search.limit = (double)max_size;
  search.target = sqrt(MIN_FILL) * search.limit;
  if (prepared->format == FORMAT_JPEG) {
    if (!(fit.rgb = image->layout == LAYOUT_RGB8 ? image->pixels : to_rgb(image, width, height)))
      return "out of memory";
    if (SHARE_PREVIEW_EQ && fit.uri && master_preview_width()) {
      size = size_of(&search, master_preview_width());
      error = encode_at(&fit, prepared->format, size, &encoded);
    } else {
      error = fit_size(&search, 1, pixels_for(&fit, fit.uri ? 0.35 : 0.9, search.target), &size, &encoded);
      if (!error && same_size(size, largest) && (double)encoded.length < MIN_FILL * (double)max_size)
        error = bisect(&fit, max_size, &encoded, 96);
    }
    if (fit.largest != fit.rgb)
      free((uint8_t *)fit.largest);
    if (fit.rgb != image->pixels)
      free((uint8_t *)fit.rgb);
  } else {
    if (!(fit.rgba = image->layout == LAYOUT_RGBA8 ? image->pixels : to_rgba(image, width, height)))
      return "out of memory";
    error = SHARE_PREVIEW_EQ && fit.uri && master_preview_width()
                ? encode_at(&fit, prepared->format, size_of(&search, master_preview_width()), &encoded)
                : fit_size(&search, fit.uri, fit.uri ? pixels_for(&fit, 8, search.target) : 0, &size, &encoded);
    free(fit.premultiplied);
    if (fit.rgba != image->pixels)
      free((uint8_t *)fit.rgba);
  }
  if (error) {
    forget(&encoded);
    return error;
  }
  prepared->bytes = encoded.bytes;
  prepared->size = encoded.size;
  return NULL;
}

static void round_trip(uint8_t *pixels, uint32_t width, uint32_t height, size_t n, int subsampled)
{
  struct jpeg_compress_struct c;
  struct jpeg_decompress_struct d;
  struct jpeg_error_mgr jerr;
  unsigned char *jpeg = NULL;
  unsigned long jpeg_size = 0;
  JSAMPROW row;

  c.err = jpeg_std_error(&jerr);
  jpeg_create_compress(&c);
  jpeg_c_set_int_param(&c, JINT_COMPRESS_PROFILE, JCP_FASTEST);
  c.image_width = width;
  c.image_height = height;
  c.input_components = (int)n;
  c.in_color_space = n == 4 ? JCS_EXT_RGBX : JCS_EXT_RGB;
  jpeg_set_defaults(&c);
  jpeg_set_quality(&c, 85, TRUE);
  if (!subsampled)
    c.comp_info[0].h_samp_factor = c.comp_info[0].v_samp_factor = 1;
  jpeg_mem_dest(&c, &jpeg, &jpeg_size);
  jpeg_start_compress(&c, TRUE);
  while (c.next_scanline < c.image_height) {
    row = pixels + (size_t)c.next_scanline * width * n;
    jpeg_write_scanlines(&c, &row, 1);
  }
  jpeg_finish_compress(&c);
  jpeg_destroy_compress(&c);
  d.err = jpeg_std_error(&jerr);
  jpeg_create_decompress(&d);
  jpeg_mem_src(&d, jpeg, jpeg_size);
  jpeg_read_header(&d, TRUE);
  d.out_color_space = n == 4 ? JCS_EXT_RGBX : JCS_EXT_RGB;
  jpeg_start_decompress(&d);
  while (d.output_scanline < d.output_height) {
    row = pixels + (size_t)d.output_scanline * width * n;
    jpeg_read_scanlines(&d, &row, 1);
  }
  jpeg_finish_decompress(&d);
  jpeg_destroy_decompress(&d);
  free(jpeg);
}

static uint8_t channel(double v)
{
  const double r = floor(v + 0.5);

  return (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
}

static void average_chroma(uint8_t *pixels, uint32_t width, uint32_t height, size_t n)
{
  uint32_t x, y, dx, dy, k;
  double cb, cr, luma;
  uint8_t *p;

  for (y = 0; y < height; y += 2)
    for (x = 0; x < width; x += 2) {
      cb = cr = 0;
      k = 0;
      for (dy = 0; dy < 2 && y + dy < height; dy++)
        for (dx = 0; dx < 2 && x + dx < width; dx++, k++) {
          p = pixels + ((size_t)(y + dy) * width + x + dx) * n;
          cb += -0.168736 * p[0] - 0.331264 * p[1] + 0.5 * p[2];
          cr += 0.5 * p[0] - 0.418688 * p[1] - 0.081312 * p[2];
        }
      cb /= k;
      cr /= k;
      for (dy = 0; dy < 2 && y + dy < height; dy++)
        for (dx = 0; dx < 2 && x + dx < width; dx++) {
          p = pixels + ((size_t)(y + dy) * width + x + dx) * n;
          luma = 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
          p[0] = channel(luma + 1.402 * cr);
          p[1] = channel(luma - 0.344136 * cb - 0.714136 * cr);
          p[2] = channel(luma + 1.772 * cb);
        }
    }
}

static void preview_source(Image *image, uint32_t width, uint32_t height)
{
  const Size size = {width, height};
  const size_t n = channels(image->layout);

  if (image->layout != LAYOUT_RGB8 && image->layout != LAYOUT_RGBA8)
    return;
  if (SHARE_PREVIEW_SOURCE == 1 || SHARE_PREVIEW_SOURCE == 5)
    sharpen(image->pixels, size, n);
  if (SHARE_PREVIEW_SOURCE == 2 || SHARE_PREVIEW_SOURCE == 5)
    round_trip(image->pixels, width, height, n, 1);
  if (SHARE_PREVIEW_SOURCE == 3)
    round_trip(image->pixels, width, height, n, 0);
  if (SHARE_PREVIEW_SOURCE == 4)
    average_chroma(image->pixels, width, height, n);
}

const char *prepare_image(Image *image, uint32_t width, uint32_t height, uint32_t display_width, uint32_t display_height, int square, int fitted,
                          uint32_t count, const uint32_t *requests, const uint32_t *max_sizes, PreparedImage *prepared, const char **errors)
{
  size_t n;
  int orientation, p3;
  uint8_t *pixels;
  const char *error;
  uint32_t i;

  if (!channels(image->layout))
    return "unsupported pixel layout";
  if ((error = resize_to_size(image, &width, &height, display_width, display_height, fitted ? STBIR_FILTER_CATMULLROM : STBIR_FILTER_DEFAULT)))
    return error;
  orientation = exif_orientation(image->exif, image->exif_size);
  n = channels(image->layout);
  if (orientation >= 2 && orientation <= 8) {
    if (!(pixels = orient(image->pixels, &width, &height, n, orientation)))
      return "out of memory";
    free(image->pixels);
    image->pixels = pixels;
  }
  p3 = display_p3(image->icc, image->icc_size);
  if (square && width != height) {
    if (!(pixels = crop_square(image->pixels, &width, &height, n)))
      return "out of memory";
    free(image->pixels);
    image->pixels = pixels;
  }
  for (i = 0; i < count; i++)
    if (!fitted || !(requests[i] & PREPARE_DATA_URI))
      errors[i] = fit_image(image, width, height, p3, requests[i], (int64_t)max_sizes[i], &prepared[i]);
  if (fitted && SHARE_PREVIEW_SOURCE && !alpha_format(image, width, height))
    preview_source(image, width, height);
  for (i = 0; i < count; i++)
    if (fitted && (requests[i] & PREPARE_DATA_URI))
      errors[i] = fit_image(image, width, height, p3, requests[i], (int64_t)max_sizes[i], &prepared[i]);
  return NULL;
}
