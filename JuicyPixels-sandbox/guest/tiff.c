#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "guest.h"
#include "tiffiop.h"
#include "zlib.h"

typedef struct {
  const uint8_t *data;
  uint64_t size;
  uint64_t offset;
} Input;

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

static const char *failure(void)
{
  return guest_message(reported[0] ? reported : "invalid TIFF");
}

static const char *open_tiff(Input *input, TIFF **tif, uint32_t *width, uint32_t *height)
{
  char refusal[1024];

  reported[0] = 0;
  if (!(*tif = TIFFClientOpen("tiff", "r", input, read_input, write_nothing, seek_input, close_input, input_size, map_input, NULL)))
    return failure();
  TIFFGetField(*tif, TIFFTAG_IMAGEWIDTH, width);
  TIFFGetField(*tif, TIFFTAG_IMAGELENGTH, height);
  if (*width > SANDBOX_MAX_SIDE || *height > SANDBOX_MAX_SIDE)
    return "image side exceeds 16384";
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

static const char *read_icc_profile(TIFF *tif, Image *image)
{
  uint32_t size;
  void *profile;
  uint8_t *copy;

  if (!TIFFGetField(tif, TIFFTAG_ICCPROFILE, &size, &profile))
    return NULL;
  if (!(copy = malloc(size ? size : 1)))
    return "image is too large";
  memcpy(copy, profile, size);
  image->icc = copy;
  image->icc_size = size;
  return NULL;
}

const char *tiff_pixels(const uint8_t *data, size_t size, Image *image, uint32_t *width, uint32_t *height)
{
  Input input = {data, size, 0};
  TIFFRGBAImage rgba;
  char refusal[1024];
  TIFF *tif;
  const char *error = open_tiff(&input, &tif, width, height);

  if (!error && !TIFFRGBAImageBegin(&rgba, tif, 1, refusal))
    error = guest_message(refusal);
  if (!error) {
    rgba.req_orientation = rgba.orientation;
    image->layout = rgba.isContig && rgba.samplesperpixel == 2 && rgba.alpha == EXTRASAMPLE_UNASSALPHA ? LAYOUT_RGBA8 : LAYOUT_RGBA8_PREMULTIPLIED;
    if (!(image->pixels = malloc((size_t)*width * *height * 4)))
      error = "image is too large";
    else if (!TIFFRGBAImageGet(&rgba, (uint32_t *)image->pixels, *width, *height))
      error = failure();
    TIFFRGBAImageEnd(&rgba);
  }
  if (!error)
    error = read_icc_profile(tif, image);
  if (tif)
    TIFFClose(tif);
  return error;
}
