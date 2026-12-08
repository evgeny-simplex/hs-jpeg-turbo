#define _GNU_SOURCE
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>
#include "lfi_linux.h"
#include "sandbox.h"

#ifndef sigev_notify_thread_id
#define sigev_notify_thread_id _sigev_un._tid
#endif

#define HEADER_SIZE 24
#define OUTPUT_SIZE 36
#define START_SIZE 24
#define FRAME_SIZE 20
#define PREPARED_OUTPUT_SIZE 16
#define PREPARED_SIZE (8 + PREPARED_OUTPUT_SIZE * SANDBOX_MAX_PREPARED)
#define PREPARE_ARGUMENTS 9
#define MAX_RATE (1ull << 32)
#define MAX_METADATA (64u << 20)
#define MAX_SIDE 65535
#define MAX_OUTPUT_PIXELS ((1u << 30) - 1)
#define MAX_LOOPS (1u << 16)
#define MAX_DURATION_MS ((1u << 24) - 1)
#define BOX_SPAN (1ull << 32)
#define MIN_MEMORY (1ull << 20)
#define MAX_MEMORY (3ull << 30)
#define STACK_SIZE (2u << 20)
#define READ_CHUNK (1u << 16)
#define ALTSTACK_SIZE (1u << 16)
#define RETRY_NS 1000000u

enum { VERIFY_ONCE, VERIFY_EACH, VERIFY_NONE };

typedef struct {
  uint64_t ret, reader, arguments, probe, decode, prepare, start, next, error, load, spin, tree, grow;
} Offsets;

struct sandbox {
  struct LFILinuxEngine *engine;
  struct LFILinuxProc *proc;
  struct LFILinuxThread *thread;
  struct LFIBox *box;
  uintptr_t base;
  sigjmp_buf jump;
  volatile sig_atomic_t running;
  volatile sig_atomic_t signal;
  volatile sig_atomic_t stopped;
  uint64_t deadline_ns;
  uint32_t message_address;
  int instantiated;
  int probed;
  sandbox_reader reader;
  void *context;
  uint8_t *buffer;
  uint32_t size;
  uint32_t memory_mb;
  sandbox_header header;
  uint32_t frame_width;
  uint32_t frame_height;
  uint32_t restart;
  int frames_failure;
  char message[SANDBOX_MESSAGE_SIZE];
};

typedef void (*Call)(sandbox *session, void *argument);

extern const uint8_t sandbox_lfi_image[];
extern const uint8_t sandbox_lfi_image_end[];

static const int fault_signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE};

static pthread_once_t once = PTHREAD_ONCE_INIT;
static pthread_key_t key;
static int ready;
static int verify_mode;
static int timer_signal;
static size_t page_size;
static struct LFIEngine *verifying;
static struct LFIEngine *trusting;
static atomic_int image_verified;
static pthread_mutex_t offsets_lock = PTHREAD_MUTEX_INITIALIZER;
static int offsets_found;
static Offsets offsets;
static struct sigaction previous_actions[NSIG];

static uintptr_t interrupted_pc(const void *data)
{
  const ucontext_t *context = data;

#if defined(__aarch64__)
  return (uintptr_t)context->uc_mcontext.pc;
#else
  return (uintptr_t)context->uc_mcontext.gregs[REG_RIP];
#endif
}

static void on_signal(int number, siginfo_t *info, void *data)
{
  sandbox *session = pthread_getspecific(key);

  (void)info;
  if (session && session->running && interrupted_pc(data) - session->base < BOX_SPAN) {
    session->running = 0;
    session->signal = number;
    if (number == timer_signal)
      session->stopped = SANDBOX_DEADLINE;
    siglongjmp(session->jump, 1);
  }
  if (number != timer_signal)
    sigaction(number, &previous_actions[number], NULL);
}

static void initialize(void)
{
  const char *verify = getenv("SANDBOX_LFI_VERIFY");
  struct sigaction action;
  size_t i;
  int handled;

  page_size = (size_t)getpagesize();
  verify_mode = verify && !strcmp(verify, "each") ? VERIFY_EACH : verify && !strcmp(verify, "none") ? VERIFY_NONE : VERIFY_ONCE;
  timer_signal = SIGRTMIN + 7;
  verifying = lfi_new((struct LFIOptions){.pagesize = page_size, .boxsize = BOX_SPAN}, 1);
  trusting = lfi_new((struct LFIOptions){.pagesize = page_size, .boxsize = BOX_SPAN, .no_verify = true}, 0);
  if (!verifying || !trusting || pthread_key_create(&key, NULL) != 0)
    return;
  memset(&action, 0, sizeof(action));
  action.sa_sigaction = on_signal;
  action.sa_flags = SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&action.sa_mask);
  handled = sigaction(timer_signal, &action, &previous_actions[timer_signal]) == 0;
  for (i = 0; i < sizeof(fault_signals) / sizeof(fault_signals[0]); i++)
    handled = handled && sigaction(fault_signals[i], &action, &previous_actions[fault_signals[i]]) == 0;
  ready = handled;
}

static int initialized(void)
{
  return pthread_once(&once, initialize) == 0 && ready;
}

static void ensure_altstack(void)
{
  stack_t current, stack;

  if (sigaltstack(NULL, &current) == 0 && !(current.ss_flags & SS_DISABLE))
    return;
  stack.ss_sp = malloc(ALTSTACK_SIZE);
  stack.ss_size = ALTSTACK_SIZE;
  stack.ss_flags = 0;
  if (stack.ss_sp && sigaltstack(&stack, NULL) != 0)
    free(stack.ss_sp);
}

static int arm_timer(uint64_t deadline_ns, timer_t *timer)
{
  struct sigevent event;
  struct itimerspec spec;

  memset(&event, 0, sizeof(event));
  memset(&spec, 0, sizeof(spec));
  event.sigev_notify = SIGEV_THREAD_ID;
  event.sigev_signo = timer_signal;
  event.sigev_notify_thread_id = gettid();
  spec.it_value.tv_sec = (time_t)(deadline_ns / 1000000000u);
  spec.it_value.tv_nsec = (long)(deadline_ns % 1000000000u);
  spec.it_interval.tv_nsec = RETRY_NS;
  if (timer_create(CLOCK_MONOTONIC, &event, timer) != 0)
    return 0;
  if (timer_settime(*timer, TIMER_ABSTIME, &spec, NULL) != 0) {
    timer_delete(*timer);
    return 0;
  }
  return 1;
}

#if defined(__aarch64__)
static uint64_t fp_control(void)
{
  uint64_t value;

  __asm__ volatile("mrs %0, fpcr" : "=r"(value));
  return value;
}

static void set_fp_control(uint64_t value)
{
  __asm__ volatile("msr fpcr, %0" : : "r"(value));
}
#else
static uint64_t fp_control(void)
{
  uint32_t mxcsr;
  uint16_t control;

  __asm__ volatile("stmxcsr %0\n\tfnstcw %1" : "=m"(mxcsr), "=m"(control));
  return (uint64_t)mxcsr | (uint64_t)control << 32;
}

static void set_fp_control(uint64_t value)
{
  const uint32_t mxcsr = (uint32_t)value;
  const uint16_t control = (uint16_t)(value >> 32);

  __asm__ volatile("ldmxcsr %0\n\tfldcw %1" : : "m"(mxcsr), "m"(control));
}
#endif

static int in_box(sandbox *session, uint64_t address, uint64_t length)
{
  struct LFIMapInfo info;
  uint64_t page;

  if (address > BOX_SPAN || length > BOX_SPAN - address)
    return 0;
  for (page = address - address % page_size; page < address + length; page += page_size)
    if (!lfi_box_mquery(session->box, session->base + page, &info) || !(info.prot & LFI_PROT_READ))
      return 0;
  return 1;
}

static uint32_t read_u32(const sandbox *session, uint32_t address)
{
  const uint8_t *p = (const uint8_t *)(session->base + address);

  return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static void set_message(sandbox *session, const char *message)
{
  strncpy(session->message, message, SANDBOX_MESSAGE_SIZE - 1);
  session->message[SANDBOX_MESSAGE_SIZE - 1] = 0;
}

static int copy_guest_text(sandbox *session, uint32_t address, char *text)
{
  const char *p = (const char *)(session->base + address);
  uint64_t n = 0;

  if (address == 0 || !in_box(session, address, 1))
    return 0;
  while (n < SANDBOX_MESSAGE_SIZE - 1 && ((address + n) % page_size != 0 || in_box(session, address + n, 1)) && p[n])
    n++;
  memcpy(text, p, n);
  text[n] = 0;
  return n > 0;
}

static int copy_guest_message(sandbox *session, uint32_t address)
{
  return copy_guest_text(session, address, session->message);
}

static int failure(sandbox *session, int status)
{
  switch (status) {
  case SANDBOX_BUDGET:
    set_message(session, "budget exceeded");
    break;
  case SANDBOX_DEADLINE:
    set_message(session, "deadline exceeded");
    break;
  case SANDBOX_MEMORY_LIMIT:
    set_message(session, "image is too large");
    break;
  case SANDBOX_OUT_OF_MEMORY:
    set_message(session, "out of memory");
    break;
  case SANDBOX_INVALID_ARGUMENT:
    set_message(session, "invalid argument");
    break;
  case SANDBOX_INVALID_OUTPUT:
    set_message(session, "invalid sandbox output");
    break;
  case SANDBOX_INPUT:
    set_message(session, "input read error");
    break;
  case SANDBOX_TRAP:
    snprintf(session->message, SANDBOX_MESSAGE_SIZE, "sandbox trap %d", (int)session->signal);
    break;
  }
  return status;
}

static int decoder_failure(sandbox *session, uint32_t address)
{
  if (copy_guest_message(session, address))
    return SANDBOX_DECODER;
  return failure(session, SANDBOX_INVALID_OUTPUT);
}

static int trapped(sandbox *session)
{
  if (session->stopped)
    return failure(session, session->stopped);
  if (session->instantiated && copy_guest_message(session, session->message_address))
    return SANDBOX_DECODER;
  return failure(session, SANDBOX_TRAP);
}

static void stop_call(sandbox *session, int status)
{
  session->stopped = status;
  lfi_ctx_abort_cb(*lfi_thread_ctxp(session->thread));
}

static void read_callback(uint64_t offset, uint64_t destination, uint64_t length)
{
  sandbox *session = pthread_getspecific(key);
  const uint32_t at = (uint32_t)destination, size = (uint32_t)length;
  uint32_t done, n;

  if (offset > session->size || size > session->size - offset) {
    stop_call(session, 0);
    return;
  }
  for (done = 0; done < size; done += n) {
    n = size - done < READ_CHUNK ? size - done : READ_CHUNK;
    if (!session->reader || session->reader(session->context, offset + done, session->buffer, n)) {
      stop_call(session, SANDBOX_INPUT);
      return;
    }
    if (!lfi_box_copyto_checked(session->box, session->base + at + done, session->buffer, n)) {
      stop_call(session, 0);
      return;
    }
  }
  if (session->deadline_ns && sandbox_now_ns() >= session->deadline_ns)
    stop_call(session, SANDBOX_DEADLINE);
}

static uint64_t invoke(sandbox *session, uint64_t offset, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4)
{
  return LFI_INVOKE(session->box, lfi_thread_ctxp(session->thread), session->base + offset, uint64_t, (uint64_t, uint64_t, uint64_t, uint64_t, uint64_t), a0,
                    a1, a2, a3, a4);
}

static int guarded(sandbox *session, Call call, void *argument)
{
  sandbox *previous = pthread_getspecific(key);
  const uint64_t control = fp_control();
  timer_t timer;
  const int timed = session->deadline_ns != 0 && arm_timer(session->deadline_ns, &timer);
  int status = 0;

  ensure_altstack();
  pthread_setspecific(key, session);
  if (session->message_address != 0)
    lfi_box_copyto_checked(session->box, session->base + session->message_address, "", 1);
  session->stopped = 0;
  session->signal = 0;
  if (sigsetjmp(session->jump, 1) == 0) {
    session->running = 1;
    call(session, argument);
    session->running = 0;
    if (lfi_ctx_abort_cb_status(*lfi_thread_ctxp(session->thread)))
      status = trapped(session);
  } else {
    set_fp_control(control);
    status = trapped(session);
  }
  if (timed)
    timer_delete(timer);
  pthread_setspecific(key, previous);
  return status;
}

static uint64_t symbol(struct LFILinuxProc *proc, uintptr_t base, const char *name)
{
  const uint64_t address = lfi_proc_sym(proc, name);

  return address > base && address - base < BOX_SPAN ? address - base : 0;
}

static int find_offsets(sandbox *session)
{
  Offsets found;
  int complete;

  pthread_mutex_lock(&offsets_lock);
  if (!offsets_found) {
    found.ret = symbol(session->proc, session->base, "_lfi_ret");
    found.reader = symbol(session->proc, session->base, "lfi_reader");
    found.arguments = symbol(session->proc, session->base, "lfi_arguments");
    found.probe = symbol(session->proc, session->base, "guest_probe");
    found.decode = symbol(session->proc, session->base, "guest_decode");
    found.prepare = symbol(session->proc, session->base, "lfi_prepare");
    found.start = symbol(session->proc, session->base, "guest_start");
    found.next = symbol(session->proc, session->base, "guest_next");
    found.error = symbol(session->proc, session->base, "guest_error");
    found.load = symbol(session->proc, session->base, "guest_load");
    found.spin = symbol(session->proc, session->base, "guest_spin");
    found.tree = symbol(session->proc, session->base, "guest_tree");
    found.grow = symbol(session->proc, session->base, "guest_grow");
    if (found.ret && found.reader && found.arguments && found.probe && found.decode && found.prepare && found.start && found.next && found.error &&
        found.load && found.spin && found.tree && found.grow) {
      offsets = found;
      offsets_found = 1;
    }
  }
  complete = offsets_found;
  pthread_mutex_unlock(&offsets_lock);
  return complete;
}

static const char *load(sandbox *session, uint64_t memory_limit)
{
  const int verified = verify_mode == VERIFY_EACH || (verify_mode == VERIFY_ONCE && !atomic_load(&image_verified));
  const char *argv[] = {"guest", NULL}, *envp[] = {NULL};
  struct LFILinuxOptions options;
  struct LFIMapInfo info;
  void *reader;

  memset(&options, 0, sizeof(options));
  options.stacksize = STACK_SIZE;
  options.brk_control = true;
  options.brk_size = (size_t)((memory_limit + page_size - 1) / page_size * page_size);
  if (!(session->engine = lfi_linux_new(verified ? verifying : trusting, options)) || !(session->proc = lfi_proc_new(session->engine)))
    return "sandbox creation failed";
  if (!lfi_proc_load(session->proc, sandbox_lfi_image, (size_t)(sandbox_lfi_image_end - sandbox_lfi_image), NULL))
    return verified ? "sandbox code failed to load or verify" : "sandbox code failed to load";
  if (verified)
    atomic_store(&image_verified, 1);
  session->box = lfi_proc_box(session->proc);
  session->base = lfi_box_info(session->box).base;
  if (!find_offsets(session) || !lfi_box_mquery(session->box, session->base + offsets.ret, &info) || !(info.prot & LFI_PROT_EXEC))
    return "sandbox symbols not found";
  lfi_box_register_ret(session->box, session->base + offsets.ret);
  if (!(session->thread = lfi_thread_new(session->proc, 1, argv, envp)) || lfi_thread_run(session->thread) != 0)
    return "sandbox initialization failed";
  reader = lfi_box_register_cb(session->box, (void *)read_callback);
  if (!reader || !lfi_box_copyto_checked(session->box, session->base + offsets.reader, &reader, sizeof(reader)))
    return "sandbox callback registration failed";
  return NULL;
}

static void instantiate(sandbox *session, void *argument)
{
  (void)argument;
  session->instantiated = 1;
  session->message_address = (uint32_t)invoke(session, offsets.error, 0, 0, 0, 0, 0);
}

static int start(const sandbox_limits *limits, size_t size, sandbox **result)
{
  sandbox *session;
  const char *error;

  *result = NULL;
  if (size > UINT32_MAX || limits->memory_limit < MIN_MEMORY || limits->memory_limit > MAX_MEMORY || limits->check_interval < 1 ||
      limits->check_interval > SANDBOX_MAX_INTERVAL || limits->budget_per_byte > MAX_RATE)
    return SANDBOX_INVALID_ARGUMENT;
  if (!initialized() || !(session = calloc(1, sizeof(*session))))
    return SANDBOX_OUT_OF_MEMORY;
  *result = session;
  session->deadline_ns = limits->deadline_ns;
  session->memory_mb = (uint32_t)(limits->memory_limit >> 20);
  session->size = (uint32_t)size;
  if (!(session->buffer = malloc(READ_CHUNK)))
    return failure(session, SANDBOX_OUT_OF_MEMORY);
  if ((error = load(session, limits->memory_limit))) {
    set_message(session, error);
    return SANDBOX_OUT_OF_MEMORY;
  }
  return guarded(session, instantiate, NULL);
}

typedef struct {
  uint32_t header;
} Probe;

static void probe(sandbox *session, void *argument)
{
  Probe *call = argument;

  call->header = (uint32_t)invoke(session, offsets.probe, session->size, 0, 0, 0, 0);
}

static int read_header(sandbox *session, uint32_t address, sandbox_header *header)
{
  uint32_t message;

  if (!in_box(session, address, HEADER_SIZE))
    return failure(session, SANDBOX_INVALID_OUTPUT);
  message = read_u32(session, address);
  if (message != 0)
    return decoder_failure(session, message);
  header->format = read_u32(session, address + 4);
  header->width = read_u32(session, address + 8);
  header->height = read_u32(session, address + 12);
  header->frames = read_u32(session, address + 16);
  header->loops = read_u32(session, address + 20);
  if (header->format < FORMAT_JPEG || header->format > FORMAT_TIFF || header->width < 1 || header->width > MAX_SIDE || header->height < 1 ||
      header->height > MAX_SIDE || header->frames < 1 || header->loops > MAX_LOOPS)
    return failure(session, SANDBOX_INVALID_OUTPUT);
  session->header = *header;
  return 0;
}

static int read_memory(void *context, uint64_t offset, uint8_t *bytes, uint32_t size)
{
  memcpy(bytes, (const uint8_t *)context + offset, size);
  return 0;
}

int sandbox_open(const uint8_t *data, size_t size, const sandbox_limits *limits, sandbox **session, sandbox_header *header)
{
  return sandbox_open_reader(read_memory, (void *)data, size, limits, session, header);
}

int sandbox_open_reader(sandbox_reader reader, void *context, uint64_t size, const sandbox_limits *limits, sandbox **session, sandbox_header *header)
{
  Probe call = {0};
  int status;

  memset(header, 0, sizeof(*header));
  *session = NULL;
  if (size > UINT32_MAX)
    return SANDBOX_INVALID_ARGUMENT;
  if ((status = start(limits, (size_t)size, session)) != 0)
    return status;
  (*session)->reader = reader;
  (*session)->context = context;
  if ((status = guarded(*session, probe, &call)) != 0 || (status = read_header(*session, call.header, header)) != 0)
    return status;
  (*session)->probed = 1;
  return 0;
}

typedef struct {
  uint32_t width, height, output;
} Decode;

static void decode(sandbox *session, void *argument)
{
  Decode *call = argument;

  call->output = (uint32_t)invoke(session, offsets.decode, session->size, call->width, call->height, session->memory_mb, 0);
}

static uint32_t layout_channels(uint32_t format, uint32_t layout)
{
  switch (layout) {
  case LAYOUT_Y8:
    return format == FORMAT_JPEG ? 1 : 0;
  case LAYOUT_RGB8:
    return format == FORMAT_GIF || format == FORMAT_BMP || format == FORMAT_TIFF ? 0 : 3;
  case LAYOUT_RGBA8:
    return format == FORMAT_JPEG ? 0 : 4;
  case LAYOUT_CMYK8:
    return format == FORMAT_JPEG ? 4 : 0;
  default:
    return 0;
  }
}

static int guest_bytes(sandbox *session, uint32_t address, uint64_t size, uint64_t limit, const uint8_t **bytes)
{
  *bytes = NULL;
  if (address == 0 && size == 0)
    return 1;
  if (size > limit || !in_box(session, address, size))
    return 0;
  *bytes = (const uint8_t *)(session->base + address);
  return 1;
}

static int read_output(sandbox *session, uint32_t address, uint32_t width, uint32_t height, sandbox_image *image)
{
  uint32_t message, layout, channels;

  if (!in_box(session, address, OUTPUT_SIZE))
    return failure(session, SANDBOX_INVALID_OUTPUT);
  message = read_u32(session, address);
  if (message != 0)
    return decoder_failure(session, message);
  layout = read_u32(session, address + 12);
  channels = layout_channels(session->header.format, layout);
  if (read_u32(session, address + 4) != width || read_u32(session, address + 8) != height || channels == 0)
    return failure(session, SANDBOX_INVALID_OUTPUT);
  image->layout = layout;
  image->icc_size = read_u32(session, address + 24);
  image->exif_size = read_u32(session, address + 32);
  if (!guest_bytes(session, read_u32(session, address + 16), (uint64_t)width * height * channels, SIZE_MAX, &image->pixels) ||
      !guest_bytes(session, read_u32(session, address + 20), image->icc_size, MAX_METADATA, &image->icc) ||
      !guest_bytes(session, read_u32(session, address + 28), image->exif_size, session->size, &image->exif)) {
    memset(image, 0, sizeof(*image));
    return failure(session, SANDBOX_INVALID_OUTPUT);
  }
  return 0;
}

int sandbox_decode(sandbox *session, uint32_t width, uint32_t height, uint64_t budget_per_pixel, sandbox_image *image)
{
  Decode call = {width, height, 0};
  int status;

  memset(image, 0, sizeof(*image));
  if (!session->probed || width < 1 || width > session->header.width || height < 1 || height > session->header.height || budget_per_pixel > MAX_RATE)
    return failure(session, SANDBOX_INVALID_ARGUMENT);
  if ((uint64_t)width * height > MAX_OUTPUT_PIXELS)
    return failure(session, SANDBOX_MEMORY_LIMIT);
  if ((status = guarded(session, decode, &call)) != 0)
    return status;
  return read_output(session, call.output, width, height, image);
}

typedef struct {
  uint32_t max_side, options, count;
  const sandbox_prepare_request *requests;
  uint32_t record;
} Prepare;

static void prepare(sandbox *session, void *argument)
{
  Prepare *call = argument;
  const sandbox_prepare_request *r = call->requests;
  const uint32_t arguments[PREPARE_ARGUMENTS] = {session->size,
                                                 call->max_side,
                                                 call->options,
                                                 session->memory_mb,
                                                 call->count,
                                                 r[0].request,
                                                 r[0].max_size,
                                                 call->count > 1 ? r[1].request : 0,
                                                 call->count > 1 ? r[1].max_size : 0};

  if (lfi_box_copyto_checked(session->box, session->base + offsets.arguments, arguments, sizeof(arguments)))
    call->record = (uint32_t)invoke(session, offsets.prepare, 0, 0, 0, 0, 0);
}

static int read_prepared(sandbox *session, uint32_t address, const Prepare *call, sandbox_prepared *prepared)
{
  uint32_t message, i, at, format, size;

  if (!in_box(session, address, PREPARED_SIZE))
    return failure(session, SANDBOX_INVALID_OUTPUT);
  message = read_u32(session, address);
  if (message != 0)
    return decoder_failure(session, message);
  if (read_u32(session, address + 4) != call->count)
    return failure(session, SANDBOX_INVALID_OUTPUT);
  for (i = 0; i < call->count; i++) {
    at = address + 8 + PREPARED_OUTPUT_SIZE * i;
    message = read_u32(session, at);
    format = read_u32(session, at + 4);
    size = read_u32(session, at + 12);
    if (message != 0) {
      if (!copy_guest_text(session, message, prepared[i].message))
        return failure(session, SANDBOX_INVALID_OUTPUT);
    } else if ((format != FORMAT_JPEG && format != FORMAT_PNG) || size == 0 || size > call->requests[i].max_size ||
               !guest_bytes(session, read_u32(session, at + 8), size, call->requests[i].max_size, &prepared[i].bytes)) {
      memset(prepared, 0, sizeof(*prepared) * call->count);
      return failure(session, SANDBOX_INVALID_OUTPUT);
    } else {
      prepared[i].format = format;
      prepared[i].size = size;
    }
  }
  return 0;
}

int sandbox_prepare(sandbox *session, uint32_t max_side, uint32_t options, uint32_t count, const sandbox_prepare_request *requests, uint64_t deadline_ns,
                    uint64_t budget_per_pixel, sandbox_prepared *prepared)
{
  Prepare call = {max_side, options, count, requests, 0};
  int status;

  if (count < 1 || count > SANDBOX_MAX_PREPARED)
    return failure(session, SANDBOX_INVALID_ARGUMENT);
  memset(prepared, 0, sizeof(*prepared) * count);
  if (!session->probed || max_side < 1 || max_side > MAX_SIDE || (options & ~(uint32_t)(PREPARE_SQUARE | PREPARE_FITTED)) ||
      budget_per_pixel > MAX_RATE)
    return failure(session, SANDBOX_INVALID_ARGUMENT);
  session->deadline_ns = deadline_ns;
  if ((status = guarded(session, prepare, &call)) != 0)
    return status;
  return read_prepared(session, call.record, &call, prepared);
}

static int stop_frames(sandbox *session, int status)
{
  session->frames_failure = status;
  return status;
}

typedef struct {
  uint32_t width, height, playback, record;
} Start;

static void start_frames(sandbox *session, void *argument)
{
  Start *call = argument;

  call->record = (uint32_t)invoke(session, offsets.start, session->size, call->width, call->height, session->memory_mb, call->playback);
}

static int read_start(sandbox *session, uint32_t address, sandbox_frames *frames)
{
  uint32_t message, alpha;

  if (!in_box(session, address, START_SIZE))
    return failure(session, SANDBOX_INVALID_OUTPUT);
  message = read_u32(session, address);
  if (message != 0)
    return decoder_failure(session, message);
  alpha = read_u32(session, address + 4);
  if (alpha > 1)
    return failure(session, SANDBOX_INVALID_OUTPUT);
  frames->alpha = alpha;
  frames->icc_size = read_u32(session, address + 12);
  frames->exif_size = read_u32(session, address + 20);
  if (!guest_bytes(session, read_u32(session, address + 8), frames->icc_size, MAX_METADATA, &frames->icc) ||
      !guest_bytes(session, read_u32(session, address + 16), frames->exif_size, session->size, &frames->exif)) {
    memset(frames, 0, sizeof(*frames));
    return failure(session, SANDBOX_INVALID_OUTPUT);
  }
  return 0;
}

int sandbox_start(sandbox *session, uint32_t width, uint32_t height, uint32_t playback, uint64_t deadline_ns, uint64_t budget_per_pixel,
                  sandbox_frames *frames)
{
  Start call = {width, height, playback, 0};
  int status;

  memset(frames, 0, sizeof(*frames));
  if (session->frames_failure)
    return session->frames_failure;
  if (!session->probed || session->frame_width != 0 || width < 1 || width > session->header.width || height < 1 || height > session->header.height ||
      playback > PLAYBACK_ANIMATION || budget_per_pixel > MAX_RATE)
    return stop_frames(session, failure(session, SANDBOX_INVALID_ARGUMENT));
  if ((uint64_t)width * height > MAX_OUTPUT_PIXELS)
    return stop_frames(session, failure(session, SANDBOX_MEMORY_LIMIT));
  session->deadline_ns = deadline_ns;
  status = guarded(session, start_frames, &call);
  session->reader = NULL;
  if (status != 0 || (status = read_start(session, call.record, frames)) != 0)
    return stop_frames(session, status);
  session->frame_width = width;
  session->frame_height = height;
  return 0;
}

typedef struct {
  uint32_t restart, record;
} Next;

static void next_frame(sandbox *session, void *argument)
{
  Next *call = argument;

  call->record = (uint32_t)invoke(session, offsets.next, call->restart, 0, 0, 0, 0);
}

static void copy_row(uint8_t *destination, const uint8_t *source, uint32_t width, uint32_t order)
{
  uint32_t x;

  if (order == PIXELS_RGBA) {
    memcpy(destination, source, (size_t)width * 4);
    return;
  }
  for (x = 0; x < width; x++, destination += 4, source += 4) {
    destination[0] = source[2];
    destination[1] = source[1];
    destination[2] = source[0];
    destination[3] = source[3];
  }
}

static int read_frame(sandbox *session, uint32_t address, uint32_t order, uint8_t *pixels, size_t row_bytes, uint32_t *duration)
{
  const uint32_t width = session->frame_width, height = session->frame_height;
  const size_t row = (size_t)width * 4;
  uint32_t message, source, milliseconds, y;

  if (!in_box(session, address, FRAME_SIZE))
    return failure(session, SANDBOX_INVALID_OUTPUT);
  message = read_u32(session, address);
  if (message != 0)
    return decoder_failure(session, message);
  source = read_u32(session, address + 12);
  milliseconds = read_u32(session, address + 16);
  if (read_u32(session, address + 4) != width || read_u32(session, address + 8) != height || !in_box(session, source, (uint64_t)row * height) ||
      milliseconds > MAX_DURATION_MS)
    return failure(session, SANDBOX_INVALID_OUTPUT);
  for (y = 0; y < height; y++)
    copy_row(pixels + y * row_bytes, (const uint8_t *)(session->base + source + y * row), width, order);
  *duration = milliseconds;
  return 0;
}

int sandbox_next(sandbox *session, uint64_t deadline_ns, uint64_t budget_per_pixel, uint32_t order, uint8_t *pixels, size_t row_bytes,
                 uint32_t *duration)
{
  Next call = {session->restart, 0};
  int status;

  *duration = 0;
  if (session->frames_failure)
    return session->frames_failure;
  if (session->frame_width == 0 || order > PIXELS_BGRA || !pixels || row_bytes < (size_t)session->frame_width * 4 ||
      row_bytes > SIZE_MAX / session->frame_height || budget_per_pixel > MAX_RATE)
    return stop_frames(session, failure(session, SANDBOX_INVALID_ARGUMENT));
  session->deadline_ns = deadline_ns;
  if ((status = guarded(session, next_frame, &call)) != 0 || (status = read_frame(session, call.record, order, pixels, row_bytes, duration)) != 0)
    return stop_frames(session, status);
  session->restart = 0;
  return 0;
}

void sandbox_rewind(sandbox *session)
{
  session->restart = 1;
}

void sandbox_close(sandbox *session)
{
  if (!session)
    return;
  if (session->thread)
    lfi_thread_free(session->thread);
  if (session->proc)
    lfi_proc_free(session->proc);
  if (session->engine)
    lfi_linux_free(session->engine);
  free(session->buffer);
  free(session);
}

const char *sandbox_message(const sandbox *session)
{
  return session->message;
}

uint64_t sandbox_iterations(const sandbox *session)
{
  (void)session;
  return 0;
}

uint64_t sandbox_memory_bytes(const sandbox *session)
{
  (void)session;
  return 0;
}

typedef struct {
  uint32_t argument, value;
} Test;

static void load_byte(sandbox *session, void *argument)
{
  Test *call = argument;

  call->value = (uint32_t)invoke(session, offsets.load, call->argument, 0, 0, 0, 0);
}

static void spin(sandbox *session, void *argument)
{
  (void)argument;
  invoke(session, offsets.spin, 0, 0, 0, 0, 0);
}

static void tree(sandbox *session, void *argument)
{
  Test *call = argument;

  call->value = (uint32_t)invoke(session, offsets.tree, call->argument, 0, 0, 0, 0);
}

static void grow(sandbox *session, void *argument)
{
  Test *call = argument;

  call->value = (uint32_t)invoke(session, offsets.grow, call->argument, 0, 0, 0, 0);
}

static int run_test(const sandbox_limits *limits, size_t size, Call call, void *argument, char *message)
{
  sandbox *session;
  int status = start(limits, size, &session);

  message[0] = 0;
  if (status == 0)
    status = guarded(session, call, argument);
  if (session)
    memcpy(message, session->message, SANDBOX_MESSAGE_SIZE);
  sandbox_close(session);
  return status;
}

int sandbox_load(const sandbox_limits *limits, uint32_t address, uint32_t *value, char *message)
{
  Test test = {address, 0};
  int status = run_test(limits, 0, load_byte, &test, message);

  *value = test.value;
  return status;
}

int sandbox_spin(const sandbox_limits *limits, char *message)
{
  Test test = {0, 0};

  return run_test(limits, 0, spin, &test, message);
}

int sandbox_tree(const sandbox_limits *limits, uint32_t depth, uint32_t *value, char *message)
{
  Test test = {depth, 0};
  int status = run_test(limits, 0, tree, &test, message);

  *value = test.value;
  return status;
}

int sandbox_grow(const sandbox_limits *limits, uint32_t iterations, uint32_t *pages, char *message)
{
  Test test = {iterations, 0};
  int status = run_test(limits, 0, grow, &test, message);

  *pages = test.value;
  return status;
}

static int unsupported(char *message)
{
  strncpy(message, "unsupported in the LFI prototype", SANDBOX_MESSAGE_SIZE - 1);
  message[SANDBOX_MESSAGE_SIZE - 1] = 0;
  return SANDBOX_INVALID_ARGUMENT;
}

int sandbox_trap_after_failures(const sandbox_limits *limits, const uint8_t *data, size_t size, char *message)
{
  (void)limits;
  (void)data;
  (void)size;
  return unsupported(message);
}

int sandbox_read_header(const sandbox_limits *limits, uint32_t address, const uint8_t *data, uint32_t length, sandbox_header *header, char *message)
{
  (void)limits;
  (void)address;
  (void)data;
  (void)length;
  memset(header, 0, sizeof(*header));
  return unsupported(message);
}

int sandbox_read_output(const sandbox_limits *limits, uint32_t size, uint32_t format, uint32_t width, uint32_t height, uint32_t address,
                        const uint8_t *data, uint32_t length, char *message)
{
  (void)limits;
  (void)size;
  (void)format;
  (void)width;
  (void)height;
  (void)address;
  (void)data;
  (void)length;
  return unsupported(message);
}

int sandbox_read_start(const sandbox_limits *limits, uint32_t size, uint32_t address, const uint8_t *data, uint32_t length, char *message)
{
  (void)limits;
  (void)size;
  (void)address;
  (void)data;
  (void)length;
  return unsupported(message);
}

int sandbox_read_frame(const sandbox_limits *limits, uint32_t width, uint32_t height, uint32_t address, const uint8_t *data, uint32_t length,
                       char *message)
{
  (void)limits;
  (void)width;
  (void)height;
  (void)address;
  (void)data;
  (void)length;
  return unsupported(message);
}
