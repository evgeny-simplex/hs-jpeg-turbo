#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sandbox.h"

#define BUDGET_BASE 1048576u
#define BUDGET_PER_BYTE 16u
#define CHECK_INTERVAL 4096u
#define BASE_TIMEOUT_MS 10000u
#define PREPARE_NS_PER_PIXEL 50000u
#define MAX_PIXELS (1ull << 28)
#define SENT_MAX_SIZE 261120u
#define PREVIEW_MAX_SIZE 14000u
#define MAX_MEMORY_MB 512u

typedef struct {
  int status;
  char message[SANDBOX_MESSAGE_SIZE];
  uint8_t *sent, *preview;
  uint32_t sent_size, preview_size, sent_format, preview_format, format, width, height;
  uint64_t header_ns, prepare_ns, memory, iterations;
} Run;

typedef struct {
  uint32_t max_side, options;
} Box;

static uint32_t preview_max = PREVIEW_MAX_SIZE;

static int scan = 1;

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

static void write_file(const char *path, const uint8_t *bytes, size_t size)
{
  FILE *out = fopen(path, "wb");

  if (!out || fwrite(bytes, 1, size, out) != size || fclose(out) != 0) {
    perror(path);
    exit(1);
  }
}

static const char *base_name(const char *path)
{
  return strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
}

static uint64_t per_pixel(uint32_t format)
{
  return format == FORMAT_JPEG || format == FORMAT_TIFF ? 256 : 64;
}

static sandbox_limits limits_of(uint32_t memory_mb, uint64_t timeout_ms)
{
  sandbox_limits limits;

  limits.memory_limit = (uint64_t)memory_mb << 20;
  limits.deadline_ns = sandbox_now_ns() + timeout_ms * 1000000u;
  limits.budget_base = BUDGET_BASE;
  limits.budget_per_byte = BUDGET_PER_BYTE;
  limits.check_interval = CHECK_INTERVAL;
  return limits;
}

static uint8_t *copy_of(const uint8_t *bytes, size_t size)
{
  uint8_t *copy = malloc(size ? size : 1);

  if (!copy) {
    perror("malloc");
    exit(1);
  }
  memcpy(copy, bytes, size);
  return copy;
}

static void release(Run *r)
{
  free(r->sent);
  free(r->preview);
  r->sent = r->preview = NULL;
}

static void fail(Run *r, int status, const char *message)
{
  r->status = status;
  strncpy(r->message, message, SANDBOX_MESSAGE_SIZE - 1);
}

static void prepare(const uint8_t *data, size_t size, uint32_t memory_mb, const Box *box, Run *r)
{
  const sandbox_prepare_request requests[2] = {{PREPARE_AUTO, SENT_MAX_SIZE}, {PREPARE_AUTO | PREPARE_DATA_URI, preview_max}};
  sandbox_limits limits = limits_of(memory_mb, BASE_TIMEOUT_MS);
  sandbox_prepared prepared[2];
  sandbox_header header;
  sandbox *session = NULL;
  uint64_t start = sandbox_now_ns(), pixels, timeout_ms;
  int status;

  memset(r, 0, sizeof(*r));
  status = sandbox_open(data, size, &limits, &session, &header);
  if (status != 0)
    fail(r, status, session ? sandbox_message(session) : "open failed");
  sandbox_close(session);
  session = NULL;
  r->header_ns = sandbox_now_ns() - start;
  if (status != 0)
    return;
  r->format = header.format;
  r->width = header.width;
  r->height = header.height;
  pixels = (uint64_t)header.width * header.height;
  timeout_ms = BASE_TIMEOUT_MS + (pixels < MAX_PIXELS ? pixels : MAX_PIXELS) * PREPARE_NS_PER_PIXEL / 1000000u;
  start = sandbox_now_ns();
  limits = limits_of(memory_mb, timeout_ms);
  status = sandbox_open(data, size, &limits, &session, &header);
  if (status == 0)
    status = sandbox_prepare(session, box->max_side, box->options, 2, requests, sandbox_now_ns() + timeout_ms * 1000000u, per_pixel(header.format), prepared);
  if (status != 0) {
    fail(r, status, session ? sandbox_message(session) : "open failed");
  } else if (!prepared[0].bytes || !prepared[1].bytes) {
    fail(r, SANDBOX_DECODER, prepared[0].bytes ? prepared[1].message : prepared[0].message);
  } else {
    r->sent = copy_of(prepared[0].bytes, prepared[0].size);
    r->sent_size = prepared[0].size;
    r->sent_format = prepared[0].format;
    r->preview = copy_of(prepared[1].bytes, prepared[1].size);
    r->preview_size = prepared[1].size;
    r->preview_format = prepared[1].format;
  }
  if (session) {
    r->memory = sandbox_memory_bytes(session);
    r->iterations = sandbox_iterations(session);
  }
  sandbox_close(session);
  r->prepare_ns = sandbox_now_ns() - start;
}

static int compare_u64(const void *a, const void *b)
{
  const uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

  return (x > y) - (x < y);
}

static void print_run(const char *name, uint32_t memory_mb, const Run *r, uint64_t header_ns, uint64_t prepare_ns, uint64_t total_min_ns)
{
  printf("%s\t%u\t%u\t%u\t%u\t%d\t%s\t%u\t%u\t%u\t%u\t%.1f\t%.1f\t%.1f\t%llu\t%llu\n", name, memory_mb, r->format, r->width, r->height, r->status,
         r->status ? r->message : "", r->sent_format, r->sent_size, r->preview_format, r->preview_size, header_ns / 1e6, prepare_ns / 1e6, total_min_ns / 1e6,
         (unsigned long long)r->memory, (unsigned long long)r->iterations);
  fflush(stdout);
}

static int run_files(const char *dir, uint32_t memory_mb, const Box *box, int repeat, int count, char **paths)
{
  uint64_t *headers = malloc(sizeof(uint64_t) * repeat), *prepares = malloc(sizeof(uint64_t) * repeat), *totals = malloc(sizeof(uint64_t) * repeat);
  char path[4200];
  unsigned char *data;
  size_t size;
  Run r = {0};
  int i, k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    for (i = 0; i < repeat; i++) {
      release(&r);
      prepare(data, size, memory_mb, box, &r);
      headers[i] = r.header_ns;
      prepares[i] = r.prepare_ns;
      totals[i] = r.header_ns + r.prepare_ns;
    }
    qsort(headers, repeat, sizeof(uint64_t), compare_u64);
    qsort(prepares, repeat, sizeof(uint64_t), compare_u64);
    qsort(totals, repeat, sizeof(uint64_t), compare_u64);
    print_run(base_name(paths[k]), memory_mb, &r, headers[repeat / 2], prepares[repeat / 2], totals[0]);
    if (dir && r.status == 0) {
      snprintf(path, sizeof(path), "%s/%s.sent", dir, base_name(paths[k]));
      write_file(path, r.sent, r.sent_size);
      snprintf(path, sizeof(path), "%s/%s.preview", dir, base_name(paths[k]));
      write_file(path, r.preview, r.preview_size);
    }
    release(&r);
    free(data);
  }
  free(totals);
  free(prepares);
  free(headers);
  return 0;
}

static int same_outputs(const Run *a, const Run *b)
{
  return a->status == 0 && b->status == 0 && a->sent_size == b->sent_size && a->preview_size == b->preview_size && !memcmp(a->sent, b->sent, a->sent_size) &&
         !memcmp(a->preview, b->preview, a->preview_size);
}

static uint32_t least(const unsigned char *data, size_t size, const Box *box, const Run *reference, int same, char *message)
{
  uint32_t lo = 0, hi = MAX_MEMORY_MB, mid;
  Run r = {0};

  message[0] = 0;
  while (hi - lo > 1) {
    mid = (lo + hi) / 2;
    prepare(data, size, mid, box, &r);
    if (same ? same_outputs(&r, reference) : r.status == 0) {
      hi = mid;
    } else {
      lo = mid;
      snprintf(message, SANDBOX_MESSAGE_SIZE, "%u MiB: %s", mid, r.status ? r.message : "other outputs");
    }
    release(&r);
  }
  return hi;
}

static int least_files(const Box *box, int count, char **paths)
{
  char failure[SANDBOX_MESSAGE_SIZE], difference[SANDBOX_MESSAGE_SIZE], failed[SANDBOX_MESSAGE_SIZE];
  unsigned char *data;
  size_t size;
  uint32_t succeeds, same, mb, failures;
  Run reference, r;
  int k;

  for (k = 0; k < count; k++) {
    data = read_file(paths[k], &size);
    prepare(data, size, MAX_MEMORY_MB, box, &reference);
    if (reference.status != 0) {
      printf("%s\t%d\t\t\t%s\n", base_name(paths[k]), reference.status, reference.message);
    } else {
      succeeds = least(data, size, box, &reference, 0, failure);
      same = least(data, size, box, &reference, 1, difference);
      failures = 0;
      failed[0] = 0;
      for (mb = succeeds; scan && mb <= same; mb++) {
        prepare(data, size, mb, box, &r);
        if (r.status != 0 && failures++ == 0)
          snprintf(failed, sizeof(failed), "%u MiB: %s", mb, r.message);
        release(&r);
      }
      printf("%s\t0\t%u\t%u\t%s\t%s\t%llu\t%u\t%s\n", base_name(paths[k]), succeeds, same, failure, difference, (unsigned long long)reference.memory,
             failures, failed);
    }
    fflush(stdout);
    release(&reference);
    free(data);
  }
  return 0;
}

int main(int argc, char **argv)
{
  const char *limit = getenv("PREVIEW_MAX"), *scanned = getenv("LEAST_SCAN");
  Box box;

  if (limit && *limit)
    preview_max = (uint32_t)strtoul(limit, NULL, 10);
  if (scanned && !strcmp(scanned, "0"))
    scan = 0;
  if (argc >= 7 && !strcmp(argv[1], "run")) {
    box.max_side = (uint32_t)atoi(argv[4]);
    box.options = (uint32_t)atoi(argv[5]);
    return run_files(strcmp(argv[2], "-") ? argv[2] : NULL, (uint32_t)atoi(argv[3]), &box, atoi(argv[6]), argc - 7, argv + 7);
  }
  if (argc >= 5 && !strcmp(argv[1], "least")) {
    box.max_side = (uint32_t)atoi(argv[2]);
    box.options = (uint32_t)atoi(argv[3]);
    return least_files(&box, argc - 4, argv + 4);
  }
  fprintf(stderr, "usage: %s run DIR|- MEMORY_MB MAX_SIDE OPTIONS REPEAT FILE... | least MAX_SIDE OPTIONS FILE...\n", argv[0]);
  return 2;
}
