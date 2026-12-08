#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "guest.h"
#include "tiffiop.h"
#include "jpeglib.h"
#include "zlib.h"

typedef struct {
  const uint8_t *data;
  uint64_t size;
  uint64_t offset;
} Input;

typedef struct {
  uint16_t bits;
  uint16_t colours;
  uint16_t alpha;
  uint16_t channels;
  uint16_t planes;
  uint16_t chunk_samples;
} FloatLayout;

typedef struct {
  FloatLayout layout;
  int to_srgb;
  double matrix[3][3];
  double alpha_thresholds[255];
  double colour_thresholds[255];
} FloatConversion;

static const int32_t srgb_colorants[3][3] = {{0x6FA2, 0x6299, 0x24A0}, {0x38F5, 0xB785, 0x0F84}, {0x0390, 0x18DA, 0xB6CF}};

static char reported[SANDBOX_MESSAGE_SIZE];

static void report(const char *module, const char *format, va_list arguments)
{
  char text[SANDBOX_MESSAGE_SIZE];

  if (reported[0])
    return;
  vsnprintf(text, sizeof(text), format, arguments);
  snprintf(reported, sizeof(reported), "%s: %s", module ? module : "tiff", text);
  guest_message(reported);
}

TIFFErrorHandler _TIFFwarningHandler = NULL;

TIFFErrorHandler _TIFFerrorHandler = report;

void *_TIFFmalloc(tmsize_t size)
{
  return size ? malloc((size_t)size) : NULL;
}

void *_TIFFcalloc(tmsize_t count, tmsize_t size)
{
  return count && size ? calloc((size_t)count, (size_t)size) : NULL;
}

void *_TIFFrealloc(void *pointer, tmsize_t size)
{
  return realloc(pointer, (size_t)size);
}

void _TIFFfree(void *pointer)
{
  free(pointer);
}

void _TIFFmemset(void *pointer, int value, tmsize_t size)
{
  memset(pointer, value, (size_t)size);
}

void _TIFFmemcpy(void *destination, const void *source, tmsize_t size)
{
  memcpy(destination, source, (size_t)size);
}

int _TIFFmemcmp(const void *a, const void *b, tmsize_t size)
{
  return memcmp(a, b, (size_t)size);
}

int TIFFFlush(TIFF *tif)
{
  (void)tif;
  __builtin_trap();
}

int TIFFFlushData1(TIFF *tif)
{
  (void)tif;
  __builtin_trap();
}

int TIFFSetupStrips(TIFF *tif)
{
  (void)tif;
  __builtin_trap();
}

int deflateInit_(z_streamp stream, int level, const char *version, int size)
{
  (void)stream;
  (void)level;
  (void)version;
  (void)size;
  __builtin_trap();
}

int deflate(z_streamp stream, int flush)
{
  (void)stream;
  (void)flush;
  __builtin_trap();
}

int deflateEnd(z_streamp stream)
{
  (void)stream;
  __builtin_trap();
}

int deflateReset(z_streamp stream)
{
  (void)stream;
  __builtin_trap();
}

int deflateParams(z_streamp stream, int level, int strategy)
{
  (void)stream;
  (void)level;
  (void)strategy;
  __builtin_trap();
}

void unused_jpeg_CreateCompress(j_compress_ptr cinfo, int version, size_t size)
{
  (void)cinfo;
  (void)version;
  (void)size;
  __builtin_trap();
}

void unused_jpeg_finish_compress(j_compress_ptr cinfo)
{
  (void)cinfo;
  __builtin_trap();
}

void unused_jpeg_set_colorspace(j_compress_ptr cinfo, J_COLOR_SPACE colorspace)
{
  (void)cinfo;
  (void)colorspace;
  __builtin_trap();
}

void unused_jpeg_set_defaults(j_compress_ptr cinfo)
{
  (void)cinfo;
  __builtin_trap();
}

void unused_jpeg_set_quality(j_compress_ptr cinfo, int quality, boolean baseline)
{
  (void)cinfo;
  (void)quality;
  (void)baseline;
  __builtin_trap();
}

void unused_jpeg_start_compress(j_compress_ptr cinfo, boolean tables)
{
  (void)cinfo;
  (void)tables;
  __builtin_trap();
}

void unused_jpeg_suppress_tables(j_compress_ptr cinfo, boolean suppress)
{
  (void)cinfo;
  (void)suppress;
  __builtin_trap();
}

JDIMENSION unused_jpeg_write_raw_data(j_compress_ptr cinfo, JSAMPIMAGE data, JDIMENSION lines)
{
  (void)cinfo;
  (void)data;
  (void)lines;
  __builtin_trap();
}

JDIMENSION unused_jpeg_write_scanlines(j_compress_ptr cinfo, JSAMPARRAY rows, JDIMENSION lines)
{
  (void)cinfo;
  (void)rows;
  (void)lines;
  __builtin_trap();
}

void unused_jpeg_write_tables(j_compress_ptr cinfo)
{
  (void)cinfo;
  __builtin_trap();
}

static tmsize_t read_input(thandle_t handle, void *buffer, tmsize_t size)
{
  Input *input = handle;
  uint64_t count = input->offset < input->size ? input->size - input->offset : 0;

  if (count > (uint64_t)size)
    count = (uint64_t)size;
  if (count)
    memcpy(buffer, input->data + input->offset, (size_t)count);
  input->offset += count;
  return (tmsize_t)count;
}

static tmsize_t write_nothing(thandle_t handle, void *buffer, tmsize_t size)
{
  (void)handle;
  (void)buffer;
  (void)size;
  return 0;
}

static toff_t seek_input(thandle_t handle, toff_t offset, int whence)
{
  Input *input = handle;

  input->offset = whence == SEEK_END ? input->size + offset : whence == SEEK_CUR ? input->offset + offset : offset;
  return input->offset;
}

static int close_input(thandle_t handle)
{
  (void)handle;
  return 0;
}

static toff_t input_size(thandle_t handle)
{
  return ((Input *)handle)->size;
}

static int map_input(thandle_t handle, void **base, toff_t *size)
{
  Input *input = handle;

  *base = (void *)input->data;
  *size = input->size;
  return 1;
}

static uint64_t unsigned_at(const uint8_t *bytes, int n, int little_endian)
{
  uint64_t value = 0;
  int i;

  for (i = 0; i < n; i++)
    value = value << 8 | bytes[little_endian ? n - 1 - i : i];
  return value;
}

static void read_first_directory(const uint8_t *data, uint64_t size, Image *image)
{
  uint8_t *exif;
  uint64_t directory, length;
  int little_endian;

  if (size < 8)
    return;
  little_endian = data[0] == 'I';
  directory = unsigned_at(data + 4, 4, little_endian);
  if (directory < 8 || directory > size || size - directory < 2)
    return;
  length = 2 + 12 * unsigned_at(data + directory, 2, little_endian);
  if (length + 4 > size - directory || !(exif = malloc(8 + length + 4)))
    return;
  memcpy(exif, data, 4);
  exif[4] = little_endian ? 8 : 0;
  exif[5] = exif[6] = 0;
  exif[7] = little_endian ? 0 : 8;
  memcpy(exif + 8, data + directory, (size_t)length);
  memset(exif + 8 + length, 0, 4);
  image->exif = exif;
  image->exif_size = 8 + length + 4;
}

static const char *failure(void)
{
  return guest_message(reported[0] ? reported : "invalid TIFF");
}

static int has_float_samples(TIFF *tif)
{
  uint16_t format;

  TIFFGetFieldDefaulted(tif, TIFFTAG_SAMPLEFORMAT, &format);
  return format == SAMPLEFORMAT_IEEEFP;
}

static const char *float_layout(TIFF *tif, FloatLayout *layout)
{
  uint16_t compression, samples, planar, photometric, extras, *extra;

  TIFFGetFieldDefaulted(tif, TIFFTAG_COMPRESSION, &compression);
  TIFFGetFieldDefaulted(tif, TIFFTAG_BITSPERSAMPLE, &layout->bits);
  TIFFGetFieldDefaulted(tif, TIFFTAG_SAMPLESPERPIXEL, &samples);
  TIFFGetFieldDefaulted(tif, TIFFTAG_PLANARCONFIG, &planar);
  TIFFGetFieldDefaulted(tif, TIFFTAG_EXTRASAMPLES, &extras, &extra);
  if (!TIFFIsCODECConfigured(compression))
    return "Sorry, requested compression method is not configured";
  if (layout->bits != 16 && layout->bits != 32)
    return "unsupported floating-point sample size";
  layout->colours = !TIFFGetField(tif, TIFFTAG_PHOTOMETRIC, &photometric) ? 0 : photometric == PHOTOMETRIC_RGB ? 3 : photometric == PHOTOMETRIC_MINISBLACK ? 1 : 0;
  if (extras && (extra[0] == EXTRASAMPLE_ASSOCALPHA || extra[0] == EXTRASAMPLE_UNASSALPHA))
    layout->alpha = extra[0];
  else if ((extras && extra[0] == EXTRASAMPLE_UNSPECIFIED && samples > 3) || (!extras && samples == 4 && layout->colours == 3))
    layout->alpha = EXTRASAMPLE_ASSOCALPHA;
  else
    layout->alpha = 0;
  layout->channels = layout->colours + (layout->alpha ? 1 : 0);
  if (layout->colours == 0 || samples < layout->channels)
    return "unsupported floating-point photometric interpretation";
  layout->planes = planar == PLANARCONFIG_SEPARATE ? layout->channels : 1;
  layout->chunk_samples = planar == PLANARCONFIG_SEPARATE ? 1 : samples;
  return NULL;
}

static const char *open_tiff(Input *input, TIFF **tif, uint32_t *width, uint32_t *height)
{
  char refusal[1024];
  FloatLayout layout;
  uint16_t compression;

  reported[0] = 0;
  if (!(*tif = TIFFClientOpen("tiff", "r", input, read_input, write_nothing, seek_input, close_input, input_size, map_input, NULL)))
    return failure();
  TIFFGetField(*tif, TIFFTAG_IMAGEWIDTH, width);
  TIFFGetField(*tif, TIFFTAG_IMAGELENGTH, height);
  if (*width > SANDBOX_MAX_SIDE || *height > SANDBOX_MAX_SIDE)
    return "image side exceeds 16384";
  TIFFGetFieldDefaulted(*tif, TIFFTAG_COMPRESSION, &compression);
  if (compression == COMPRESSION_SGILOG || compression == COMPRESSION_SGILOG24)
    TIFFSetField(*tif, TIFFTAG_SGILOGDATAFMT, SGILOGDATAFMT_8BIT);
  if (has_float_samples(*tif))
    return float_layout(*tif, &layout);
  if (!TIFFRGBAImageOK(*tif, refusal))
    return guest_message(refusal);
  return NULL;
}

const char *tiff_header(const uint8_t *data, size_t size, uint32_t *width, uint32_t *height)
{
  Input input = {data, size, 0};
  TIFF *tif;
  const char *error = open_tiff(&input, &tif, width, height);

  if (tif)
    TIFFClose(tif);
  return error;
}

static void read_icc_profile(TIFF *tif, Image *image)
{
  uint32_t size;
  void *profile;
  uint8_t *copy;

  if (!TIFFGetField(tif, TIFFTAG_ICCPROFILE, &size, &profile) || !profile || !(copy = malloc(size)))
    return;
  memcpy(copy, profile, size);
  image->icc = copy;
  image->icc_size = size;
}

static const char *rgba_pixels(TIFF *tif, Image *image, uint32_t width, uint32_t height)
{
  TIFFRGBAImage rgba;
  char refusal[1024];
  const char *error = NULL;

  if (!TIFFRGBAImageBegin(&rgba, tif, 1, refusal))
    return guest_message(refusal);
  rgba.req_orientation = rgba.orientation;
  image->layout = rgba.isContig && rgba.samplesperpixel == 2 && rgba.alpha == EXTRASAMPLE_UNASSALPHA ? LAYOUT_RGBA8 : LAYOUT_RGBA8_PREMULTIPLIED;
  if (!(image->pixels = malloc((size_t)width * height * 4)))
    error = "image is too large";
  else if (!TIFFRGBAImageGet(&rgba, (uint32_t *)image->pixels, width, height))
    error = failure();
  TIFFRGBAImageEnd(&rgba);
  if (!error)
    read_icc_profile(tif, image);
  return error;
}

static uint32_t be32(const uint8_t *p)
{
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static const uint8_t *icc_tag(const uint8_t *profile, uint32_t size, const char *signature, uint32_t *length)
{
  const uint32_t count = size >= 132 ? be32(profile + 128) : 0;
  uint32_t i, offset;

  for (i = 0; i < count && i < (size - 132) / 12; i++) {
    const uint8_t *entry = profile + 132 + 12 * i;

    if (memcmp(entry, signature, 4))
      continue;
    offset = be32(entry + 4);
    *length = be32(entry + 8);
    return offset <= size && *length <= size - offset ? profile + offset : NULL;
  }
  return NULL;
}

static int linear_curve(const uint8_t *profile, uint32_t size, const char *signature)
{
  uint32_t length;
  const uint8_t *curve = icc_tag(profile, size, signature, &length);

  if (!curve || length < 12)
    return 0;
  if (!memcmp(curve, "curv", 4))
    return be32(curve + 8) == 0 || (be32(curve + 8) == 1 && length >= 14 && curve[12] == 1 && curve[13] == 0);
  return !memcmp(curve, "para", 4) && length >= 16 && curve[8] == 0 && curve[9] == 0 && be32(curve + 12) == 0x10000;
}

static int colorants(const uint8_t *profile, uint32_t size, double xyz[3][3])
{
  static const char *const signatures[3] = {"rXYZ", "gXYZ", "bXYZ"};
  uint32_t length;
  int c, i;

  for (c = 0; c < 3; c++) {
    const uint8_t *tag = icc_tag(profile, size, signatures[c], &length);

    if (!tag || length < 20 || memcmp(tag, "XYZ ", 4))
      return 0;
    for (i = 0; i < 3; i++)
      xyz[i][c] = (int32_t)be32(tag + 8 + 4 * i) / 65536.0;
  }
  return 1;
}

static void srgb_matrix(const double xyz[3][3], double matrix[3][3])
{
  double srgb[3][3], inverse[3][3], determinant;
  int i, j, k;

  for (i = 0; i < 3; i++)
    for (j = 0; j < 3; j++)
      srgb[i][j] = srgb_colorants[i][j] / 65536.0;
  determinant = srgb[0][0] * (srgb[1][1] * srgb[2][2] - srgb[1][2] * srgb[2][1]) - srgb[0][1] * (srgb[1][0] * srgb[2][2] - srgb[1][2] * srgb[2][0]) +
                srgb[0][2] * (srgb[1][0] * srgb[2][1] - srgb[1][1] * srgb[2][0]);
  for (i = 0; i < 3; i++)
    for (j = 0; j < 3; j++)
      inverse[i][j] = (srgb[(j + 1) % 3][(i + 1) % 3] * srgb[(j + 2) % 3][(i + 2) % 3] - srgb[(j + 1) % 3][(i + 2) % 3] * srgb[(j + 2) % 3][(i + 1) % 3]) /
                      determinant;
  for (i = 0; i < 3; i++)
    for (j = 0; j < 3; j++)
      for (matrix[i][j] = 0, k = 0; k < 3; k++)
        matrix[i][j] += inverse[i][k] * xyz[k][j];
}

static int linear_light(const uint8_t *profile, uint32_t size, uint16_t colours, double matrix[3][3])
{
  double xyz[3][3];

  if (size < 132)
    return 0;
  if (colours == 1)
    return !memcmp(profile + 16, "GRAY", 4) && linear_curve(profile, size, "kTRC");
  if (memcmp(profile + 16, "RGB ", 4) || !linear_curve(profile, size, "rTRC") || !linear_curve(profile, size, "gTRC") ||
      !linear_curve(profile, size, "bTRC") || !colorants(profile, size, xyz))
    return 0;
  srgb_matrix(xyz, matrix);
  return 1;
}

static void level_thresholds(double thresholds[255], int to_srgb)
{
  int k;

  for (k = 1; k < 256; k++) {
    const double encoded = (k - 0.5) / 255;

    thresholds[k - 1] = !to_srgb ? encoded : encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4);
  }
}

static uint8_t level(const double thresholds[255], double value)
{
  uint32_t found = 0, step;

  for (step = 128; step; step >>= 1)
    if (thresholds[found + step - 1] <= value)
      found += step;
  return (uint8_t)found;
}

static double sample_value(const uint8_t *sample, uint16_t bits)
{
  uint16_t half;
  float single;
  int exponent;
  double magnitude;

  if (bits == 32) {
    memcpy(&single, sample, sizeof(single));
    return single;
  }
  memcpy(&half, sample, sizeof(half));
  exponent = half >> 10 & 0x1F;
  magnitude = exponent == 0x1F ? (half & 0x3FF ? NAN : INFINITY) : ldexp(exponent ? (half & 0x3FF) | 0x400 : half & 0x3FF, (exponent ? exponent : 1) - 25);
  return half & 0x8000 ? -magnitude : magnitude;
}

static void float_pixel(const FloatConversion *conversion, double samples[4], uint8_t *rgba)
{
  const FloatLayout *layout = &conversion->layout;
  const double alpha = layout->alpha ? samples[layout->colours] : 1, coverage = alpha > 0 ? (alpha < 1 ? alpha : 1) : 0;
  int c, i;

  if (layout->alpha == EXTRASAMPLE_ASSOCALPHA)
    for (c = 0; c < layout->colours; c++)
      samples[c] = coverage > 0 ? samples[c] / coverage : 0;
  for (c = 0; c < 3; c++) {
    double value = samples[layout->colours == 3 ? c : 0];

    if (layout->colours == 3 && conversion->to_srgb)
      for (value = 0, i = 0; i < 3; i++)
        value += conversion->matrix[c][i] * samples[i];
    rgba[c] = level(conversion->colour_thresholds, value);
  }
  rgba[3] = level(conversion->alpha_thresholds, alpha);
}

static const char *convert_float_chunks(TIFF *tif, const FloatConversion *conversion, uint8_t *rgba, uint32_t width, uint32_t height)
{
  const FloatLayout *layout = &conversion->layout;
  const int tiled = TIFFIsTiled(tif);
  const tmsize_t chunk_size = tiled ? TIFFTileSize(tif) : TIFFStripSize(tif);
  const uint32_t bytes = layout->bits / 8;
  uint32_t chunk_width = width, chunk_height = height, x0, y0, x, y, p, s;
  double samples[4];
  uint8_t *chunks;
  const char *error = NULL;

  if (tiled) {
    TIFFGetField(tif, TIFFTAG_TILEWIDTH, &chunk_width);
    TIFFGetField(tif, TIFFTAG_TILELENGTH, &chunk_height);
  } else {
    TIFFGetFieldDefaulted(tif, TIFFTAG_ROWSPERSTRIP, &chunk_height);
  }
  if (chunk_size <= 0)
    return failure();
  if ((uint64_t)chunk_size * layout->planes > SIZE_MAX || !(chunks = malloc((size_t)chunk_size * layout->planes)))
    return "image is too large";
  for (y0 = 0; !error && y0 < height; y0 += chunk_height)
    for (x0 = 0; !error && x0 < width; x0 += chunk_width) {
      for (p = 0; !error && p < layout->planes; p++)
        if ((tiled ? TIFFReadEncodedTile(tif, TIFFComputeTile(tif, x0, y0, 0, (uint16_t)p), chunks + (size_t)chunk_size * p, chunk_size)
                   : TIFFReadEncodedStrip(tif, TIFFComputeStrip(tif, y0, (uint16_t)p), chunks + (size_t)chunk_size * p, chunk_size)) < 0)
          error = failure();
      for (y = y0; !error && y < height && y - y0 < chunk_height; y++)
        for (x = x0; x < width && x - x0 < chunk_width; x++) {
          const size_t at = ((size_t)(y - y0) * chunk_width + (x - x0)) * layout->chunk_samples;

          for (s = 0; s < layout->channels; s++)
            samples[s] = sample_value(layout->planes > 1 ? chunks + (size_t)chunk_size * s + at * bytes : chunks + (at + s) * bytes, layout->bits);
          float_pixel(conversion, samples, rgba + ((size_t)y * width + x) * 4);
        }
    }
  free(chunks);
  return error;
}

static const char *float_pixels(TIFF *tif, Image *image, uint32_t width, uint32_t height)
{
  FloatConversion conversion;
  uint32_t profile_size;
  void *profile;
  const char *error = float_layout(tif, &conversion.layout);

  if (error)
    return error;
  conversion.to_srgb = TIFFGetField(tif, TIFFTAG_ICCPROFILE, &profile_size, &profile) && profile &&
                       linear_light(profile, profile_size, conversion.layout.colours, conversion.matrix);
  level_thresholds(conversion.alpha_thresholds, 0);
  level_thresholds(conversion.colour_thresholds, conversion.to_srgb);
  image->layout = LAYOUT_RGBA8;
  if (!(image->pixels = malloc((size_t)width * height * 4)))
    return "image is too large";
  if ((error = convert_float_chunks(tif, &conversion, image->pixels, width, height)))
    return error;
  if (!conversion.to_srgb)
    read_icc_profile(tif, image);
  return NULL;
}

const char *tiff_pixels(const uint8_t *data, size_t size, Image *image, uint32_t *width, uint32_t *height)
{
  Input input = {data, size, 0};
  TIFF *tif;
  const char *error = open_tiff(&input, &tif, width, height);

  if (!error)
    error = has_float_samples(tif) ? float_pixels(tif, image, *width, *height) : rgba_pixels(tif, image, *width, *height);
  if (tif)
    TIFFClose(tif);
  if (!error) {
    read_first_directory(data, size, image);
    colour_convert(image, (size_t)*width * *height);
  }
  return error;
}
