#include <setjmp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "jpeglib.h"
#include "jerror.h"
#include "turbojpeg.h"

int jpeg_turbo_encode(const unsigned char *pixels, int width, int height, int pixelFormat, int quality, const unsigned char *icc,
                      unsigned int iccSize, unsigned char **jpeg, size_t *jpegSize, char *error);

enum { MODE_PIPELINE, MODE_ICC, MODE_444, MODE_422, MODE_GREY };

enum { CONTENTS = 16, MAX_PHOTOS = 8 };

typedef struct {
  uint64_t state;
} Rng;

typedef struct {
  uint32_t index;
  int mode, quality, width, height, content;
  uint64_t seed;
} Case;

typedef struct {
  uint8_t *rgb;
  int width, height;
} Photo;

typedef struct {
  struct jpeg_error_mgr pub;
  jmp_buf jump;
} Failure;

typedef struct {
  struct jpeg_compress_struct cinfo;
  Failure failure;
  unsigned char *jpeg;
  unsigned long size;
} Sampled;

typedef struct {
  int mode, quality, width, height, content;
} Large;

static const Large large_cases[] = {
  {MODE_PIPELINE, 75, 1456, 1456, 0},  {MODE_GREY, 90, 2048, 1024, 0},     {MODE_444, 50, 1536, 1400, 9},      {MODE_PIPELINE, 95, 1024, 1024, 1},
  {MODE_PIPELINE, 85, 1280, 720, 6},   {MODE_PIPELINE, 65, 1280, 720, 15}, {MODE_PIPELINE, 20, 2000, 1500, 7}, {MODE_444, 100, 1024, 768, 6},
  {MODE_GREY, 1, 1600, 1200, 9},       {MODE_PIPELINE, 92, 1500, 1500, 8}, {MODE_422, 80, 1300, 977, 13},      {MODE_PIPELINE, 99, 1201, 1199, 2},
  {MODE_PIPELINE, 88, 1456, 1456, 9},  {MODE_ICC, 72, 1100, 1700, 4},      {MODE_GREY, 97, 1500, 1500, 1},     {MODE_PIPELINE, 94, 1920, 1080, 6},
};

static Photo photos[MAX_PHOTOS];
static int photo_count;
static uint32_t current;
static uint8_t icc[600];
static uint64_t total_bytes;
static uint32_t total_cases, total_errors;
static uint32_t crc_table[256];

#ifdef __wasm__
_Noreturn void speed_diff_longjmp(void)
{
  printf("%u error\n", current);
  fflush(stdout);
  exit(3);
}
#endif

static uint64_t mix(uint64_t x)
{
  x += 0x9e3779b97f4a7c15ull;
  x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ull;
  x = (x ^ (x >> 27)) * 0x94d049bb133111ebull;
  return x ^ (x >> 31);
}

static uint32_t next(Rng *rng)
{
  rng->state = mix(rng->state);
  return (uint32_t)(rng->state >> 32);
}

static uint32_t below(Rng *rng, uint32_t n)
{
  return (uint32_t)(((uint64_t)next(rng) * n) >> 32);
}

static uint64_t seed_of(Rng *rng)
{
  const uint64_t high = next(rng);

  return high << 32 | next(rng);
}

static int encode_side(Rng *rng)
{
  const uint32_t p = below(rng, 100);

  if (p < 45)
    return 1 + (int)below(rng, 24);
  if (p < 75)
    return 25 + (int)below(rng, 48);
  if (p < 93)
    return 73 + (int)below(rng, 128);
  return 201 + (int)below(rng, 320);
}

static int image_side(Rng *rng)
{
  const uint32_t p = below(rng, 100);

  if (p < 35)
    return 1 + (int)below(rng, 64);
  if (p < 75)
    return 65 + (int)below(rng, 236);
  if (p < 95)
    return 301 + (int)below(rng, 400);
  return 701 + (int)below(rng, 700);
}

static Case case_of(uint32_t index)
{
  Rng rng = {mix(0x5eed000000000000ull + index)};
  Case c;
  uint32_t p;

  c.index = index;
  p = below(&rng, 100);
  c.mode = p < 50 ? MODE_PIPELINE : p < 58 ? MODE_ICC : p < 75 ? MODE_444 : p < 82 ? MODE_422 : MODE_GREY;
  p = below(&rng, 100);
  c.quality = p < 50 ? 1 + (int)below(&rng, 100) : p < 85 ? 65 + (int)below(&rng, 31) : p < 93 ? 20 : 96 + (int)below(&rng, 5);
  c.width = encode_side(&rng);
  c.height = encode_side(&rng);
  c.content = (int)below(&rng, CONTENTS);
  c.seed = seed_of(&rng);
  return c;
}

static uint8_t clamped(int v)
{
  return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static void colour_of(Rng *rng, uint8_t colour[3])
{
  colour[0] = (uint8_t)next(rng);
  colour[1] = (uint8_t)next(rng);
  colour[2] = (uint8_t)next(rng);
}

static void rectangle(uint8_t *rgb, int width, int height, int x0, int y0, int w, int h, const uint8_t colour[3])
{
  int x, y;

  for (y = y0 < 0 ? 0 : y0; y < y0 + h && y < height; y++)
    for (x = x0 < 0 ? 0 : x0; x < x0 + w && x < width; x++)
      memcpy(rgb + ((size_t)y * width + x) * 3, colour, 3);
}

static int reflected(int i, int n)
{
  i %= 2 * n;
  return i < n ? i : 2 * n - 1 - i;
}

static const uint8_t *photo_pixel(const Photo *p, int x, int y)
{
  return p->rgb + ((size_t)reflected(y, p->height) * p->width + reflected(x, p->width)) * 3;
}

static void fill(const Case *c, uint8_t *rgb)
{
  static const int block_sizes[8] = {1, 2, 3, 4, 5, 7, 8, 16};
  static const int periods[6] = {1, 2, 3, 4, 8, 16};
  const int w = c->width, h = c->height;
  const size_t n = (size_t)w * h * 3;
  Rng rng = {c->seed};
  const Photo *p = photo_count ? &photos[below(&rng, (uint32_t)photo_count)] : NULL;
  const int photographic = c->content == 6 || c->content == 7 || c->content == 15;
  uint8_t a[3], b[3];
  int x, y, k, size, amplitude, middle, split, ox, oy, dx, dy, count;
  size_t i;

  colour_of(&rng, a);
  colour_of(&rng, b);
  ox = (int)below(&rng, 4096);
  oy = (int)below(&rng, 4096);
  switch (!p && photographic ? 1 : c->content) {
  case 0:
    for (i = 0; i < n; i += 3)
      memcpy(rgb + i, a, 3);
    break;
  case 1:
    for (i = 0; i < n; i++)
      rgb[i] = (uint8_t)next(&rng);
    break;
  case 2:
    for (i = 0; i < n; i++)
      rgb[i] = next(&rng) & 1 ? 255 : 0;
    break;
  case 3:
    for (i = 0; i < n; i += 3)
      memset(rgb + i, next(&rng) & 1 ? 255 : 0, 3);
    break;
  case 4:
    size = block_sizes[below(&rng, 8)];
    for (y = 0; y < h; y += size)
      for (x = 0; x < w; x += size) {
        colour_of(&rng, a);
        rectangle(rgb, w, h, x, y, size, size, a);
      }
    break;
  case 5:
    dx = (int)below(&rng, 3);
    dy = (int)below(&rng, 3);
    count = dx * (w - 1) + dy * (h - 1);
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        for (k = 0; k < 3; k++)
          rgb[((size_t)y * w + x) * 3 + k] = (uint8_t)(count ? a[k] + ((int)b[k] - a[k]) * (dx * x + dy * y) / count : a[k]);
    break;
  case 6:
  case 7:
    amplitude = c->content == 7 ? 1 + (int)below(&rng, 24) : 0;
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        for (k = 0; k < 3; k++)
          rgb[((size_t)y * w + x) * 3 + k] =
            clamped(photo_pixel(p, ox + x, oy + y)[k] + (amplitude ? (int)below(&rng, 2 * (uint32_t)amplitude + 1) - amplitude : 0));
    break;
  case 8:
    memset(rgb, 255, n);
    count = 1 + (int)below(&rng, 12);
    for (k = 0; k < count; k++) {
      colour_of(&rng, b);
      b[0] /= 4;
      b[1] /= 4;
      b[2] /= 4;
      split = (int)below(&rng, 3);
      ox = (int)below(&rng, (uint32_t)w);
      oy = (int)below(&rng, (uint32_t)h);
      dx = split == 1 ? w : 1 + (int)below(&rng, split ? (uint32_t)w : 3);
      dy = split == 0 ? h : 1 + (int)below(&rng, split == 1 ? 3 : (uint32_t)h);
      rectangle(rgb, w, h, split == 1 ? 0 : ox, split == 0 ? 0 : oy, dx, dy, b);
    }
    break;
  case 9:
    middle = (int)below(&rng, 256);
    amplitude = 1 + (int)below(&rng, 6);
    for (i = 0; i < n; i++)
      rgb[i] = clamped(middle + (int)below(&rng, 2 * (uint32_t)amplitude + 1) - amplitude);
    break;
  case 10:
    size = periods[below(&rng, 6)];
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        memcpy(rgb + ((size_t)y * w + x) * 3, (x / size + y / size) & 1 ? a : b, 3);
    break;
  case 11:
    size = block_sizes[below(&rng, 8)];
    for (y = 0; y < h; y += size)
      for (x = 0; x < w; x += size) {
        k = (int)below(&rng, 8);
        a[0] = k & 1 ? 255 : 0;
        a[1] = k & 2 ? 255 : 0;
        a[2] = k & 4 ? 255 : 0;
        rectangle(rgb, w, h, x, y, size, size, a);
      }
    break;
  case 12:
    split = (int)below(&rng, (uint32_t)(w + h));
    dx = (int)below(&rng, 3);
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        memcpy(rgb + ((size_t)y * w + x) * 3, (dx == 0 ? x : dx == 1 ? y : x + y) < split ? a : b, 3);
    break;
  case 13:
    for (i = 0; i < n; i += 3)
      memcpy(rgb + i, a, 3);
    count = 1 + (int)below(&rng, (uint32_t)(w * h / 8 + 1));
    for (k = 0; k < count; k++) {
      b[0] = next(&rng) & 1 ? 255 : 0;
      b[1] = next(&rng) & 1 ? 255 : 0;
      b[2] = next(&rng) & 1 ? 255 : 0;
      y = (int)below(&rng, (uint32_t)h);
      x = (int)below(&rng, (uint32_t)w);
      memcpy(rgb + ((size_t)y * w + x) * 3, b, 3);
    }
    break;
  case 14:
    dx = 1 + (int)below(&rng, 64);
    dy = (int)below(&rng, 64);
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        for (k = 0; k < 3; k++)
          rgb[((size_t)y * w + x) * 3 + k] = (uint8_t)(a[k] + (dx * x + dy * y) * (k + 1));
    break;
  default:
    size = 2 + (int)below(&rng, 7);
    for (y = 0; y < h; y++)
      for (x = 0; x < w; x++)
        memcpy(rgb + ((size_t)y * w + x) * 3, photo_pixel(p, ox + x * size, oy + y * size), 3);
  }
}

static void to_grey(const uint8_t *rgb, uint8_t *grey, size_t count)
{
  size_t i;

  for (i = 0; i < count; i++)
    grey[i] = (uint8_t)((rgb[i * 3] + 2 * rgb[i * 3 + 1] + rgb[i * 3 + 2]) / 4);
}

static uint64_t fnv(const uint8_t *bytes, size_t size)
{
  uint64_t h = 0xcbf29ce484222325ull;
  size_t i;

  for (i = 0; i < size; i++)
    h = (h ^ bytes[i]) * 0x100000001b3ull;
  return h;
}

static void *allocated(size_t size)
{
  void *p = malloc(size ? size : 1);

  if (!p) {
    fprintf(stderr, "out of memory\n");
    exit(1);
  }
  return p;
}

static void failed(j_common_ptr cinfo)
{
  longjmp(((Failure *)cinfo->err)->jump, 1);
}

static void warned(j_common_ptr cinfo, int level)
{
  if (level < 0)
    failed(cinfo);
}

static int encode_sampled(const uint8_t *rgb, int width, int height, int quality, int h, int v, unsigned char **jpeg, size_t *size, char *error)
{
  Sampled *s = calloc(1, sizeof(Sampled));
  JSAMPROW row;

  if (!s) {
    snprintf(error, JMSG_LENGTH_MAX, "out of memory");
    return -1;
  }
  s->cinfo.err = jpeg_std_error(&s->failure.pub);
  s->failure.pub.error_exit = failed;
  s->failure.pub.emit_message = warned;
  if (setjmp(s->failure.jump)) {
    (*s->cinfo.err->format_message)((j_common_ptr)&s->cinfo, error);
    jpeg_destroy_compress(&s->cinfo);
    free(s->jpeg);
    free(s);
    return -1;
  }
  jpeg_create_compress(&s->cinfo);
  jpeg_mem_dest(&s->cinfo, &s->jpeg, &s->size);
  s->cinfo.image_width = (JDIMENSION)width;
  s->cinfo.image_height = (JDIMENSION)height;
  s->cinfo.in_color_space = JCS_EXT_RGB;
  s->cinfo.input_components = 3;
  jpeg_set_defaults(&s->cinfo);
  jpeg_set_quality(&s->cinfo, quality, TRUE);
  s->cinfo.comp_info[0].h_samp_factor = h;
  s->cinfo.comp_info[0].v_samp_factor = v;
  jpeg_start_compress(&s->cinfo, TRUE);
  while (s->cinfo.next_scanline < s->cinfo.image_height) {
    row = (JSAMPROW)&rgb[(size_t)s->cinfo.next_scanline * width * 3];
    jpeg_write_scanlines(&s->cinfo, &row, 1);
  }
  jpeg_finish_compress(&s->cinfo);
  jpeg_destroy_compress(&s->cinfo);
  *jpeg = s->jpeg;
  *size = s->size;
  free(s);
  return 0;
}

static void encode_case(const Case *c)
{
  const size_t count = (size_t)c->width * c->height;
  uint8_t *rgb = allocated(count * 3), *grey = NULL;
  unsigned char *jpeg = NULL;
  size_t size = 0;
  char error[JMSG_LENGTH_MAX] = "";
  int status;

  current = c->index;
  fill(c, rgb);
  switch (c->mode) {
  case MODE_PIPELINE:
    status = jpeg_turbo_encode(rgb, c->width, c->height, TJPF_RGB, c->quality, NULL, 0, &jpeg, &size, error);
    break;
  case MODE_ICC:
    status = jpeg_turbo_encode(rgb, c->width, c->height, TJPF_RGB, c->quality, icc, sizeof(icc), &jpeg, &size, error);
    break;
  case MODE_444:
    status = encode_sampled(rgb, c->width, c->height, c->quality, 1, 1, &jpeg, &size, error);
    break;
  case MODE_422:
    status = encode_sampled(rgb, c->width, c->height, c->quality, 2, 1, &jpeg, &size, error);
    break;
  default:
    grey = allocated(count);
    to_grey(rgb, grey, count);
    status = jpeg_turbo_encode(grey, c->width, c->height, TJPF_GRAY, c->quality, NULL, 0, &jpeg, &size, error);
  }
  if (status) {
    printf("%u %d %d %d %d %d error %s\n", c->index, c->mode, c->quality, c->width, c->height, c->content, error);
    total_errors++;
  } else {
    printf("%u %d %d %d %d %d %zu %016llx\n", c->index, c->mode, c->quality, c->width, c->height, c->content, size,
           (unsigned long long)fnv(jpeg, size));
    total_bytes += size;
  }
  total_cases++;
  free(jpeg);
  free(grey);
  free(rgb);
}

static void encode_large(void)
{
  size_t k;

  for (k = 0; k < sizeof(large_cases) / sizeof(large_cases[0]); k++) {
    const Large *l = &large_cases[k];
    const Case c = {0xf0000000u + (uint32_t)k, l->mode, l->quality, l->width, l->height, l->content, mix(0x1a76e00000000000ull + k)};

    encode_case(&c);
  }
}

static int number(FILE *in, unsigned *value)
{
  int ch = fgetc(in);

  while (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '#') {
    if (ch == '#')
      while (ch != '\n' && ch != EOF)
        ch = fgetc(in);
    ch = fgetc(in);
  }
  if (ch < '0' || ch > '9')
    return 0;
  *value = 0;
  while (ch >= '0' && ch <= '9') {
    *value = *value * 10 + (unsigned)(ch - '0');
    ch = fgetc(in);
  }
  return 1;
}

static void load_photo(const char *path)
{
  FILE *in = fopen(path, "rb");
  char magic[3] = {0};
  unsigned width, height, maximum, bytes;
  uint8_t *samples;
  size_t count, i;

  if (photo_count == MAX_PHOTOS || !in || fread(magic, 1, 2, in) != 2 || strcmp(magic, "P6") || !number(in, &width) || !number(in, &height) ||
      !number(in, &maximum) || !width || !height || !maximum || maximum > 65535) {
    fprintf(stderr, "%s: not a PPM photo\n", path);
    exit(1);
  }
  bytes = maximum > 255 ? 2 : 1;
  count = (size_t)width * height * 3;
  samples = allocated(count * bytes);
  if (fread(samples, bytes, count, in) != count) {
    fprintf(stderr, "%s: truncated\n", path);
    exit(1);
  }
  fclose(in);
  photos[photo_count].rgb = allocated(count);
  for (i = 0; i < count; i++)
    photos[photo_count].rgb[i] = samples[i * bytes];
  photos[photo_count].width = (int)width;
  photos[photo_count].height = (int)height;
  photo_count++;
  free(samples);
}

static void make_crc_table(void)
{
  uint32_t n, c;
  int k;

  for (n = 0; n < 256; n++) {
    for (c = n, k = 0; k < 8; k++)
      c = c & 1 ? 0xedb88320u ^ (c >> 1) : c >> 1;
    crc_table[n] = c;
  }
}

static uint32_t crc_of(uint32_t crc, const uint8_t *bytes, size_t size)
{
  while (size--)
    crc = crc_table[(crc ^ *bytes++) & 0xff] ^ (crc >> 8);
  return crc;
}

static void big_endian(uint8_t *p, uint32_t v)
{
  p[0] = (uint8_t)(v >> 24);
  p[1] = (uint8_t)(v >> 16);
  p[2] = (uint8_t)(v >> 8);
  p[3] = (uint8_t)v;
}

static void chunk(FILE *out, const char *type, const uint8_t *data, size_t size)
{
  uint8_t header[8], trailer[4];

  big_endian(header, (uint32_t)size);
  memcpy(header + 4, type, 4);
  big_endian(trailer, crc_of(crc_of(0xffffffffu, header + 4, 4), data, size) ^ 0xffffffffu);
  if (fwrite(header, 1, 8, out) != 8 || (size && fwrite(data, 1, size, out) != size) || fwrite(trailer, 1, 4, out) != 4) {
    perror("png");
    exit(1);
  }
}

static void write_png(const char *path, const uint8_t *pixels, int width, int height, int channels)
{
  static const uint8_t signature[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, types[5] = {0, 0, 4, 2, 6}, none[1] = {0};
  const size_t stride = (size_t)width * channels, raw_size = (stride + 1) * height, blocks = raw_size / 65535 + 1;
  uint8_t ihdr[13], *raw = allocated(raw_size), *z = allocated(raw_size + blocks * 5 + 6), *q = z;
  uint32_t s1 = 1, s2 = 0;
  size_t i, at, length;
  FILE *out = fopen(path, "wb");

  if (!out) {
    perror(path);
    exit(1);
  }
  for (i = 0; i < (size_t)height; i++) {
    raw[i * (stride + 1)] = 0;
    memcpy(raw + i * (stride + 1) + 1, pixels + i * stride, stride);
  }
  *q++ = 0x78;
  *q++ = 0x01;
  for (at = 0;; at += length) {
    length = raw_size - at < 65535 ? raw_size - at : 65535;
    *q++ = (uint8_t)(at + length == raw_size);
    *q++ = (uint8_t)(length & 0xff);
    *q++ = (uint8_t)(length >> 8);
    *q++ = (uint8_t)(~length & 0xff);
    *q++ = (uint8_t)((~length >> 8) & 0xff);
    memcpy(q, raw + at, length);
    q += length;
    if (at + length == raw_size)
      break;
  }
  for (i = 0; i < raw_size; i++) {
    s1 = (s1 + raw[i]) % 65521;
    s2 = (s2 + s1) % 65521;
  }
  big_endian(q, s2 << 16 | s1);
  q += 4;
  big_endian(ihdr, (uint32_t)width);
  big_endian(ihdr + 4, (uint32_t)height);
  ihdr[8] = 8;
  ihdr[9] = types[channels];
  ihdr[10] = ihdr[11] = ihdr[12] = 0;
  if (fwrite(signature, 1, 8, out) != 8) {
    perror(path);
    exit(1);
  }
  chunk(out, "IHDR", ihdr, 13);
  chunk(out, "IDAT", z, (size_t)(q - z));
  chunk(out, "IEND", none, 0);
  if (fclose(out) != 0) {
    perror(path);
    exit(1);
  }
  free(z);
  free(raw);
}

static void write_images(const char *dir, uint32_t start, uint32_t count)
{
  static const char *const kinds[3] = {"rgb", "grey", "rgba"};
  char path[4096];
  uint32_t i;

  for (i = start; i < start + count; i++) {
    Rng rng = {mix(0x1a6e000000000000ull + i)};
    Case c;
    const uint32_t p = below(&rng, 100);
    const int kind = p < 60 ? 0 : p < 75 ? 1 : 2, alpha = (int)below(&rng, 4);
    size_t n, k;
    uint8_t *rgb, *out;
    int x, y;

    c.index = i;
    c.mode = MODE_PIPELINE;
    c.quality = 0;
    c.width = image_side(&rng);
    c.height = image_side(&rng);
    c.content = (int)below(&rng, CONTENTS);
    c.seed = seed_of(&rng);
    n = (size_t)c.width * c.height;
    rgb = allocated(n * 3);
    fill(&c, rgb);
    snprintf(path, sizeof(path), "%s/gen-%06u-c%02d-%dx%d-%s%d.png", dir, i, c.content, c.width, c.height, kinds[kind], kind == 2 ? alpha : 0);
    if (kind == 0) {
      write_png(path, rgb, c.width, c.height, 3);
    } else if (kind == 1) {
      out = allocated(n);
      to_grey(rgb, out, n);
      write_png(path, out, c.width, c.height, 1);
      free(out);
    } else {
      out = allocated(n * 4);
      for (y = 0; y < c.height; y++)
        for (x = 0; x < c.width; x++) {
          k = (size_t)y * c.width + x;
          memcpy(out + k * 4, rgb + k * 3, 3);
          out[k * 4 + 3] = alpha == 0   ? 255
                           : alpha == 1 ? (uint8_t)next(&rng)
                           : alpha == 2 ? (uint8_t)(c.width > 1 ? x * 255 / (c.width - 1) : 128)
                                        : ((x / 8 + y / 8) & 1 ? 255 : 0);
        }
      write_png(path, out, c.width, c.height, 4);
      free(out);
    }
    free(rgb);
  }
}

static void write_input(uint32_t index, const char *path)
{
  const Case c = case_of(index);
  uint8_t *rgb = allocated((size_t)c.width * c.height * 3);
  FILE *out = fopen(path, "wb");

  fill(&c, rgb);
  if (!out || fprintf(out, "P6\n%d %d\n255\n", c.width, c.height) < 0 ||
      fwrite(rgb, 3, (size_t)c.width * c.height, out) != (size_t)c.width * c.height || fclose(out) != 0) {
    perror(path);
    exit(1);
  }
  printf("%u mode %d quality %d %dx%d content %d\n", c.index, c.mode, c.quality, c.width, c.height, c.content);
  free(rgb);
}

static void decode_to_ppm(const char *input, const char *output)
{
  struct jpeg_decompress_struct cinfo;
  struct jpeg_error_mgr jerr;
  FILE *in = fopen(input, "rb"), *out = fopen(output, "wb");
  JSAMPROW row;

  if (!in || !out) {
    perror(input);
    exit(1);
  }
  cinfo.err = jpeg_std_error(&jerr);
  jpeg_create_decompress(&cinfo);
  jpeg_stdio_src(&cinfo, in);
  jpeg_read_header(&cinfo, TRUE);
  cinfo.out_color_space = JCS_RGB;
  jpeg_start_decompress(&cinfo);
  row = allocated((size_t)cinfo.output_width * 3);
  fprintf(out, "P6\n%u %u\n255\n", cinfo.output_width, cinfo.output_height);
  while (cinfo.output_scanline < cinfo.output_height) {
    jpeg_read_scanlines(&cinfo, &row, 1);
    fwrite(row, 3, cinfo.output_width, out);
  }
  jpeg_finish_decompress(&cinfo);
  jpeg_destroy_decompress(&cinfo);
  free(row);
  fclose(in);
  if (fclose(out) != 0) {
    perror(output);
    exit(1);
  }
}

#if defined(__wasm_simd128__) || defined(SPEED_DIFF_UNITS)
void jsimd_rgb_ycc_convert(j_compress_ptr cinfo, JSAMPARRAY input_buf, JSAMPIMAGE output_buf, JDIMENSION output_row, int num_rows);
void jsimd_fdct_islow(short *data);
void jpeg_fdct_islow(short *data);
void jsimd_quantize(JCOEF *coef_block, short *divisors, short *workspace);

static int64_t fixed(double x)
{
  return (int64_t)(x * 65536 + 0.5);
}

static void colour_reference(int r, int g, int b, uint8_t out[3])
{
  const int64_t half = (int64_t)1 << 15, offset = (int64_t)128 << 16;

  out[0] = (uint8_t)((fixed(0.29900) * r + fixed(0.58700) * g + fixed(0.11400) * b + half) >> 16);
  out[1] = (uint8_t)((-fixed(0.16874) * r - fixed(0.33126) * g + fixed(0.50000) * b + offset + half - 1) >> 16);
  out[2] = (uint8_t)((fixed(0.50000) * r - fixed(0.41869) * g - fixed(0.08131) * b + offset + half - 1) >> 16);
}

static int colours(void)
{
  enum { W = 256, GUARD = 16, TAILS = 80 };
  static JSAMPLE input[W][W * 3], output[3][W][W + GUARD];
  JSAMPROW in_rows[W], out_rows[3][W];
  JSAMPARRAY out_arrays[3];
  struct jpeg_compress_struct cinfo;
  uint8_t expected[3];
  long mismatches = 0, guard = 0;
  int r, g, b, c, width, row;
  Rng rng = {mix(0xc01005ull)};

  memset(&cinfo, 0, sizeof(cinfo));
  cinfo.in_color_space = JCS_EXT_RGB;
  for (g = 0; g < W; g++) {
    in_rows[g] = input[g];
    for (c = 0; c < 3; c++)
      out_rows[c][g] = output[c][g];
  }
  for (c = 0; c < 3; c++)
    out_arrays[c] = out_rows[c];
  cinfo.image_width = W;
  for (r = 0; r < 256; r++) {
    for (g = 0; g < W; g++)
      for (b = 0; b < W; b++) {
        input[g][b * 3] = (JSAMPLE)r;
        input[g][b * 3 + 1] = (JSAMPLE)g;
        input[g][b * 3 + 2] = (JSAMPLE)b;
      }
    jsimd_rgb_ycc_convert(&cinfo, in_rows, out_arrays, 0, W);
    for (g = 0; g < W; g++)
      for (b = 0; b < W; b++) {
        colour_reference(r, g, b, expected);
        for (c = 0; c < 3; c++)
          mismatches += output[c][g][b] != expected[c];
      }
  }
  for (width = 1; width <= TAILS; width++)
    for (row = 0; row < 64; row++) {
      cinfo.image_width = (JDIMENSION)width;
      for (b = 0; b < width * 3; b++)
        input[0][b] = (JSAMPLE)next(&rng);
      for (c = 0; c < 3; c++)
        memset(output[c][0], 0xa5, W + GUARD);
      jsimd_rgb_ycc_convert(&cinfo, in_rows, out_arrays, 0, 1);
      for (b = 0; b < width; b++) {
        colour_reference(input[0][b * 3], input[0][b * 3 + 1], input[0][b * 3 + 2], expected);
        for (c = 0; c < 3; c++)
          mismatches += output[c][0][b] != expected[c];
      }
      for (c = 0; c < 3; c++)
        for (b = width; b < W + GUARD; b++)
          guard += output[c][0][b] != 0xa5;
    }
  printf("colours: 16777216 colours and rows of 1 to %d pixels: %ld samples differ from jccolor.c's arithmetic, %ld bytes written past a row\n", TAILS,
         mismatches, guard);
  return mismatches != 0 || guard != 0;
}

static int reciprocal(unsigned divisor, short *dtbl)
{
  unsigned fq, fr, c;
  int b, r;

  if (divisor == 1)
    return 0;
  b = 32 - __builtin_clz(divisor) - 1;
  r = 16 + b;
  fq = (1u << r) / divisor;
  fr = (1u << r) % divisor;
  c = divisor / 2;
  if (fr == 0) {
    fq >>= 1;
    r--;
  } else if (fr <= divisor / 2u) {
    c++;
  } else {
    fq++;
  }
  dtbl[0] = (short)fq;
  dtbl[64] = (short)c;
  dtbl[128] = (short)(1 << (32 - r));
  dtbl[192] = (short)(r - 16);
  return r > 16;
}

static void reference_quantize(JCOEF *coef, const short *divisors, const short *workspace)
{
  int i;

  for (i = 0; i < 64; i++) {
    short temp = workspace[i];
    const unsigned short recip = (unsigned short)divisors[i], corr = (unsigned short)divisors[i + 64];
    const int shift = divisors[i + 192];
    unsigned product;

    if (temp < 0) {
      temp = (short)-temp;
      product = (unsigned)(temp + corr) * recip;
      product >>= shift + 16;
      temp = (short)product;
      temp = (short)-temp;
    } else {
      product = (unsigned)(temp + corr) * recip;
      product >>= shift + 16;
      temp = (short)product;
    }
    coef[i] = temp;
  }
}

static int transforms(uint32_t count)
{
  static const struct {
    int low, high, reachable;
  } domains[] = {{-128, 127, 1}, {-128, 158, 1}, {-255, 255, 1}, {-1023, 1023, 0}};
  short a[64], b[64], divisors[256];
  JCOEF qa[64], qb[64];
  Rng rng = {mix(0xdc7ull)};
  int d, k, failed_domain = 0;
  uint32_t i;

  for (d = 0; d < (int)(sizeof(domains) / sizeof(domains[0])); d++) {
    const int low = domains[d].low, high = domains[d].high;
    long dct_mismatches = 0, quantize_mismatches = 0, fallbacks = 0;

    for (i = 0; i < count; i++) {
      const int style = (int)(i % 5), uniform = 1 + (int)below(&rng, 255);

      for (k = 0; k < 64; k++) {
        int v;

        switch (style) {
        case 0:
          v = low + (int)below(&rng, (uint32_t)(high - low + 1));
          break;
        case 1:
          v = next(&rng) & 1 ? high : low;
          break;
        case 2:
          v = below(&rng, 8) ? 0 : low + (int)below(&rng, (uint32_t)(high - low + 1));
          break;
        case 3:
          v = k < 32 ? high : low;
          break;
        default:
          v = below(&rng, 8) ? (high > 127 ? 127 + (int)below(&rng, (uint32_t)(high - 126)) : high) : low + (int)below(&rng, (uint32_t)(high - low + 1));
        }
        a[k] = b[k] = (short)v;
      }
      jsimd_fdct_islow(a);
      jpeg_fdct_islow(b);
      for (k = 0; k < 64; k++)
        dct_mismatches += a[k] != b[k];
      for (k = 0; k < 64; k++)
        fallbacks += !reciprocal((unsigned)((i & 1 ? uniform : 1 + (int)below(&rng, 255)) << 3), &divisors[k]);
      jsimd_quantize(qa, divisors, b);
      reference_quantize(qb, divisors, b);
      for (k = 0; k < 64; k++)
        quantize_mismatches += qa[k] != qb[k];
    }
    printf("dct %s, samples in [%d, %d]: %u blocks, %ld coefficients differ after the DCT, %ld after quantisation, %ld divisors the SIMD "
           "quantisation does not take\n",
           domains[d].reachable ? "within the reachable range" : "outside the reachable range", low, high, count, dct_mismatches,
           quantize_mismatches, fallbacks);
    if (domains[d].reachable && (dct_mismatches || quantize_mismatches || fallbacks))
      failed_domain = 1;
  }
  return failed_domain;
}
#endif

static void load_photos(int argc, char **argv, int first)
{
  int k;

  for (k = first; k < argc; k++)
    load_photo(argv[k]);
}

int main(int argc, char **argv)
{
  Rng rng = {mix(0x1cc0000ull)};
  size_t i;

  for (i = 0; i < sizeof(icc); i++)
    icc[i] = (uint8_t)next(&rng);
  make_crc_table();
  if (argc >= 4 && !strcmp(argv[1], "encode")) {
    const uint32_t start = (uint32_t)strtoul(argv[2], NULL, 10), count = (uint32_t)strtoul(argv[3], NULL, 10);
    uint32_t k;

    load_photos(argc, argv, 4);
    for (k = 0; k < count; k++) {
      const Case c = case_of(start + k);

      encode_case(&c);
    }
  } else if (argc >= 3 && !strcmp(argv[1], "list")) {
    FILE *in = fopen(argv[2], "r");
    unsigned long index;

    if (!in) {
      perror(argv[2]);
      return 1;
    }
    load_photos(argc, argv, 3);
    while (fscanf(in, "%lu", &index) == 1) {
      const Case c = case_of((uint32_t)index);

      encode_case(&c);
    }
    fclose(in);
  } else if (argc >= 2 && !strcmp(argv[1], "large")) {
    load_photos(argc, argv, 2);
    encode_large();
  } else if (argc >= 5 && !strcmp(argv[1], "images")) {
    load_photos(argc, argv, 5);
    write_images(argv[2], (uint32_t)strtoul(argv[3], NULL, 10), (uint32_t)strtoul(argv[4], NULL, 10));
    return 0;
  } else if (argc >= 4 && !strcmp(argv[1], "input")) {
    load_photos(argc, argv, 4);
    write_input((uint32_t)strtoul(argv[2], NULL, 10), argv[3]);
    return 0;
  } else if (argc == 4 && !strcmp(argv[1], "ppm")) {
    decode_to_ppm(argv[2], argv[3]);
    return 0;
#if defined(__wasm_simd128__) || defined(SPEED_DIFF_UNITS)
  } else if (argc == 3 && !strcmp(argv[1], "units")) {
    const int colour_failure = colours();

    return transforms((uint32_t)strtoul(argv[2], NULL, 10)) | colour_failure;
#endif
  } else {
    fprintf(stderr, "usage: %s encode START COUNT PHOTO... | list FILE PHOTO... | large PHOTO... | images DIR START COUNT PHOTO... | input INDEX FILE PHOTO... | "
                    "ppm JPEG PPM | units BLOCKS\n",
            argv[0]);
    return 2;
  }
  fprintf(stderr, "%u cases, %u errors, %llu bytes\n", total_cases, total_errors, (unsigned long long)total_bytes);
  return 0;
}
