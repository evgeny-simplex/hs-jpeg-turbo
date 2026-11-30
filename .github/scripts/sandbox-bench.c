#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sandbox.h"
#ifndef SANDBOX
#include "guest.h"
#endif
#ifndef _WIN32
#include <pthread.h>
#endif
#ifdef __linux__
#include <sys/resource.h>
#endif

typedef struct {
  uint8_t *pixels, *icc, *exif;
  uint32_t format, image_width, image_height, width, height, channels, icc_size, exif_size;
  uint64_t iterations, memory;
  int status;
  char message[SANDBOX_MESSAGE_SIZE];
} Result;

typedef struct {
  uint32_t max_side, width, height;
} Request;

static sandbox_limits limits;
static uint64_t per_pixel, deadline_ms;

static uint64_t setting(const char *name, uint64_t fallback)
{
  const char *value = getenv(name);

  return value && *value ? strtoull(value, NULL, 10) : fallback;
}

static void read_limits(void)
{
  limits.memory_limit = setting("SANDBOX_MEMORY_MB", 256) << 20;
  limits.budget_base = setting("SANDBOX_BUDGET_BASE", UINT64_MAX);
  limits.budget_per_byte = setting("SANDBOX_BUDGET_PER_BYTE", 0);
  limits.check_interval = (uint32_t)setting("SANDBOX_INTERVAL", 4096);
  per_pixel = setting("SANDBOX_BUDGET_PER_PIXEL", 0);
  deadline_ms = setting("SANDBOX_DEADLINE_MS", 0);
}

static const sandbox_limits *call_limits(uint64_t start)
{
  limits.deadline_ns = deadline_ms ? start + deadline_ms * 1000000u : 0;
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
    r->status = sandbox_decode(session, w, h, per_pixel, &image);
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
    r->iterations = sandbox_iterations(session);
    r->memory = sandbox_memory_bytes(session);
  }
  return session;
}

static void decode(const uint8_t *data, size_t size, const Request *request, Result *r)
{
  sandbox_close(open_and_decode(data, size, request, call_limits(sandbox_now_ns()), r));
}
#else
const char *guest_message(const char *text)
{
  static char message[SANDBOX_MESSAGE_SIZE];

  strncpy(message, text, sizeof(message) - 1);
  return message;
}

static uint32_t image_format(const uint8_t *data, size_t size)
{
  if (size >= 2 && !memcmp(data, "\xFF\xD8", 2))
    return FORMAT_JPEG;
  if (size >= 8 && !memcmp(data, "\x89PNG\r\n\x1a\n", 8))
    return FORMAT_PNG;
  if (size >= 12 && !memcmp(data, "RIFF", 4) && !memcmp(data + 8, "WEBP", 4))
    return FORMAT_WEBP;
  return 0;
}

static void decode(const uint8_t *data, size_t size, const Request *request, Result *r)
{
  Image image = {0};
  const char *error;
  uint32_t w, h;

  memset(r, 0, sizeof(*r));
  r->format = image_format(data, size);
  error = r->format == FORMAT_JPEG ? jpeg_header(data, size, &r->image_width, &r->image_height)
          : r->format == FORMAT_PNG ? png_header(data, size, &r->image_width, &r->image_height)
          : r->format == FORMAT_WEBP ? webp_header(data, size, &r->image_width, &r->image_height)
                                     : "unsupported image format";
  if (!error) {
    output_size(r->format, r->image_width, r->image_height, request, &w, &h);
    error = r->format == FORMAT_JPEG ? jpeg_decode(data, size, w, h, (uint32_t)(limits.memory_limit >> 20), &image)
            : r->format == FORMAT_PNG ? png_decode(data, size, w, h, &image)
                                      : webp_decode(data, size, w, h, &image);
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
  if (r->format == FORMAT_PNG)
    free((void *)image.icc);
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
    return fprintf(out, "%d 0 0 0 0 0 0 0\n%s", r->status, r->message) >= 0;
  return fprintf(out, "0 %u %u %u %u %u %u %u\n", r->image_width, r->image_height, r->width, r->height, r->channels, r->icc_size, r->exif_size) >= 0 &&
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
    printf("%s\t%u\t%u\t%u\t%u\t%u\t%zu\t%.0f\t%.0f\t%llu\t%llu\n", base_name(paths[k]), r.image_width, r.image_height, r.width, r.height, r.channels,
           size, times[0], times[repeat / 2], (unsigned long long)r.memory, (unsigned long long)r.iterations);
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
  printf("%s\t%u\t%u\t%zu\t%llu\t%llu\t%d\t%llu\t%llu\t%s\n", name, r.format, request->max_side, size, (unsigned long long)r.image_width * r.image_height,
         (unsigned long long)r.width * r.height, r.status, (unsigned long long)r.iterations, (unsigned long long)(sandbox_now_ns() - start),
         r.message);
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

#ifdef SANDBOX
static const Request display_size = {4320, 0, 0}, full_size = {16384, 0, 0};

static int report_stops(const char *what, int repeat, double *elapsed, double *late, int *statuses, int expected)
{
  int i, unexpected = 0;

  for (i = 0; i < repeat; i++)
    unexpected += statuses[i] != expected;
  qsort(elapsed, repeat, sizeof(double), compare_doubles);
  qsort(late, repeat, sizeof(double), compare_doubles);
  printf("%s\tinterval %u\tstatus %d\t%d of %d with another status\telapsed ms median %.3f max %.3f\tafter the deadline ms median %.3f max %.3f\n", what,
         limits.check_interval, statuses[repeat - 1], unexpected, repeat, elapsed[repeat / 2] / 1e6, elapsed[repeat - 1] / 1e6, late[repeat / 2] / 1e6,
         late[repeat - 1] / 1e6);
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
    late[i] = deadline_ms ? (double)end - (double)(start + deadline_ms * 1000000u) : 0;
  }
  unexpected = report_stops(what, repeat, elapsed, late, statuses, deadline_ms ? SANDBOX_DEADLINE : SANDBOX_BUDGET);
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
  sandbox_limits large = limits;
  char message[SANDBOX_MESSAGE_SIZE];
  uint32_t value = 0;
  int status;

  large.memory_limit = (uint64_t)PTRDIFF_MAX + 1;
  status = sandbox_load(&large, 0, &value, message);
  printf("memory limit of %llu bytes, above PTRDIFF_MAX\tstatus %d\n", (unsigned long long)large.memory_limit, status);
  return status != SANDBOX_INVALID_ARGUMENT;
}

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
  sandbox_limits session_limits = limits;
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
#ifdef SANDBOX
  if (argc == 3 && !strcmp(argv[1], "spin"))
    return stop("spin", atoi(argv[2]), NULL) != 0;
  if (argc == 4 && !strcmp(argv[1], "stop"))
    return stop(base_name(argv[3]), atoi(argv[2]), argv[3]) != 0;
  if (argc == 4 && !strcmp(argv[1], "tree"))
    return tree((uint32_t)atoi(argv[2]), argv[3]);
  if (argc == 2 && !strcmp(argv[1], "limit"))
    return limit();
#ifdef __linux__
  if (argc == 4 && !strcmp(argv[1], "memory"))
    return memory(argv[2], argv[3]);
#endif
#ifndef _WIN32
  if (argc == 4 && !strcmp(argv[1], "concurrent"))
    return concurrent(atoi(argv[2]), argv[3]);
#endif
#endif
  fprintf(stderr, "usage: %s check|check-changed DIR SIZE FILE... | time REPEAT SIZE FILE... | count|count-changed SIZE FILE... | spin REPEAT | "
                  "stop REPEAT FILE | tree DEPTH MESSAGE | limit | memory limit|growth FILE | concurrent THREADS FILE; SIZE is MAXSIDE or WIDTHxHEIGHT\n",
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
  pthread_attr_t attributes;
  pthread_t thread;

  if (stack_kb) {
    if (pthread_attr_init(&attributes) || pthread_attr_setstacksize(&attributes, (size_t)stack_kb << 10) ||
        pthread_create(&thread, &attributes, run_command, &command) || pthread_join(thread, NULL)) {
      fprintf(stderr, "%s: no thread with a stack of %llu KiB\n", argv[0], (unsigned long long)stack_kb);
      return 1;
    }
    return command.status;
  }
#endif
  run_command(&command);
  return command.status;
}
