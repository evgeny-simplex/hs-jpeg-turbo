#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sandbox.h"
#ifndef SANDBOX
#include "guest.h"
#endif
#ifndef _WIN32
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <unistd.h>
#endif
#if defined(__APPLE__) && defined(SANDBOX)
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <sys/mman.h>
#endif

typedef struct {
  uint8_t *pixels, *icc, *exif;
  uint32_t format, image_width, image_height, width, height, channels, icc_size, exif_size, duration;
  uint64_t memory, stack;
  int status;
  char message[SANDBOX_MESSAGE_SIZE];
} Result;

typedef struct {
  uint32_t max_side, width, height;
} Request;

static sandbox_limits limits;
static uint64_t deadline_ms;

static uint64_t setting(const char *name, uint64_t fallback)
{
  const char *value = getenv(name);

  return value && *value ? strtoull(value, NULL, 10) : fallback;
}

#ifndef _WIN32
static int start_thread(pthread_t *thread, void *(*body)(void *), void *argument)
{
  const uint64_t stack_kb = setting("SANDBOX_STACK_KB", 0);
  pthread_attr_t attributes;
  int started;

  if (pthread_attr_init(&attributes))
    return 0;
  started = (!stack_kb || !pthread_attr_setstacksize(&attributes, (size_t)stack_kb << 10)) && !pthread_create(thread, &attributes, body, argument);
  pthread_attr_destroy(&attributes);
  return started;
}
#endif

static void read_limits(void)
{
  limits.memory_limit = setting("SANDBOX_MEMORY_MB", 256) << 20;
  deadline_ms = setting("SANDBOX_DEADLINE_MS", 600000);
}

static const sandbox_limits *call_limits(uint64_t start)
{
  limits.deadline_ns = start + deadline_ms * 1000000u;
  return &limits;
}

static unsigned char *read_file(const char *path, size_t *size)
{
  FILE *in = fopen(path, "rb");
  unsigned char *bytes = NULL;
  long len;

  if (!in || fseek(in, 0, SEEK_END) != 0 || (len = ftell(in)) < 0 || fseek(in, 0, SEEK_SET) != 0 || !(bytes = malloc(len + 1)) ||
      fread(bytes, 1, len, in) != (size_t)len || fclose(in) != 0) {
    perror(path);
    exit(1);
  }
  *size = len;
  return bytes;
}

static const char *base_name(const char *path)
{
  return strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
}

static uint32_t layout_channels(uint32_t layout)
{
  return layout == LAYOUT_Y8 ? 1 : layout == LAYOUT_RGB8 ? 3 : 4;
}

static Request request_of(const char *size)
{
  Request request = {0, 0, 0};

  if (sscanf(size, "%ux%u", &request.width, &request.height) != 2) {
    request.width = request.height = 0;
    request.max_side = (uint32_t)atoi(size);
  }
  return request;
}

static uint8_t *copy_of(const uint8_t *bytes, size_t size)
{
  uint8_t *copy = malloc(size ? size : 1);

  if (copy && size)
    memcpy(copy, bytes, size);
  return copy;
}

static void release(Result *r)
{
  free(r->pixels);
  free(r->icc);
  free(r->exif);
}

static void output_size(uint32_t format, uint32_t width, uint32_t height, const Request *request, uint32_t *w, uint32_t *h)
{
  uint32_t halvings = 0, d;

  if (request->width) {
    *w = width < request->width ? width : request->width;
    *h = height < request->height ? height : request->height;
    return;
  }
  *w = width;
  *h = height;
  while ((*w > request->max_side || *h > request->max_side) && *w > 1 && *h > 1) {
    *w = (*w + 1) / 2;
    *h = (*h + 1) / 2;
    halvings++;
  }
  if (format == FORMAT_JPEG) {
    d = 1u << (halvings < 3 ? halvings : 3);
    *w = (width + d - 1) / d;
    *h = (height + d - 1) / d;
  }
}

#ifdef SANDBOX
static sandbox *open_and_decode(const uint8_t *data, size_t size, const Request *request, const sandbox_limits *session_limits, Result *r)
{
  sandbox *session = NULL;
  sandbox_header header;
  sandbox_image image;
  uint32_t w, h;

  memset(r, 0, sizeof(*r));
  r->status = sandbox_open(data, size, session_limits, &session, &header);
  if (r->status == 0) {
    r->format = header.format;
    r->image_width = header.width;
    r->image_height = header.height;
    output_size(header.format, header.width, header.height, request, &w, &h);
    r->status = sandbox_decode(session, w, h, &image);
    if (r->status == 0) {
      r->width = w;
      r->height = h;
      r->channels = layout_channels(image.layout);
      r->icc_size = image.icc_size;
      r->exif_size = image.exif_size;
      if (!(r->pixels = copy_of(image.pixels, (size_t)w * h * r->channels)) || !(r->icc = copy_of(image.icc, image.icc_size)) ||
          !(r->exif = copy_of(image.exif, image.exif_size)))
        r->status = SANDBOX_OUT_OF_MEMORY;
    }
  }
  if (session) {
    if (r->status != 0)
      strncpy(r->message, sandbox_message(session), SANDBOX_MESSAGE_SIZE - 1);
    r->memory = sandbox_memory_bytes(session);
    r->stack = sandbox_stack_bytes(session);
  }
  return session;
}

static void decode(const uint8_t *data, size_t size, const Request *request, Result *r)
{
  sandbox_close(open_and_decode(data, size, request, call_limits(sandbox_now_ns()), r));
}
#else
static const uint8_t *native_input;

const char *guest_message(const char *text)
{
  static char message[SANDBOX_MESSAGE_SIZE];

  strncpy(message, text, sizeof(message) - 1);
  return message;
}

void input_read(uint64_t offset, uint8_t *bytes, uint32_t size)
{
  memcpy(bytes, native_input + offset, size);
}

static uint32_t image_format(const uint8_t *data, size_t size)
{
  if (size >= 2 && !memcmp(data, "\xFF\xD8", 2))
    return FORMAT_JPEG;
  if (size >= 8 && !memcmp(data, "\x89PNG\r\n\x1a\n", 8))
    return FORMAT_PNG;
  if (size >= 12 && !memcmp(data, "RIFF", 4) && !memcmp(data + 8, "WEBP", 4))
    return FORMAT_WEBP;
  if (size >= 6 && (!memcmp(data, "GIF87a", 6) || !memcmp(data, "GIF89a", 6)))
    return FORMAT_GIF;
  if (size >= 2 && !memcmp(data, "BM", 2))
    return FORMAT_BMP;
  if (size >= 4 && (!memcmp(data, "II*\0", 4) || !memcmp(data, "MM\0*", 4)))
    return FORMAT_TIFF;
  return 0;
}

static const char *native_header(uint32_t format, const uint8_t *data, size_t size, uint32_t *width, uint32_t *height, uint32_t *frames,
                                 DecodeMemory *memory)
{
  const char *error;
  uint32_t loops;

  *frames = 1;
  native_input = data;
  switch (format) {
  case FORMAT_JPEG:
    return jpeg_header(size, width, height, memory);
  case FORMAT_PNG:
    return png_header(size, width, height, memory);
  case FORMAT_WEBP:
    return webp_header(data, size, width, height, frames, &loops, memory);
  case FORMAT_GIF:
    error = gif_header(data, size, width, height, frames, &loops);
    break;
  case FORMAT_BMP:
    error = bmp_header(data, size, width, height);
    break;
  case FORMAT_TIFF:
    return tiff_header(size, width, height, memory);
  default:
    return "unsupported image format";
  }
  memory->held = (uint64_t)*width * *height * 4;
  memory->layout = LAYOUT_RGBA8;
  return error;
}

static const char *native_decode(uint32_t format, const uint8_t *data, size_t size, uint32_t width, uint32_t height, int four_channels, Image *image)
{
  native_input = data;
  switch (format) {
  case FORMAT_JPEG:
    return jpeg_decode(size, width, height, (uint32_t)(limits.memory_limit >> 20), four_channels, image);
  case FORMAT_PNG:
    return png_decode(size, width, height, four_channels, image);
  case FORMAT_GIF:
    return gif_decode(data, size, width, height, four_channels, image);
  case FORMAT_BMP:
    return bmp_decode(data, size, width, height, four_channels, image);
  case FORMAT_TIFF:
    return tiff_decode(size, width, height, four_channels, image);
  default:
    return webp_decode(data, size, width, height, four_channels, image);
  }
}

static void decode(const uint8_t *data, size_t size, const Request *request, Result *r)
{
  Image image = {0};
  DecodeMemory memory;
  const char *error;
  uint32_t w, h, frames;

  memset(r, 0, sizeof(*r));
  r->format = image_format(data, size);
  error = native_header(r->format, data, size, &r->image_width, &r->image_height, &frames, &memory);
  if (!error) {
    output_size(r->format, r->image_width, r->image_height, request, &w, &h);
    error = native_decode(r->format, data, size, w, h, 0, &image);
    r->width = w;
    r->height = h;
  }
  if (error) {
    r->status = SANDBOX_DECODER;
    strncpy(r->message, error, SANDBOX_MESSAGE_SIZE - 1);
    free(image.pixels);
    return;
  }
  r->pixels = image.pixels;
  r->channels = layout_channels(image.layout);
  r->icc_size = (uint32_t)image.icc_size;
  r->exif_size = (uint32_t)image.exif_size;
  if (!(r->icc = copy_of(image.icc, image.icc_size)) || !(r->exif = copy_of(image.exif, image.exif_size)))
    r->status = SANDBOX_OUT_OF_MEMORY;
}
#endif

static int compare_doubles(const void *a, const void *b)
{
  const double x = *(const double *)a, y = *(const double *)b;

  return (x > y) - (x < y);
}

static int write_result(FILE *out, const Result *r)
{
  const size_t samples = (size_t)r->width * r->height * r->channels;

  if (r->status)
    return fprintf(out, "%d 0 0 0 0 0 0 0 0\n%s", r->status, r->message) >= 0;
  return fprintf(out, "0 %u %u %u %u %u %u %u %u\n", r->image_width, r->image_height, r->width, r->height, r->channels, r->icc_size, r->exif_size,
                 r->duration) >= 0 &&
         fwrite(r->pixels, 1, samples, out) == samples && fwrite(r->icc, 1, r->icc_size, out) == r->icc_size &&
         fwrite(r->exif, 1, r->exif_size, out) == r->exif_size;
}

typedef void (*Visit)(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request);

static void check_file(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request)
{
  char output[4300];
  Result r;
  FILE *out;

  decode(data, size, request, &r);
  snprintf(output, sizeof(output), "%s/%s.out", dir, name);
  if (!(out = fopen(output, "wb")) || !write_result(out, &r) || fclose(out) != 0) {
    perror(output);
    exit(1);
  }
  release(&r);
}

static void time_files(int repeat, const Request *request, int count, char **paths)
{
  double *times = malloc(sizeof(double) * repeat);
  size_t size;
  unsigned char *data;
  uint64_t start;
  Result r;
  int i, k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    for (i = 0; i < repeat; i++) {
      start = sandbox_now_ns();
      decode(data, size, request, &r);
      times[i] = (double)(sandbox_now_ns() - start);
      release(&r);
      if (r.status != 0) {
        fprintf(stderr, "%s: status %d %s\n", paths[k], r.status, r.message);
        exit(1);
      }
    }
    qsort(times, repeat, sizeof(double), compare_doubles);
    printf("%s\t%u\t%u\t%u\t%u\t%u\t%zu\t%.0f\t%.0f\t%llu\n", base_name(paths[k]), r.image_width, r.image_height, r.width, r.height, r.channels, size,
           times[0], times[repeat / 2], (unsigned long long)r.memory);
    free(data);
  }
  free(times);
}

static void count_file(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request)
{
  Result r;
  uint64_t start = sandbox_now_ns();

  (void)dir;
  decode(data, size, request, &r);
  printf("%s\t%u\t%u\t%zu\t%llu\t%llu\t%d\t%llu\t%s\n", name, r.format, request->max_side, size, (unsigned long long)r.image_width * r.image_height,
         (unsigned long long)r.width * r.height, r.status, (unsigned long long)(sandbox_now_ns() - start), r.message);
  release(&r);
}

static void each_file(Visit visit, const char *dir, const Request *request, int changed, int count, char **paths)
{
  char name[4200];
  size_t size, k;
  unsigned char *data, *copy;
  int i;

  for (i = 0; i < count; i++) {
    data = read_file(paths[i], &size);
    if (!changed) {
      visit(dir, base_name(paths[i]), data, size, request);
    } else {
      copy = malloc(size ? size : 1);
      for (k = 0; k < 32; k++) {
        snprintf(name, sizeof(name), "%s#truncated%zu", base_name(paths[i]), k);
        visit(dir, name, k ? data : NULL, size * k / 32, request);
        memcpy(copy, data, size);
        copy[(size - 1) * k / 31] ^= (unsigned char)(1u << (k % 8));
        snprintf(name, sizeof(name), "%s#changed%zu", base_name(paths[i]), k);
        visit(dir, name, copy, size, request);
      }
      free(copy);
    }
    free(data);
  }
}

typedef struct {
#ifdef SANDBOX
  sandbox *session;
#endif
  uint32_t frames;
  Result r;
} Animated;

static int frame_result(Result *r, const uint8_t *icc, size_t icc_size, const uint8_t *exif, size_t exif_size)
{
  r->channels = 4;
  r->icc_size = (uint32_t)icc_size;
  r->exif_size = (uint32_t)exif_size;
  if (!(r->pixels = malloc((size_t)r->width * r->height * 4)) || !(r->icc = copy_of(icc, icc_size)) || !(r->exif = copy_of(exif, exif_size)))
    return SANDBOX_OUT_OF_MEMORY;
  return 0;
}

#ifdef SANDBOX
static uint64_t call_deadline(void)
{
  return sandbox_now_ns() + deadline_ms * 1000000u;
}

static void session_status(Animated *a)
{
  if (a->r.status != 0 && a->session)
    strncpy(a->r.message, sandbox_message(a->session), SANDBOX_MESSAGE_SIZE - 1);
}

static void open_frames(const uint8_t *data, size_t size, const Request *request, Animated *a)
{
  Result *r = &a->r;
  sandbox_header header;
  sandbox_frames info;

  memset(a, 0, sizeof(*a));
  r->status = sandbox_open(data, size, call_limits(sandbox_now_ns()), &a->session, &header);
  if (r->status == 0) {
    a->frames = header.frames;
    r->format = header.format;
    r->image_width = header.width;
    r->image_height = header.height;
    output_size(header.format, header.width, header.height, request, &r->width, &r->height);
    r->status = sandbox_start(a->session, r->width, r->height, header.frames > 1 ? PLAYBACK_ANIMATION : PLAYBACK_STILL, call_deadline(), &info);
    if (r->status == 0)
      r->status = frame_result(r, info.icc, info.icc_size, info.exif, info.exif_size);
  }
  session_status(a);
}

static void read_frame(Animated *a)
{
  a->r.status = sandbox_next(a->session, call_deadline(), PIXELS_RGBA, a->r.pixels, (size_t)a->r.width * 4, &a->r.duration);
  session_status(a);
}

static void close_frames(Animated *a)
{
  if (a->session)
    a->r.stack = sandbox_stack_bytes(a->session);
  sandbox_close(a->session);
  release(&a->r);
}
#else
static void native_status(Animated *a, const char *error)
{
  if (error) {
    a->r.status = SANDBOX_DECODER;
    strncpy(a->r.message, error, SANDBOX_MESSAGE_SIZE - 1);
  }
}

static void open_frames(const uint8_t *data, size_t size, const Request *request, Animated *a)
{
  Result *r = &a->r;
  Image image = {0};
  DecodeMemory memory;
  const char *error;

  memset(a, 0, sizeof(*a));
  r->format = image_format(data, size);
  error = native_header(r->format, data, size, &r->image_width, &r->image_height, &a->frames, &memory);
  if (!error) {
    output_size(r->format, r->image_width, r->image_height, request, &r->width, &r->height);
    if (a->frames > 1)
      error = frames_animate(data, size, r->format, r->width, r->height, a->frames, &image);
    else if (!(error = native_decode(r->format, data, size, r->width, r->height, 1, &image)))
      frames_still(&image, r->width, r->height);
  }
  if (!error)
    r->status = frame_result(r, image.icc, image.icc_size, image.exif, image.exif_size);
  free(image.pixels);
  native_status(a, error);
}

static void read_frame(Animated *a)
{
  const uint8_t *frame;
  const char *error = frames_next(0, &frame, &a->r.duration);

  if (!error)
    memcpy(a->r.pixels, frame, (size_t)a->r.width * a->r.height * 4);
  native_status(a, error);
}

static void close_frames(Animated *a)
{
  frames_close();
  release(&a->r);
}
#endif

static void check_frames(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request)
{
  const char *dot = strrchr(name, '.');
  char output[4300];
  uint32_t frame;
  Animated a;
  FILE *out;

  open_frames(data, size, request, &a);
  for (frame = 0; frame == 0 || (a.r.status == 0 && frame < a.frames); frame++) {
    if (a.r.status == 0)
      read_frame(&a);
    snprintf(output, sizeof(output), "%s/%.*s-frame%u%s.out", dir, dot ? (int)(dot - name) : (int)strlen(name), name, frame, dot ? dot : "");
    if (!(out = fopen(output, "wb")) || !write_result(out, &a.r) || fclose(out) != 0) {
      perror(output);
      exit(1);
    }
  }
  close_frames(&a);
}

static void time_frames(int repeat, const Request *request, int count, char **paths)
{
  double *totals = malloc(sizeof(double) * repeat), *slowest = malloc(sizeof(double) * repeat);
  size_t size;
  unsigned char *data;
  uint64_t start, frame_start;
  uint32_t frame;
  Animated a;
  int i, k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    for (i = 0; i < repeat; i++) {
      start = sandbox_now_ns();
      slowest[i] = 0;
      open_frames(data, size, request, &a);
      for (frame = 0; a.r.status == 0 && frame < a.frames; frame++) {
        frame_start = sandbox_now_ns();
        read_frame(&a);
        __asm__ volatile("" : : "r"(a.r.pixels) : "memory");
        if ((double)(sandbox_now_ns() - frame_start) > slowest[i])
          slowest[i] = (double)(sandbox_now_ns() - frame_start);
      }
      totals[i] = (double)(sandbox_now_ns() - start);
      close_frames(&a);
    }
    qsort(totals, repeat, sizeof(double), compare_doubles);
    qsort(slowest, repeat, sizeof(double), compare_doubles);
    printf("%s\t%u\t%u\t%u\t%u\t%u\t%u\t%zu\t%.0f\t%.0f\t%d\t%s\n", base_name(paths[k]), a.r.format, a.r.image_width, a.r.image_height, a.frames, a.r.width,
           a.r.height, size, totals[repeat / 2], slowest[repeat / 2], a.r.status, a.r.message);
    free(data);
  }
  free(slowest);
  free(totals);
}

typedef struct {
  uint32_t max_side, options, request, max_size;
} Preparation;

static void prepared_result(Result *r, const uint8_t *bytes, size_t size)
{
  r->width = (uint32_t)size;
  r->height = 1;
  r->channels = 1;
  if (!(r->pixels = copy_of(bytes, size)))
    r->status = SANDBOX_OUT_OF_MEMORY;
}

#ifdef SANDBOX
static void prepare_file(const uint8_t *data, size_t size, const Preparation *p, Result *r)
{
  const sandbox_prepare_request request = {p->request, p->max_size};
  sandbox *session = NULL;
  sandbox_header header;
  sandbox_prepared prepared;

  memset(r, 0, sizeof(*r));
  r->status = sandbox_open(data, size, call_limits(sandbox_now_ns()), &session, &header);
  if (r->status == 0) {
    r->format = header.format;
    r->image_width = header.width;
    r->image_height = header.height;
    r->status = sandbox_prepare(session, p->max_side, p->options, 1, &request, call_deadline(), &prepared);
    if (r->status == 0 && !prepared.bytes) {
      r->status = SANDBOX_DECODER;
      strncpy(r->message, prepared.message, SANDBOX_MESSAGE_SIZE - 1);
    } else if (r->status == 0) {
      prepared_result(r, prepared.bytes, prepared.size);
    }
  }
  if (session) {
    if (r->status != 0 && !r->message[0])
      strncpy(r->message, sandbox_message(session), SANDBOX_MESSAGE_SIZE - 1);
    r->memory = sandbox_memory_bytes(session);
    r->stack = sandbox_stack_bytes(session);
  }
  sandbox_close(session);
}
#else
static void prepare_file(const uint8_t *data, size_t size, const Preparation *p, Result *r)
{
  Image image = {0};
  PreparedImage prepared = {0};
  DecodeMemory memory = {0};
  const char *error, *output_error = NULL;
  uint32_t frames, decode_width, decode_height, display_width, display_height;

  memset(r, 0, sizeof(*r));
  r->format = image_format(data, size);
  if (!(error = native_header(r->format, data, size, &r->image_width, &r->image_height, &frames, &memory)) &&
      !(error = prepare_size(r->format, r->image_width, r->image_height, &memory, p->max_side, (p->options & PREPARE_FITTED) != 0,
                             (uint32_t)(limits.memory_limit >> 20), &decode_width, &decode_height, &display_width, &display_height)) &&
      !(error = native_decode(r->format, data, size, decode_width, decode_height, 0, &image)))
    error = prepare_image(&image, decode_width, decode_height, display_width, display_height, (p->options & PREPARE_SQUARE) != 0,
                          (p->options & PREPARE_FITTED) != 0, 1, &p->request, &p->max_size, &prepared, &output_error);
  if (!error)
    error = output_error;
  if (error) {
    r->status = SANDBOX_DECODER;
    strncpy(r->message, error, SANDBOX_MESSAGE_SIZE - 1);
  } else {
    prepared_result(r, prepared.bytes, prepared.size);
  }
  free(prepared.bytes);
  free(image.pixels);
}
#endif

static void time_preparations(int repeat, const Preparation *p, int count, char **paths)
{
  double *times = malloc(sizeof(double) * repeat);
  size_t size;
  unsigned char *data;
  uint64_t start;
  Result r;
  int i, k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    for (i = 0; i < repeat; i++) {
      start = sandbox_now_ns();
      prepare_file(data, size, p, &r);
      times[i] = (double)(sandbox_now_ns() - start);
      release(&r);
    }
    qsort(times, repeat, sizeof(double), compare_doubles);
    printf("%s\t%u\t%u\t%u\t%u\t%u\t%u\t%zu\t%.0f\t%.0f\t%llu\t%u\t%d\t%s\n", base_name(paths[k]), p->max_side, p->options, p->max_size, r.format,
           r.image_width, r.image_height, size, times[0], times[repeat / 2], (unsigned long long)r.memory, r.width, r.status, r.message);
    free(data);
  }
  free(times);
}

static void check_preparations(const char *dir, const Preparation *p, int count, char **paths)
{
  char output[4300];
  size_t size;
  unsigned char *data;
  Result r;
  FILE *out;
  int k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    prepare_file(data, size, p, &r);
    snprintf(output, sizeof(output), "%s/%s#prepare-%u-%u-%u-%u.out", dir, base_name(paths[k]), p->max_side, p->options, p->request, p->max_size);
    if (!(out = fopen(output, "wb")) || !write_result(out, &r) || fclose(out) != 0) {
      perror(output);
      exit(1);
    }
    release(&r);
    free(data);
  }
}

#ifdef SANDBOX
static void count_frames(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request)
{
  uint64_t start = sandbox_now_ns();
  uint32_t frame;
  Animated a;

  (void)dir;
  open_frames(data, size, request, &a);
  printf("%s#start\t%u\t%u\t%zu\t%llu\t%llu\t%d\t%llu\t%s\n", name, a.r.format, request->max_side, size, (unsigned long long)a.r.image_width * a.r.image_height,
         (unsigned long long)a.r.width * a.r.height, a.r.status, (unsigned long long)(sandbox_now_ns() - start), a.r.message);
  for (frame = 0; a.r.status == 0 && frame < a.frames; frame++) {
    start = sandbox_now_ns();
    read_frame(&a);
    printf("%s#frame%u\t%u\t%u\t%zu\t%llu\t%llu\t%d\t%llu\t%s\n", name, frame, a.r.format, request->max_side, size,
           (unsigned long long)a.r.image_width * a.r.image_height, (unsigned long long)a.r.width * a.r.height, a.r.status,
           (unsigned long long)(sandbox_now_ns() - start), a.r.message);
  }
  close_frames(&a);
}

static const Request display_size = {4320, 0, 0}, full_size = {16384, 0, 0};

static int report_stops(const char *what, int repeat, double *elapsed, double *late, int *statuses, int expected)
{
  int i, unexpected = 0;

  for (i = 0; i < repeat; i++)
    unexpected += statuses[i] != expected;
  qsort(elapsed, repeat, sizeof(double), compare_doubles);
  qsort(late, repeat, sizeof(double), compare_doubles);
  printf("%s\tstatus %d\t%d of %d with another status\telapsed ms median %.3f max %.3f\tafter the deadline ms median %.3f max %.3f\n", what,
         statuses[repeat - 1], unexpected, repeat, elapsed[repeat / 2] / 1e6, elapsed[repeat - 1] / 1e6, late[repeat / 2] / 1e6, late[repeat - 1] / 1e6);
  return unexpected;
}

static int stop(const char *what, int repeat, const char *path)
{
  double *elapsed = malloc(sizeof(double) * repeat), *late = malloc(sizeof(double) * repeat);
  int *statuses = malloc(sizeof(int) * repeat);
  char message[SANDBOX_MESSAGE_SIZE];
  unsigned char *data = NULL;
  size_t size = 0;
  uint64_t start, end;
  Result r;
  int i, unexpected;

  if (path)
    data = read_file(path, &size);
  for (i = 0; i < repeat; i++) {
    start = sandbox_now_ns();
    if (path) {
      decode(data, size, &display_size, &r);
      release(&r);
      statuses[i] = r.status;
    } else {
      statuses[i] = sandbox_spin(call_limits(start), message);
    }
    end = sandbox_now_ns();
    elapsed[i] = (double)(end - start);
    late[i] = (double)end - (double)(start + deadline_ms * 1000000u);
  }
  unexpected = report_stops(what, repeat, elapsed, late, statuses, SANDBOX_DEADLINE);
  free(data);
  free(statuses);
  free(late);
  free(elapsed);
  return unexpected;
}

static int tree(uint32_t depth, const char *expected)
{
  char message[SANDBOX_MESSAGE_SIZE];
  uint64_t start = sandbox_now_ns();
  uint32_t value = 0;
  int status = sandbox_tree(call_limits(start), depth, &value, message);

  printf("tree of depth %u\tstatus %d\t%s\telapsed ms %.3f\n", depth, status, message, (sandbox_now_ns() - start) / 1e6);
  return strcmp(message, expected) != 0;
}

static int limit(void)
{
  sandbox_limits large = *call_limits(sandbox_now_ns());
  char message[SANDBOX_MESSAGE_SIZE];
  uint32_t value = 0;
  int status;

  large.memory_limit = (uint64_t)PTRDIFF_MAX + 1;
  status = sandbox_load(&large, 0, &value, message);
  printf("memory limit of %llu bytes, above PTRDIFF_MAX\tstatus %d\n", (unsigned long long)large.memory_limit, status);
  return status != SANDBOX_INVALID_ARGUMENT;
}

static void stack_file(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request)
{
  Result r;

  (void)dir;
  decode(data, size, request, &r);
  printf("%s\tdecode %u\t%d\t%llu\n", name, request->max_side, r.status, (unsigned long long)r.stack);
  release(&r);
}

static void stack_frames(const char *dir, const char *name, const unsigned char *data, size_t size, const Request *request)
{
  uint32_t frame;
  Animated a;

  (void)dir;
  open_frames(data, size, request, &a);
  for (frame = 0; a.r.status == 0 && frame < a.frames; frame++)
    read_frame(&a);
  close_frames(&a);
  printf("%s\tframes %u\t%d\t%llu\n", name, request->max_side, a.r.status, (unsigned long long)a.r.stack);
}

static void stack_preparations(const Preparation *p, int count, char **paths)
{
  size_t size;
  unsigned char *data;
  Result r;
  int k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    prepare_file(data, size, p, &r);
    printf("%s\tprepare %u %u %u %u\t%d\t%llu\n", base_name(paths[k]), p->max_side, p->options, p->request, p->max_size, r.status, (unsigned long long)r.stack);
    release(&r);
    free(data);
  }
}

#ifdef __APPLE__
typedef struct {
  dispatch_semaphore_t done;
  int status;
  char message[SANDBOX_MESSAGE_SIZE];
} Queued;

static void spin_queued(void *argument)
{
  Queued *queued = argument;

  queued->status = sandbox_spin(call_limits(sandbox_now_ns()), queued->message);
  dispatch_semaphore_signal(queued->done);
}

static int spin_queue(void)
{
  static Queued queued;

  queued.done = dispatch_semaphore_create(0);
  dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), &queued, spin_queued);
  if (dispatch_semaphore_wait(queued.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deadline_ms + 5000) * 1000000)) != 0) {
    printf("spin on a dispatch queue\tnot stopped 5 s after the deadline of %llu ms\n", (unsigned long long)deadline_ms);
    return 1;
  }
  printf("spin on a dispatch queue\tstatus %d %s\n", queued.status, queued.message);
  return queued.status != SANDBOX_DEADLINE;
}

static int confine(vm_address_t end)
{
  task_vm_info_data_t info;
  vm_region_basic_info_data_64_t region_info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  vm_address_t address = end, region;
  vm_size_t size;
  mach_port_t object;

  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
    return 0;
  while (address < info.max_address) {
    region = address;
    count = VM_REGION_BASIC_INFO_COUNT_64;
    if (vm_region_64(mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&region_info, &count, &object) != KERN_SUCCESS) {
      region = info.max_address;
      size = 0;
    }
    if (region > address && mmap((void *)address, region - address, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != (void *)address)
      return 0;
    address = region + size;
  }
  return 1;
}

static int confined(uint64_t gib, int needed, const char *path)
{
  sandbox *sessions[64];
  size_t size;
  unsigned char *data = read_file(path, &size);
  Result r;
  int opened = 0, i;

  if (!confine((vm_address_t)gib << 30)) {
    printf("sessions in an address space that ends at %llu GiB\tthe address space beyond it not reserved\n", (unsigned long long)gib);
    return 1;
  }
  memset(&r, 0, sizeof(r));
  while (opened < 64) {
    sessions[opened] = open_and_decode(data, size, &display_size, call_limits(sandbox_now_ns()), &r);
    release(&r);
    if (r.status != 0) {
      sandbox_close(sessions[opened]);
      break;
    }
    opened++;
  }
  printf("sessions open at once in an address space that ends at %llu GiB, %u-bit pointers\t%d of at most 64, %d needed\tlast status %d %s\n", (unsigned long long)gib,
         (unsigned)(sizeof(void *) * 8), opened, needed, r.status, r.message);
  for (i = 0; i < opened; i++)
    sandbox_close(sessions[i]);
  free(data);
  return opened < needed;
}
#endif

#ifdef __linux__
static uint64_t data_bytes(void)
{
  FILE *status = fopen("/proc/self/status", "r");
  char line[256];
  unsigned long long kib = 0;

  while (status && fgets(line, sizeof(line), status))
    if (sscanf(line, "VmData: %llu kB", &kib) == 1)
      break;
  if (status)
    fclose(status);
  return (uint64_t)kib << 10;
}

static int memory(const char *failure, const char *path)
{
  sandbox_limits session_limits = *call_limits(sandbox_now_ns());
  struct rlimit initial, limited;
  size_t size;
  unsigned char *data = read_file(path, &size);
  Result full, r;
  sandbox *session = open_and_decode(data, size, &full_size, &limits, &full);
  int expected = SANDBOX_OUT_OF_MEMORY, failed;

  getrlimit(RLIMIT_DATA, &initial);
  limited = initial;
  if (!strcmp(failure, "limit")) {
    session_limits.memory_limit = full.memory / 2;
    expected = SANDBOX_MEMORY_LIMIT;
  } else if (!strcmp(failure, "growth")) {
    limited.rlim_cur = data_bytes() + full.memory / 2;
  }
  setrlimit(RLIMIT_DATA, &limited);
  sandbox_close(open_and_decode(data, size, &full_size, &session_limits, &r));
  setrlimit(RLIMIT_DATA, &initial);
  failed = full.status != 0 || r.status != expected || r.memory == full.memory;
  printf("memory %s\t%s\tstatus %d %s\tlinear memory %llu of %llu bytes\n", failure, base_name(path), r.status, r.message, (unsigned long long)r.memory,
         (unsigned long long)full.memory);
  release(&r);
  release(&full);
  sandbox_close(session);
  free(data);
  return failed;
}
#endif

#ifndef _WIN32
typedef struct {
  const uint8_t *data;
  size_t size;
  Result result;
} Job;

static pthread_mutex_t jobs_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t jobs_decoded = PTHREAD_COND_INITIALIZER;
static int jobs_left;

static void wait_for_jobs(int finished)
{
  pthread_mutex_lock(&jobs_lock);
  jobs_left -= finished;
  if (jobs_left == 0)
    pthread_cond_broadcast(&jobs_decoded);
  while (jobs_left > 0)
    pthread_cond_wait(&jobs_decoded, &jobs_lock);
  pthread_mutex_unlock(&jobs_lock);
}

static void *decode_job(void *argument)
{
  Job *job = argument;
  sandbox *session = open_and_decode(job->data, job->size, &display_size, &limits, &job->result);

  wait_for_jobs(1);
  release(&job->result);
  sandbox_close(session);
  return NULL;
}

static int concurrent(int threads, const char *path)
{
  Job *jobs = calloc(threads, sizeof(*jobs));
  pthread_t *ids = calloc(threads, sizeof(*ids));
  pthread_attr_t attributes;
  size_t size;
  unsigned char *data = read_file(path, &size);
  int i, started, decoded = 0, out_of_memory = 0;
  const char *other = "";

  if (threads < 1 || !jobs || !ids || pthread_attr_init(&attributes) || pthread_attr_setstacksize(&attributes, 1u << 20))
    return 1;
  call_limits(sandbox_now_ns());
  jobs_left = threads;
  for (started = 0; started < threads; started++) {
    jobs[started].data = data;
    jobs[started].size = size;
    if (pthread_create(&ids[started], &attributes, decode_job, &jobs[started]))
      break;
  }
  wait_for_jobs(threads - started);
  for (i = 0; i < started; i++) {
    pthread_join(ids[i], NULL);
    if (jobs[i].result.status == 0)
      decoded++;
    else if (jobs[i].result.status == SANDBOX_OUT_OF_MEMORY)
      out_of_memory++;
    else
      other = jobs[i].result.message;
  }
  printf("%s\t%d decodes at once, %llu MiB each, %u-bit pointers\t%d started\t%d decoded\t%d out of memory\t%d other %s\n", base_name(path), threads,
         (unsigned long long)(limits.memory_limit >> 20), (unsigned)(sizeof(void *) * 8), started, decoded, out_of_memory, started - decoded - out_of_memory,
         other);
  free(data);
  free(ids);
  free(jobs);
  return 0;
}

static double peak_resident_mib(void)
{
  struct rusage usage;

  getrusage(RUSAGE_SELF, &usage);
#ifdef __APPLE__
  return usage.ru_maxrss / 1048576.0;
#else
  return usage.ru_maxrss / 1024.0;
#endif
}

static int grow(void)
{
  char message[SANDBOX_MESSAGE_SIZE];
  const double before = peak_resident_mib();
  const uint64_t start = sandbox_now_ns();
  uint32_t pages = 0;
  const int status = sandbox_grow(call_limits(start), 0, &pages, message);

  printf("linear memory of at most %llu MiB grown page by page\tstatus %d %s\t%u pages, %.1f MiB, grown\telapsed ms %.3f\tpeak resident MiB %.1f before, %.1f after\n",
         (unsigned long long)(limits.memory_limit >> 20), status, message, pages, pages / 16.0, (sandbox_now_ns() - start) / 1e6, before,
         peak_resident_mib());
  return status != 0;
}

static sandbox_limits running_limits;

static void *run_until_exit(void *argument)
{
  char message[SANDBOX_MESSAGE_SIZE];

  (void)argument;
  sandbox_spin(&running_limits, message);
  return NULL;
}

static int exit_with(const char *calls, const char *path)
{
  const int running = !strcmp(calls, "running");
  size_t size;
  unsigned char *data = read_file(path, &size);
  pthread_t thread;
  Result r;

  decode(data, size, &display_size, &r);
  release(&r);
  free(data);
  if (r.status != 0)
    return 1;
  if (running) {
    running_limits = *call_limits(sandbox_now_ns());
    running_limits.deadline_ns = sandbox_now_ns() + 60000000000u;
    if (!start_thread(&thread, run_until_exit, NULL))
      return 1;
    usleep(200000);
  }
  printf("exit by exit() %s, the calls on threads with a stack of %llu KiB\n", running ? "with a call running in the module" : "after the calls returned",
         (unsigned long long)setting("SANDBOX_STACK_KB", 0));
  exit(0);
}

#ifdef __APPLE__
#define DEADLINE_SIGNAL SIGUSR1
#else
#define DEADLINE_SIGNAL (SIGRTMAX - 4)
#endif

typedef struct {
  const uint8_t *data;
  size_t size;
  uint64_t decode_ns;
  int calls, stopped, decoded, other;
} Racer;

static atomic_int foreign_calls;
static volatile int racing;

static void foreign_signal(int signal)
{
  (void)signal;
  foreign_calls++;
}

static void *race(void *argument)
{
  Racer *racer = argument;
  char message[SANDBOX_MESSAGE_SIZE];
  Result r;
  uint64_t start, ms;
  int status, i;

  for (i = 0; racing; i++) {
    sandbox_limits near = limits;

    start = sandbox_now_ns();
    if (i % 2) {
      ms = 1 + (uint64_t)(i % 5);
      near.deadline_ns = start + ms * 1000000u;
      status = sandbox_spin(&near, message);
    } else {
      near.deadline_ns = start + racer->decode_ns / 2 + racer->decode_ns * (uint64_t)(i % 11) / 10;
      sandbox_close(open_and_decode(racer->data, racer->size, &display_size, &near, &r));
      release(&r);
      status = r.status;
    }
    racer->calls++;
    if (status == SANDBOX_DEADLINE)
      racer->stopped++;
    else if (status == 0)
      racer->decoded++;
    else
      racer->other++;
  }
  return NULL;
}

static int signals(int threads, int milliseconds, int foreign, const char *path)
{
  Racer *racers = calloc(threads, sizeof(*racers));
  pthread_t *ids = calloc(threads, sizeof(*ids));
  struct sigaction action;
  size_t size;
  unsigned char *data = read_file(path, &size);
  uint64_t start, decode_ns, end;
  Result r;
  int i, sent = 0, calls = 0, stopped = 0, decoded = 0, other = 0, failed;

  memset(&action, 0, sizeof(action));
  action.sa_handler = foreign_signal;
  sigemptyset(&action.sa_mask);
  if (!racers || !ids || sigaction(DEADLINE_SIGNAL, &action, NULL) != 0)
    return 1;
  start = sandbox_now_ns();
  sandbox_close(open_and_decode(data, size, &display_size, call_limits(start), &r));
  decode_ns = sandbox_now_ns() - start;
  release(&r);
  if (r.status != 0)
    return 1;
  racing = 1;
  for (i = 0; i < threads; i++) {
    racers[i] = (Racer){data, size, decode_ns, 0, 0, 0, 0};
    if (!start_thread(&ids[i], race, &racers[i]))
      return 1;
  }
  end = sandbox_now_ns() + (uint64_t)milliseconds * 1000000u;
  while (sandbox_now_ns() < end) {
    if (foreign) {
      kill(getpid(), DEADLINE_SIGNAL);
      sent++;
    }
    usleep(2000);
  }
  racing = 0;
  for (i = 0; i < threads; i++) {
    pthread_join(ids[i], NULL);
    calls += racers[i].calls;
    stopped += racers[i].stopped;
    decoded += racers[i].decoded;
    other += racers[i].other;
  }
  usleep(100000);
#ifdef __APPLE__
  failed = foreign ? foreign_calls == 0 || foreign_calls > sent : foreign_calls != 0;
#else
  failed = foreign_calls != sent;
#endif
  failed = failed || other != 0 || stopped == 0 || decoded == 0;
  printf("deadline signals beside a handler of signal %d of the process\t%d threads, %d calls, %d stopped, %d decoded, %d otherwise\t%d signals sent to the process, "
         "%d received by its handler\n",
         DEADLINE_SIGNAL, threads, calls, stopped, decoded, other, sent, (int)foreign_calls);
  free(data);
  free(ids);
  free(racers);
  return failed;
}

static int replaced(const char *path)
{
  size_t size;
  unsigned char *data = read_file(path, &size);
  struct sigaction ours, other;
  Result first, foreign, fallback, restored;

  decode(data, size, &display_size, &first);
  release(&first);
  memset(&other, 0, sizeof(other));
  other.sa_handler = foreign_signal;
  sigemptyset(&other.sa_mask);
  if (first.status != 0 || sigaction(DEADLINE_SIGNAL, &other, &ours) != 0)
    return 1;
  decode(data, size, &display_size, &foreign);
  release(&foreign);
  other.sa_handler = SIG_DFL;
  sigaction(DEADLINE_SIGNAL, &other, NULL);
  decode(data, size, &display_size, &fallback);
  release(&fallback);
  sigaction(DEADLINE_SIGNAL, &ours, NULL);
  decode(data, size, &display_size, &restored);
  release(&restored);
  printf("signal %d replaced after the first call\tstatus %d with a handler of the process, %d with the default action: %s\tstatus %d with the host's handler restored\n",
         DEADLINE_SIGNAL, foreign.status, fallback.status, fallback.message, restored.status);
  free(data);
  return foreign.status != SANDBOX_SIGNAL_HANDLER || fallback.status != SANDBOX_SIGNAL_HANDLER || restored.status != 0;
}

static pthread_t reading_thread;

static int read_bytes(void *context, uint64_t offset, uint8_t *bytes, uint32_t size)
{
  reading_thread = pthread_self();
  memcpy(bytes, (const uint8_t *)context + offset, size);
  return 0;
}

static int thread_of_calls(const char *expected, const char *path)
{
  size_t size;
  unsigned char *data = read_file(path, &size);
  sandbox *session = NULL;
  sandbox_header header;
  const int status = sandbox_open_reader(read_bytes, data, size, call_limits(sandbox_now_ns()), &session, &header);
  const int here = status == 0 && pthread_equal(reading_thread, pthread_self());

  printf("calls of a thread with a stack of %llu KiB run on %s\tstatus %d\n", (unsigned long long)setting("SANDBOX_STACK_KB", 0),
         here ? "the calling thread" : "a worker", status);
  sandbox_close(session);
  free(data);
  return status != 0 || here != !strcmp(expected, "caller");
}
#endif
#endif

static int run(int argc, char **argv)
{
  Request request;

  read_limits();
  if (argc >= 4 && (!strcmp(argv[1], "check") || !strcmp(argv[1], "check-changed"))) {
    request = request_of(argv[3]);
    each_file(check_file, argv[2], &request, !strcmp(argv[1], "check-changed"), argc - 4, argv + 4);
    return 0;
  }
  if (argc >= 4 && !strcmp(argv[1], "time")) {
    request = request_of(argv[3]);
    time_files(atoi(argv[2]), &request, argc - 4, argv + 4);
    return 0;
  }
  if (argc >= 3 && (!strcmp(argv[1], "count") || !strcmp(argv[1], "count-changed"))) {
    request = request_of(argv[2]);
    each_file(count_file, NULL, &request, !strcmp(argv[1], "count-changed"), argc - 3, argv + 3);
    return 0;
  }
  if (argc >= 4 && !strcmp(argv[1], "frames")) {
    request = request_of(argv[3]);
    each_file(check_frames, argv[2], &request, 0, argc - 4, argv + 4);
    return 0;
  }
  if (argc >= 4 && !strcmp(argv[1], "frames-time")) {
    request = request_of(argv[3]);
    time_frames(atoi(argv[2]), &request, argc - 4, argv + 4);
    return 0;
  }
  if (argc >= 7 && !strcmp(argv[1], "prepare-time")) {
    const Preparation preparation = {(uint32_t)atoi(argv[3]), (uint32_t)atoi(argv[4]), (uint32_t)atoi(argv[5]), (uint32_t)atoi(argv[6])};

    time_preparations(atoi(argv[2]), &preparation, argc - 7, argv + 7);
    return 0;
  }
  if (argc >= 7 && !strcmp(argv[1], "prepare-check")) {
    const Preparation preparation = {(uint32_t)atoi(argv[3]), (uint32_t)atoi(argv[4]), (uint32_t)atoi(argv[5]), (uint32_t)atoi(argv[6])};

    check_preparations(argv[2], &preparation, argc - 7, argv + 7);
    return 0;
  }
#ifdef SANDBOX
  if (argc >= 3 && (!strcmp(argv[1], "frames-count") || !strcmp(argv[1], "frames-count-changed"))) {
    request = request_of(argv[2]);
    each_file(count_frames, NULL, &request, !strcmp(argv[1], "frames-count-changed"), argc - 3, argv + 3);
    return 0;
  }
  if (argc == 3 && !strcmp(argv[1], "spin"))
    return stop("spin", atoi(argv[2]), NULL) != 0;
  if (argc == 4 && !strcmp(argv[1], "stop"))
    return stop(base_name(argv[3]), atoi(argv[2]), argv[3]) != 0;
  if (argc == 4 && !strcmp(argv[1], "tree"))
    return tree((uint32_t)atoi(argv[2]), argv[3]);
  if (argc == 2 && !strcmp(argv[1], "limit"))
    return limit();
  if (argc >= 3 && (!strcmp(argv[1], "stack") || !strcmp(argv[1], "frames-stack"))) {
    sandbox_measure_stacks();
    request = request_of(argv[2]);
    each_file(!strcmp(argv[1], "stack") ? stack_file : stack_frames, NULL, &request, 0, argc - 3, argv + 3);
    return 0;
  }
  if (argc >= 6 && !strcmp(argv[1], "prepare-stack")) {
    const Preparation preparation = {(uint32_t)atoi(argv[2]), (uint32_t)atoi(argv[3]), (uint32_t)atoi(argv[4]), (uint32_t)atoi(argv[5])};

    sandbox_measure_stacks();
    stack_preparations(&preparation, argc - 6, argv + 6);
    return 0;
  }
#ifdef __APPLE__
  if (argc == 2 && !strcmp(argv[1], "spin-queue"))
    return spin_queue();
  if (argc == 5 && !strcmp(argv[1], "confined"))
    return confined(strtoull(argv[2], NULL, 10), atoi(argv[3]), argv[4]);
#endif
#ifdef __linux__
  if (argc == 4 && !strcmp(argv[1], "memory"))
    return memory(argv[2], argv[3]);
#endif
#ifndef _WIN32
  if (argc == 4 && !strcmp(argv[1], "concurrent"))
    return concurrent(atoi(argv[2]), argv[3]);
  if (argc == 2 && !strcmp(argv[1], "grow"))
    return grow();
  if (argc == 4 && !strcmp(argv[1], "exit") && (!strcmp(argv[2], "returned") || !strcmp(argv[2], "running")))
    return exit_with(argv[2], argv[3]);
  if (argc == 3 && !strcmp(argv[1], "replaced"))
    return replaced(argv[2]);
  if (argc == 4 && !strcmp(argv[1], "thread") && (!strcmp(argv[2], "caller") || !strcmp(argv[2], "worker")))
    return thread_of_calls(argv[2], argv[3]);
  if (argc == 6 && !strcmp(argv[1], "signals"))
    return signals(atoi(argv[2]), atoi(argv[3]), atoi(argv[4]), argv[5]);
#endif
#endif
  fprintf(stderr, "usage: %s check|check-changed DIR SIZE FILE... | time REPEAT SIZE FILE... | count|count-changed SIZE FILE... | "
                  "frames DIR SIZE FILE... | frames-time REPEAT SIZE FILE... | prepare-time REPEAT MAXSIDE OPTIONS REQUEST MAXBYTES FILE... | "
                  "prepare-check DIR MAXSIDE OPTIONS REQUEST MAXBYTES FILE... | "
                  "frames-count|frames-count-changed SIZE FILE... | spin REPEAT | spin-queue | confined GIB SESSIONS FILE | stack|frames-stack SIZE FILE... | "
                  "prepare-stack MAXSIDE OPTIONS REQUEST MAXBYTES FILE... | "
                  "stop REPEAT FILE | tree DEPTH MESSAGE | limit | memory limit|growth FILE | concurrent THREADS FILE | grow | exit returned|running FILE | "
                  "replaced FILE | thread caller|worker FILE | "
                  "signals THREADS MILLISECONDS FOREIGN FILE; SIZE is MAXSIDE or WIDTHxHEIGHT\n",
          argv[0]);
  return 2;
}

typedef struct {
  int argc;
  char **argv;
  int status;
} Command;

static void *run_command(void *argument)
{
  Command *command = argument;

  command->status = run(command->argc, command->argv);
  return NULL;
}

int main(int argc, char **argv)
{
  Command command = {argc, argv, 2};
#ifndef _WIN32
  const uint64_t stack_kb = setting("SANDBOX_STACK_KB", 0);
  pthread_t thread;

  if (stack_kb) {
    if (!start_thread(&thread, run_command, &command) || pthread_join(thread, NULL)) {
      fprintf(stderr, "%s: no thread with a stack of %llu KiB\n", argv[0], (unsigned long long)stack_kb);
      return 1;
    }
    return command.status;
  }
#endif
  run_command(&command);
  return command.status;
}
