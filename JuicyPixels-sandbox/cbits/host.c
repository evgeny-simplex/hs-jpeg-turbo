#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sandbox.h"
#include "image-wasm.h"
#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#include <sys/mman.h>
#include <time.h>
#endif
#if defined(__ANDROID__) && !defined(__LP64__)
#include <sys/syscall.h>
#include <unistd.h>
#endif
#ifdef __APPLE__
#include <sys/event.h>
#endif

#if defined(_WIN32) && !defined(_M_X64) && !defined(__x86_64__)
#error "JuicyPixels-sandbox stops calls at the deadline on Windows only on x86-64"
#endif

#define HEADER_SIZE 24
#define OUTPUT_SIZE 36
#define START_SIZE 24
#define FRAME_SIZE 20
#define PREPARED_OUTPUT_SIZE 16
#define PREPARED_SIZE (8 + PREPARED_OUTPUT_SIZE * SANDBOX_MAX_PREPARED)
#define MAX_METADATA (64u << 20)
#define MAX_SIDE 65535
#define MAX_OUTPUT_PIXELS ((1u << 30) - 1)
#define MAX_LOOPS (1u << 16)
#define MAX_DURATION_MS ((1u << 24) - 1)
#define INTERRUPT_INTERVAL_NS 50000000u
#if WASM_RT_MEMCHECK_GUARD_PAGES
#define GUARDED_BYTES ((size_t)1 << 33)
#endif
#if defined(__APPLE__) || (defined(SANDBOX_SIGNAL_TRACE) && !defined(_WIN32))
#define DEADLINE_SIGNAL SIGUSR1
#elif !defined(_WIN32)
#define DEADLINE_SIGNAL (SIGRTMAX - 4)
#endif
#ifdef SANDBOX_SIGNAL_TRACE
#include <unistd.h>
#define TRACE(...)                                                                         \
  do {                                                                                     \
    char trace_line[256];                                                                  \
    const int trace_n = snprintf(trace_line, sizeof(trace_line), __VA_ARGS__);             \
    if (trace_n > 0)                                                                       \
      (void)!write(2, trace_line, trace_n < (int)sizeof(trace_line) ? (size_t)trace_n : sizeof(trace_line) - 1); \
  } while (0)
#else
#define TRACE(...)
#endif

struct w2c_env {
  wasm_rt_memory_t memory;
  uint64_t deadline_ns;
  int stopped;
};

struct w2c_wasi__snapshot__preview1 {
  int unused;
};

struct sandbox {
  struct w2c_env env;
  struct w2c_wasi__snapshot__preview1 wasi;
  w2c_image instance;
  wasm_rt_jmp_buf jump;
  int memory_allocated;
  int instantiated;
  int grow_failed;
  uint32_t trap;
  uint32_t message_address;
  int probed;
  sandbox_reader reader;
  void *context;
  uint32_t size;
  uint32_t memory_mb;
  sandbox_header header;
  uint32_t frame_width;
  uint32_t frame_height;
  uint32_t restart;
  int frames_failure;
  char message[SANDBOX_MESSAGE_SIZE];
  volatile sig_atomic_t in_module;
  volatile sig_atomic_t expired;
  uint64_t interrupt_ns;
  sandbox *next_armed;
#ifdef _WIN32
  HANDLE thread;
  volatile sig_atomic_t stepping;
#elif defined(__ANDROID__) && !defined(__LP64__)
  pthread_t thread;
  uint64_t mask;
#else
  pthread_t thread;
  sigset_t mask;
#endif
};

typedef void (*Call)(sandbox *session, void *argument);

#ifdef _WIN32
static INIT_ONCE key_once = INIT_ONCE_STATIC_INIT;
static DWORD key = TLS_OUT_OF_INDEXES;

static BOOL CALLBACK create_key(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
  (void)once;
  (void)parameter;
  (void)context;
  key = TlsAlloc();
  return key != TLS_OUT_OF_INDEXES;
}

static int init_key(void)
{
  return InitOnceExecuteOnce(&key_once, create_key, NULL, NULL) && key != TLS_OUT_OF_INDEXES;
}

static sandbox *current(void)
{
  const DWORD error = GetLastError();
  sandbox *session = TlsGetValue(key);

  SetLastError(error);
  return session;
}

static void set_current(sandbox *session)
{
  TlsSetValue(key, session);
}
#else
static pthread_once_t key_once = PTHREAD_ONCE_INIT;
static pthread_key_t key;
static int key_created;

static void create_key(void)
{
  key_created = pthread_key_create(&key, NULL) == 0;
}

static int init_key(void)
{
  return pthread_once(&key_once, create_key) == 0 && key_created;
}

static sandbox *current(void)
{
  return pthread_getspecific(key);
}

static void set_current(sandbox *session)
{
  pthread_setspecific(key, session);
}
#endif

static void leave_module(sandbox *session)
{
  session->in_module = 0;
  atomic_signal_fence(memory_order_seq_cst);
}

void wasm_rt_trap(wasm_rt_trap_t code)
{
  sandbox *session = current();

  if (!session)
    abort();
  leave_module(session);
  session->trap = (uint32_t)code;
  WASM_RT_LONGJMP(session->jump, 1);
}

bool wasm_rt_is_initialized(void)
{
  return true;
}

wasm_rt_memory_t *w2c_env_memory(struct w2c_env *env)
{
  return &env->memory;
}

static void stop(struct w2c_env *env, int reason)
{
  env->stopped = reason;
  wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
}

static void enter_module(sandbox *session)
{
  session->in_module = 1;
  atomic_signal_fence(memory_order_seq_cst);
  if (session->expired)
    stop(&session->env, SANDBOX_DEADLINE);
}

void wasm_rt_allocate_funcref_table(wasm_rt_funcref_table_t *table, uint32_t elements, uint32_t max_elements)
{
  sandbox *session = current();

  leave_module(session);
  table->size = elements;
  table->max_size = max_elements;
  if (!(table->data = calloc(elements, sizeof(*table->data))))
    stop(&session->env, SANDBOX_OUT_OF_MEMORY);
  enter_module(session);
}

void wasm_rt_free_funcref_table(wasm_rt_funcref_table_t *table)
{
  free(table->data);
}

uint64_t sandbox_grow_memory(wasm_rt_memory_t *memory, uint64_t delta)
{
  sandbox *session = current();
  const int beyond_limit = delta > memory->max_pages - memory->pages;
  uint64_t pages;

  leave_module(session);
  pages = wasm_rt_grow_memory(memory, delta);
  if (pages == (uint64_t)-1)
    session->grow_failed = beyond_limit ? SANDBOX_MEMORY_LIMIT : SANDBOX_OUT_OF_MEMORY;
  enter_module(session);
  return pages;
}

void w2c_env_read(struct w2c_env *env, u64 offset, u32 destination, u32 length)
{
  sandbox *session = (sandbox *)env;

  leave_module(session);
  if ((uint64_t)destination + length > env->memory.size || offset > session->size || length > session->size - offset)
    wasm_rt_trap(WASM_RT_TRAP_OOB);
  if (length && (!session->reader || session->reader(session->context, offset, env->memory.data + destination, length)))
    stop(env, SANDBOX_INPUT);
  enter_module(session);
}

#define WASI_EBADF 8
#define WASI_ENOSYS 52

u32 w2c_wasi__snapshot__preview1_clock_time_get(struct w2c_wasi__snapshot__preview1 *wasi, u32 id, u64 precision, u32 time)
{
  (void)wasi;
  (void)id;
  (void)precision;
  (void)time;
  return WASI_ENOSYS;
}

u32 w2c_wasi__snapshot__preview1_fd_close(struct w2c_wasi__snapshot__preview1 *wasi, u32 fd)
{
  (void)wasi;
  (void)fd;
  return WASI_EBADF;
}

u32 w2c_wasi__snapshot__preview1_fd_seek(struct w2c_wasi__snapshot__preview1 *wasi, u32 fd, u64 offset, u32 whence, u32 position)
{
  (void)wasi;
  (void)fd;
  (void)offset;
  (void)whence;
  (void)position;
  return WASI_EBADF;
}

u32 w2c_wasi__snapshot__preview1_fd_write(struct w2c_wasi__snapshot__preview1 *wasi, u32 fd, u32 iovs, u32 count, u32 written)
{
  (void)wasi;
  (void)fd;
  (void)iovs;
  (void)count;
  (void)written;
  return WASI_EBADF;
}

void w2c_wasi__snapshot__preview1_proc_exit(struct w2c_wasi__snapshot__preview1 *wasi, u32 code)
{
  (void)wasi;
  (void)code;
  wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
}

static int allocate_memory(wasm_rt_memory_t *memory, uint64_t initial_pages, uint64_t max_pages)
{
  const size_t initial = (size_t)initial_pages * WASM_DEFAULT_PAGE_SIZE;
#if !WASM_RT_USE_MMAP
  const size_t reserved = initial;
  uint8_t *data = calloc(initial, 1);

  if (!data)
    return 0;
#else
#if WASM_RT_MEMCHECK_GUARD_PAGES
  const size_t reserved = GUARDED_BYTES;
#else
  const size_t reserved = (size_t)max_pages * WASM_DEFAULT_PAGE_SIZE;
#endif
  uint8_t *data;

#ifdef _WIN32
  if (!(data = VirtualAlloc(NULL, reserved, MEM_RESERVE, PAGE_NOACCESS)))
    return 0;
  if (initial && VirtualAlloc(data, initial, MEM_COMMIT, PAGE_READWRITE) != data) {
    VirtualFree(data, 0, MEM_RELEASE);
    return 0;
  }
#else
  if ((data = mmap(NULL, reserved, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)) == MAP_FAILED)
    return 0;
  if (initial && mprotect(data, initial, PROT_READ | PROT_WRITE) != 0) {
    munmap(data, reserved);
    return 0;
  }
#endif
#endif
  memory->data = data;
  memory->data_end = data + reserved;
  memory->page_size = WASM_DEFAULT_PAGE_SIZE;
  memory->pages = initial_pages;
  memory->max_pages = max_pages;
  memory->size = initial;
  memory->is64 = false;
  return 1;
}

static void free_memory(wasm_rt_memory_t *memory)
{
#if !WASM_RT_USE_MMAP
  free(memory->data);
#elif defined(_WIN32)
  VirtualFree(memory->data, 0, MEM_RELEASE);
#else
  munmap(memory->data, (size_t)(memory->data_end - memory->data));
#endif
}

static int in_memory(const sandbox *session, uint64_t address, uint64_t length)
{
  return address <= session->env.memory.size && length <= session->env.memory.size - address;
}

static uint32_t read_u32(const sandbox *session, uint32_t address)
{
  const uint8_t *p = session->env.memory.data + address;

  return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static void set_message(sandbox *session, const char *message)
{
  strncpy(session->message, message, SANDBOX_MESSAGE_SIZE - 1);
  session->message[SANDBOX_MESSAGE_SIZE - 1] = 0;
}

static int copy_guest_text(const sandbox *session, uint32_t address, char *text)
{
  uint64_t n = 0;

  if (address == 0 || !in_memory(session, address, 1))
    return 0;
  while (n < SANDBOX_MESSAGE_SIZE - 1 && address + n < session->env.memory.size && session->env.memory.data[address + n])
    n++;
  memcpy(text, session->env.memory.data + address, n);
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
    snprintf(session->message, SANDBOX_MESSAGE_SIZE, "sandbox trap %u", session->trap);
    break;
  }
  return status;
}

static int decoder_failure(sandbox *session, uint32_t address)
{
  if (session->grow_failed)
    return failure(session, session->grow_failed);
  if (copy_guest_message(session, address))
    return SANDBOX_DECODER;
  return failure(session, SANDBOX_INVALID_OUTPUT);
}

static int trapped(sandbox *session)
{
  if (session->env.stopped)
    return failure(session, session->env.stopped);
  if (session->grow_failed)
    return failure(session, session->grow_failed);
  if (session->instantiated && copy_guest_message(session, session->message_address))
    return SANDBOX_DECODER;
  return failure(session, SANDBOX_TRAP);
}

#ifdef _WIN32
#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

static struct {
  SRWLOCK lock;
  HANDLE changed;
  HANDLE timer;
  sandbox *armed;
  uint64_t wake_ns;
  int started;
} watchdog = {SRWLOCK_INIT, NULL, NULL, NULL, UINT64_MAX, 0};

static INIT_ONCE watchdog_once = INIT_ONCE_STATIC_INIT;

static void lock_watchdog(void)
{
  AcquireSRWLockExclusive(&watchdog.lock);
}

static void unlock_watchdog(void)
{
  ReleaseSRWLockExclusive(&watchdog.lock);
}

static void wake_watchdog(void)
{
  SetEvent(watchdog.changed);
}

static void wait_until(uint64_t ns)
{
  const HANDLE events[2] = {watchdog.changed, watchdog.timer};
  const uint64_t now = sandbox_now_ns(), ms = ns <= now ? 0 : (ns - now) / 1000000u + 1;
  LARGE_INTEGER due;

  if (ns != UINT64_MAX && ns <= now)
    return;
  unlock_watchdog();
  if (ns == UINT64_MAX) {
    WaitForSingleObject(watchdog.changed, INFINITE);
  } else {
    due.QuadPart = -(LONGLONG)((ns - now + 99) / 100);
    if (SetWaitableTimer(watchdog.timer, &due, 0, NULL, NULL, FALSE))
      WaitForMultipleObjects(2, events, FALSE, INFINITE);
    else
      WaitForSingleObject(watchdog.changed, ms < INFINITE ? (DWORD)ms : INFINITE - 1);
  }
  lock_watchdog();
}

static void interrupt(sandbox *session)
{
  CONTEXT context;

  if (SuspendThread(session->thread) == (DWORD)-1)
    return;
  memset(&context, 0, sizeof(context));
  context.ContextFlags = CONTEXT_CONTROL;
  if (GetThreadContext(session->thread, &context) && session->in_module) {
    session->stepping = 1;
    context.EFlags |= 0x100;
    if (!SetThreadContext(session->thread, &context))
      session->stepping = 0;
  }
  ResumeThread(session->thread);
}

static LONG CALLBACK deadline_exception(PEXCEPTION_POINTERS exception)
{
  sandbox *session;

  if (exception->ExceptionRecord->ExceptionCode != EXCEPTION_SINGLE_STEP || !(session = current()) || !session->stepping)
    return EXCEPTION_CONTINUE_SEARCH;
  session->stepping = 0;
  if (session->in_module)
    stop(&session->env, SANDBOX_DEADLINE);
  return EXCEPTION_CONTINUE_EXECUTION;
}

static void watch_deadlines(void);

static DWORD WINAPI watch(LPVOID argument)
{
  (void)argument;
  watch_deadlines();
  return 0;
}

static BOOL CALLBACK start_watchdog(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
  HANDLE thread;

  (void)once;
  (void)parameter;
  (void)context;
  watchdog.changed = CreateEventW(NULL, FALSE, FALSE, NULL);
  watchdog.timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
  if (!watchdog.timer)
    watchdog.timer = CreateWaitableTimerW(NULL, FALSE, NULL);
  if (watchdog.changed && watchdog.timer && AddVectoredExceptionHandler(1, deadline_exception) &&
      (thread = CreateThread(NULL, 0, watch, NULL, 0, NULL))) {
    CloseHandle(thread);
    watchdog.started = 1;
  }
  return TRUE;
}

static int run_watchdog(void)
{
  return InitOnceExecuteOnce(&watchdog_once, start_watchdog, NULL, NULL) && watchdog.started;
}

static int hold_thread(sandbox *session)
{
  session->stepping = 0;
  session->thread = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_SET_CONTEXT, FALSE, GetCurrentThreadId());
  return session->thread != NULL;
}

static void release_thread(sandbox *session)
{
  CloseHandle(session->thread);
}
#else
static struct {
  pthread_mutex_t lock;
#ifdef __APPLE__
  int queue;
#else
  pthread_cond_t changed;
#endif
  sandbox *armed;
  uint64_t wake_ns;
  int started;
} watchdog = {.lock = PTHREAD_MUTEX_INITIALIZER, .wake_ns = UINT64_MAX};

static pthread_once_t watchdog_once = PTHREAD_ONCE_INIT;

static struct sigaction previous_deadline;

static void lock_watchdog(void)
{
  pthread_mutex_lock(&watchdog.lock);
}

static void unlock_watchdog(void)
{
  pthread_mutex_unlock(&watchdog.lock);
}

#ifdef __APPLE__
static int prepare_wait(void)
{
  struct kevent wake;

  EV_SET(&wake, 0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
  return (watchdog.queue = kqueue()) >= 0 && kevent(watchdog.queue, &wake, 1, NULL, 0, NULL) == 0;
}

static void wake_watchdog(void)
{
  struct kevent wake;

  EV_SET(&wake, 0, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
  kevent(watchdog.queue, &wake, 1, NULL, 0, NULL);
}

static void wait_until(uint64_t ns)
{
  const uint64_t now = sandbox_now_ns();
  struct kevent timer, event;

  if (ns != UINT64_MAX && ns <= now)
    return;
  EV_SET(&timer, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL, (intptr_t)(ns - now), NULL);
  unlock_watchdog();
  kevent(watchdog.queue, &timer, ns == UINT64_MAX ? 0 : 1, &event, 1, NULL);
  lock_watchdog();
}
#else
static int prepare_wait(void)
{
  pthread_condattr_t condition;
  int ready;

  if (pthread_condattr_init(&condition) != 0)
    return 0;
  ready = pthread_condattr_setclock(&condition, CLOCK_MONOTONIC) == 0 && pthread_cond_init(&watchdog.changed, &condition) == 0;
  pthread_condattr_destroy(&condition);
  return ready;
}

static void wake_watchdog(void)
{
  pthread_cond_signal(&watchdog.changed);
}

static void wait_until(uint64_t ns)
{
  struct timespec t;

  if (ns == UINT64_MAX) {
    pthread_cond_wait(&watchdog.changed, &watchdog.lock);
    return;
  }
  t.tv_sec = (time_t)(ns / 1000000000u);
  t.tv_nsec = (long)(ns % 1000000000u);
  pthread_cond_timedwait(&watchdog.changed, &watchdog.lock, &t);
}
#endif

static void interrupt(sandbox *session)
{
  pthread_kill(session->thread, DEADLINE_SIGNAL);
}

static void chain(const struct sigaction *previous, int signal, siginfo_t *info, void *context)
{
  if (previous->sa_handler == SIG_DFL || previous->sa_handler == SIG_IGN)
    return;
  if (previous->sa_flags & SA_SIGINFO)
    previous->sa_sigaction(signal, info, context);
  else
    previous->sa_handler(signal);
}

static void deadline_signal(int signal, siginfo_t *info, void *context)
{
  sandbox *session = current();

  if (!session || !session->expired) {
    TRACE("signal trace: chained at %llu on thread %p, session %p, expired %d, in_module %d, si_code %d, si_pid %d, pid %d\n",
          (unsigned long long)sandbox_now_ns(), (void *)pthread_self(), (void *)session, session ? (int)session->expired : -1,
          session ? (int)session->in_module : -1, info ? info->si_code : -1, info ? (int)info->si_pid : -1, (int)getpid());
    chain(&previous_deadline, signal, info, context);
  } else if (session->in_module)
    stop(&session->env, SANDBOX_DEADLINE);
}

static void watch_deadlines(void);

static void *watch(void *argument)
{
  (void)argument;
  watch_deadlines();
  return NULL;
}

static void start_watchdog(void)
{
  pthread_attr_t attributes;
  struct sigaction action;
  sigset_t all, mask;
  pthread_t thread;

  memset(&action, 0, sizeof(action));
  action.sa_sigaction = deadline_signal;
  action.sa_flags = SA_SIGINFO | SA_RESTART;
  sigemptyset(&action.sa_mask);
  if (!prepare_wait() || sigaction(DEADLINE_SIGNAL, &action, &previous_deadline) != 0 || pthread_attr_init(&attributes) != 0)
    return;
#ifdef __APPLE__
  pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE, 0);
#endif
  sigfillset(&all);
  pthread_sigmask(SIG_SETMASK, &all, &mask);
  watchdog.started = pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED) == 0 && pthread_create(&thread, &attributes, watch, NULL) == 0;
  pthread_sigmask(SIG_SETMASK, &mask, NULL);
  pthread_attr_destroy(&attributes);
}

static int run_watchdog(void)
{
  return pthread_once(&watchdog_once, start_watchdog) == 0 && watchdog.started;
}

#if defined(__ANDROID__) && !defined(__LP64__)
static int hold_thread(sandbox *session)
{
  const uint64_t signals = 1ull << (DEADLINE_SIGNAL - 1) | 1ull << (SIGSEGV - 1) | 1ull << (SIGBUS - 1);

  session->thread = pthread_self();
  return syscall(__NR_rt_sigprocmask, SIG_UNBLOCK, &signals, &session->mask, sizeof(signals)) == 0;
}

static void release_thread(sandbox *session)
{
  syscall(__NR_rt_sigprocmask, SIG_SETMASK, &session->mask, NULL, sizeof(session->mask));
}
#else
static int hold_thread(sandbox *session)
{
  sigset_t signals;

  session->thread = pthread_self();
  sigemptyset(&signals);
  sigaddset(&signals, DEADLINE_SIGNAL);
  sigaddset(&signals, SIGSEGV);
  sigaddset(&signals, SIGBUS);
  if (pthread_sigmask(SIG_UNBLOCK, &signals, &session->mask) != 0)
    return 0;
  if (sigismember(&session->mask, DEADLINE_SIGNAL))
    TRACE("signal trace: blocked before the call at %llu on thread %p, session %p\n", (unsigned long long)sandbox_now_ns(), (void *)pthread_self(),
          (void *)session);
  return 1;
}

static void release_thread(sandbox *session)
{
  sigset_t current_mask;

  pthread_sigmask(SIG_SETMASK, NULL, &current_mask);
  if (sigismember(&current_mask, DEADLINE_SIGNAL))
    TRACE("signal trace: blocked at the end of the call at %llu on thread %p, session %p\n", (unsigned long long)sandbox_now_ns(),
          (void *)pthread_self(), (void *)session);
  pthread_sigmask(SIG_SETMASK, &session->mask, NULL);
}
#endif
#endif

#if !WASM_RT_MEMCHECK_GUARD_PAGES
static int handle_faults(void)
{
  return 1;
}
#elif defined(_WIN32)
static INIT_ONCE faults_once = INIT_ONCE_STATIC_INIT;
static int faults_handled;

static LONG CALLBACK fault_exception(PEXCEPTION_POINTERS exception)
{
  const EXCEPTION_RECORD *record = exception->ExceptionRecord;
  const uint8_t *address;
  sandbox *session;

  if (record->ExceptionCode != EXCEPTION_ACCESS_VIOLATION || record->NumberParameters < 2)
    return EXCEPTION_CONTINUE_SEARCH;
  session = current();
  address = (const uint8_t *)record->ExceptionInformation[1];
  if (session && session->in_module && address >= session->env.memory.data && address < session->env.memory.data_end)
    wasm_rt_trap(WASM_RT_TRAP_OOB);
  return EXCEPTION_CONTINUE_SEARCH;
}

static BOOL CALLBACK install_fault_handler(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
  (void)once;
  (void)parameter;
  (void)context;
  faults_handled = AddVectoredExceptionHandler(1, fault_exception) != NULL;
  return TRUE;
}

static int handle_faults(void)
{
  return InitOnceExecuteOnce(&faults_once, install_fault_handler, NULL, NULL) && faults_handled;
}
#else
static pthread_once_t faults_once = PTHREAD_ONCE_INIT;
static struct sigaction previous_segv, previous_bus;
static int faults_handled;

static void fault_signal(int signal, siginfo_t *info, void *context)
{
  const struct sigaction *previous = signal == SIGBUS ? &previous_bus : &previous_segv;
  const uint8_t *address = info->si_addr;
  sandbox *session = current();
  struct sigaction fallback;

  if (session && session->in_module && address >= session->env.memory.data && address < session->env.memory.data_end)
    wasm_rt_trap(WASM_RT_TRAP_OOB);
  if (previous->sa_handler != SIG_DFL && previous->sa_handler != SIG_IGN) {
    chain(previous, signal, info, context);
    return;
  }
  memset(&fallback, 0, sizeof(fallback));
  fallback.sa_handler = SIG_DFL;
  sigemptyset(&fallback.sa_mask);
  sigaction(signal, &fallback, NULL);
}

static int install_fault_signal(int signal, struct sigaction *previous)
{
  struct sigaction action;

  if (sigaction(signal, NULL, previous) != 0)
    return 0;
  memset(&action, 0, sizeof(action));
  action.sa_sigaction = fault_signal;
  action.sa_flags = SA_SIGINFO | (previous->sa_flags & SA_ONSTACK);
  sigemptyset(&action.sa_mask);
  return sigaction(signal, &action, NULL) == 0;
}

static void install_fault_handlers(void)
{
  faults_handled = install_fault_signal(SIGSEGV, &previous_segv) && install_fault_signal(SIGBUS, &previous_bus);
}

static int handle_faults(void)
{
  return pthread_once(&faults_once, install_fault_handlers) == 0 && faults_handled;
}
#endif

static void watch_deadlines(void)
{
  sandbox *session;
  uint64_t now, next;

  lock_watchdog();
  for (;;) {
    now = sandbox_now_ns();
    next = UINT64_MAX;
    for (session = watchdog.armed; session; session = session->next_armed) {
      if (session->interrupt_ns <= now) {
        session->expired = 1;
        interrupt(session);
        TRACE("signal trace: sent at %llu to thread %p for session %p, %lld ns after its deadline\n", (unsigned long long)now,
              (void *)session->thread, (void *)session, (long long)(now - session->env.deadline_ns));
        session->interrupt_ns = now + INTERRUPT_INTERVAL_NS;
      }
      if (session->interrupt_ns < next)
        next = session->interrupt_ns;
    }
#ifdef SANDBOX_SIGNAL_TRACE
    {
      static int reported;
      sigset_t watchdog_mask;

      pthread_sigmask(SIG_SETMASK, NULL, &watchdog_mask);
      if (!reported && !sigismember(&watchdog_mask, DEADLINE_SIGNAL)) {
        reported = 1;
        TRACE("signal trace: the watchdog thread has the deadline signal unblocked at %llu\n", (unsigned long long)sandbox_now_ns());
      }
    }
#endif
    watchdog.wake_ns = next;
    wait_until(next);
  }
}

static int arm(sandbox *session)
{
  session->expired = 0;
  if (!hold_thread(session))
    return 0;
  if (!session->env.deadline_ns)
    return 1;
  if (!run_watchdog()) {
    release_thread(session);
    return 0;
  }
  session->interrupt_ns = session->env.deadline_ns;
  lock_watchdog();
  session->next_armed = watchdog.armed;
  watchdog.armed = session;
  if (session->interrupt_ns < watchdog.wake_ns)
    wake_watchdog();
  unlock_watchdog();
  return 1;
}

static void disarm(sandbox *session)
{
  sandbox **armed;

  if (session->env.deadline_ns) {
    lock_watchdog();
    for (armed = &watchdog.armed; *armed != session; armed = &(*armed)->next_armed)
      ;
    *armed = session->next_armed;
    unlock_watchdog();
  }
  release_thread(session);
  if (session->expired)
    TRACE("signal trace: released at %llu on thread %p, session %p\n", (unsigned long long)sandbox_now_ns(), (void *)pthread_self(),
          (void *)session);
}

static int guarded(sandbox *session, Call call, void *argument)
{
  sandbox *previous = current();
  int status = 0;

  set_current(session);
  session->grow_failed = 0;
  if (session->message_address != 0 && in_memory(session, session->message_address, 1))
    session->env.memory.data[session->message_address] = 0;
  if (!arm(session)) {
    set_current(previous);
    return failure(session, SANDBOX_OUT_OF_MEMORY);
  }
  session->jump.initialized = true;
  if (WASM_RT_SETJMP_TRAP_SETBUF(session->jump.buffer) == 0) {
    enter_module(session);
    call(session, argument);
    leave_module(session);
  } else {
    status = trapped(session);
  }
  session->jump.initialized = false;
  disarm(session);
  set_current(previous);
  return status;
}

static void instantiate(sandbox *session, void *argument)
{
  (void)argument;
  session->instantiated = 1;
  wasm2c_image_instantiate(&session->instance, &session->env, &session->wasi);
  w2c_image_0x5Finitialize(&session->instance);
  session->message_address = w2c_image_error(&session->instance);
}

static int start(const sandbox_limits *limits, size_t size, sandbox **result)
{
  const uint64_t max_pages = limits->memory_limit / WASM_DEFAULT_PAGE_SIZE;
  sandbox *session;

  *result = NULL;
  if (size > UINT32_MAX || max_pages < wasm2c_image_min_env_memory || max_pages > wasm2c_image_max_env_memory || limits->memory_limit > PTRDIFF_MAX)
    return SANDBOX_INVALID_ARGUMENT;
  if (!init_key() || !handle_faults() || !(session = calloc(1, sizeof(*session))))
    return SANDBOX_OUT_OF_MEMORY;
  *result = session;
  session->env.deadline_ns = limits->deadline_ns;
  session->memory_mb = (uint32_t)(limits->memory_limit >> 20);
  session->size = (uint32_t)size;
  if (!allocate_memory(&session->env.memory, wasm2c_image_min_env_memory, max_pages))
    return failure(session, SANDBOX_OUT_OF_MEMORY);
  session->memory_allocated = 1;
  return guarded(session, instantiate, NULL);
}

typedef struct {
  uint32_t header;
} Probe;

static void probe(sandbox *session, void *argument)
{
  Probe *call = argument;

  call->header = w2c_image_probe(&session->instance, session->size);
}

static int read_header(sandbox *session, uint32_t address, sandbox_header *header)
{
  uint32_t message;

  if (!in_memory(session, address, HEADER_SIZE))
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

  call->output = w2c_image_decode(&session->instance, session->size, call->width, call->height, session->memory_mb);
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

static int guest_bytes(const sandbox *session, uint32_t address, uint64_t size, uint64_t limit, const uint8_t **bytes)
{
  *bytes = NULL;
  if (address == 0 && size == 0)
    return 1;
  if (size > limit || !in_memory(session, address, size))
    return 0;
  *bytes = session->env.memory.data + address;
  return 1;
}

static int read_output(sandbox *session, uint32_t address, uint32_t width, uint32_t height, sandbox_image *image)
{
  uint32_t message, layout, channels;

  if (!in_memory(session, address, OUTPUT_SIZE))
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

int sandbox_decode(sandbox *session, uint32_t width, uint32_t height, sandbox_image *image)
{
  Decode call = {width, height, 0};
  int status;

  memset(image, 0, sizeof(*image));
  if (!session->probed || width < 1 || width > session->header.width || height < 1 || height > session->header.height)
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

  call->record = w2c_image_prepare(&session->instance, session->size, call->max_side, call->options, session->memory_mb, call->count,
                                   r[0].request, r[0].max_size, call->count > 1 ? r[1].request : 0, call->count > 1 ? r[1].max_size : 0);
}

static int read_prepared(sandbox *session, uint32_t address, const Prepare *call, sandbox_prepared *prepared)
{
  uint32_t message, i, at, format, size;

  if (!in_memory(session, address, PREPARED_SIZE))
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
                    sandbox_prepared *prepared)
{
  Prepare call = {max_side, options, count, requests, 0};
  int status;

  if (count < 1 || count > SANDBOX_MAX_PREPARED)
    return failure(session, SANDBOX_INVALID_ARGUMENT);
  memset(prepared, 0, sizeof(*prepared) * count);
  if (!session->probed || max_side < 1 || max_side > MAX_SIDE || (options & ~(uint32_t)(PREPARE_SQUARE | PREPARE_FITTED)))
    return failure(session, SANDBOX_INVALID_ARGUMENT);
  session->env.deadline_ns = deadline_ns;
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

  call->record = w2c_image_start(&session->instance, session->size, call->width, call->height, session->memory_mb, call->playback);
}

static int read_start(sandbox *session, uint32_t address, sandbox_frames *frames)
{
  uint32_t message, alpha;

  if (!in_memory(session, address, START_SIZE))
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

int sandbox_start(sandbox *session, uint32_t width, uint32_t height, uint32_t playback, uint64_t deadline_ns, sandbox_frames *frames)
{
  Start call = {width, height, playback, 0};
  int status;

  memset(frames, 0, sizeof(*frames));
  if (session->frames_failure)
    return session->frames_failure;
  if (!session->probed || session->frame_width != 0 || width < 1 || width > session->header.width || height < 1 || height > session->header.height ||
      playback > PLAYBACK_ANIMATION)
    return stop_frames(session, failure(session, SANDBOX_INVALID_ARGUMENT));
  if ((uint64_t)width * height > MAX_OUTPUT_PIXELS)
    return stop_frames(session, failure(session, SANDBOX_MEMORY_LIMIT));
  session->env.deadline_ns = deadline_ns;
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

  call->record = w2c_image_next(&session->instance, call->restart);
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

  if (!in_memory(session, address, FRAME_SIZE))
    return failure(session, SANDBOX_INVALID_OUTPUT);
  message = read_u32(session, address);
  if (message != 0)
    return decoder_failure(session, message);
  source = read_u32(session, address + 12);
  milliseconds = read_u32(session, address + 16);
  if (read_u32(session, address + 4) != width || read_u32(session, address + 8) != height || !in_memory(session, source, (uint64_t)row * height) ||
      milliseconds > MAX_DURATION_MS)
    return failure(session, SANDBOX_INVALID_OUTPUT);
  for (y = 0; y < height; y++)
    copy_row(pixels + y * row_bytes, session->env.memory.data + source + y * row, width, order);
  *duration = milliseconds;
  return 0;
}

int sandbox_next(sandbox *session, uint64_t deadline_ns, uint32_t order, uint8_t *pixels, size_t row_bytes, uint32_t *duration)
{
  Next call = {session->restart, 0};
  int status;

  *duration = 0;
  if (session->frames_failure)
    return session->frames_failure;
  if (session->frame_width == 0 || order > PIXELS_BGRA || !pixels || row_bytes < (size_t)session->frame_width * 4 ||
      row_bytes > SIZE_MAX / session->frame_height)
    return stop_frames(session, failure(session, SANDBOX_INVALID_ARGUMENT));
  session->env.deadline_ns = deadline_ns;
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
  if (session->instantiated)
    wasm2c_image_free(&session->instance);
  if (session->memory_allocated)
    free_memory(&session->env.memory);
  free(session);
}

const char *sandbox_message(const sandbox *session)
{
  return session->message;
}

uint64_t sandbox_memory_bytes(const sandbox *session)
{
  return session->env.memory.size;
}

typedef struct {
  uint32_t argument, value;
} Test;

static void load(sandbox *session, void *argument)
{
  Test *call = argument;

  call->value = w2c_image_load(&session->instance, call->argument);
}

static void spin(sandbox *session, void *argument)
{
  (void)argument;
  w2c_image_spin(&session->instance);
}

static void tree(sandbox *session, void *argument)
{
  Test *call = argument;

  call->value = w2c_image_tree(&session->instance, call->argument);
}

static void grow(sandbox *session, void *argument)
{
  Test *call = argument;

  call->value = w2c_image_grow(&session->instance, call->argument);
}

typedef struct {
  uint32_t address, length, format, width, height;
  const uint8_t *data;
  sandbox_header header;
  int status;
} Placed;

static void place(sandbox *session, const Placed *placed)
{
  if (placed->length && in_memory(session, placed->address, placed->length))
    memcpy(session->env.memory.data + placed->address, placed->data, placed->length);
}

static void read_placed_header(sandbox *session, void *argument)
{
  Placed *placed = argument;

  place(session, placed);
  placed->status = read_header(session, placed->address, &placed->header);
}

static void read_placed_output(sandbox *session, void *argument)
{
  Placed *placed = argument;
  sandbox_image image = {0};

  place(session, placed);
  session->header.format = placed->format;
  placed->status = read_output(session, placed->address, placed->width, placed->height, &image);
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
  int status = run_test(limits, 0, load, &test, message);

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

int sandbox_trap_after_failures(const sandbox_limits *limits, const uint8_t *data, size_t size, char *message)
{
  Probe probing = {0};
  Test growth = {0, 0}, beyond = {UINT32_MAX, 0};
  sandbox *session;
  int status = start(limits, size, &session);

  message[0] = 0;
  if (session) {
    session->reader = read_memory;
    session->context = (void *)data;
  }
  if (status == 0 && (status = guarded(session, probe, &probing)) == 0 && (status = guarded(session, grow, &growth)) == 0)
    status = guarded(session, load, &beyond);
  if (session)
    memcpy(message, session->message, SANDBOX_MESSAGE_SIZE);
  sandbox_close(session);
  return status;
}

int sandbox_read_header(const sandbox_limits *limits, uint32_t address, const uint8_t *data, uint32_t length, sandbox_header *header, char *message)
{
  Placed placed = {.address = address, .length = length, .data = data};
  int status = run_test(limits, 0, read_placed_header, &placed, message);

  *header = placed.header;
  return status ? status : placed.status;
}

int sandbox_read_output(const sandbox_limits *limits, uint32_t size, uint32_t format, uint32_t width, uint32_t height, uint32_t address,
                        const uint8_t *data, uint32_t length, char *message)
{
  Placed placed = {.address = address, .length = length, .format = format, .width = width, .height = height, .data = data};
  int status = run_test(limits, size, read_placed_output, &placed, message);

  return status ? status : placed.status;
}

static void read_placed_start(sandbox *session, void *argument)
{
  Placed *placed = argument;
  sandbox_frames frames = {0};

  place(session, placed);
  placed->status = read_start(session, placed->address, &frames);
}

int sandbox_read_start(const sandbox_limits *limits, uint32_t size, uint32_t address, const uint8_t *data, uint32_t length, char *message)
{
  Placed placed = {.address = address, .length = length, .data = data};
  int status = run_test(limits, size, read_placed_start, &placed, message);

  return status ? status : placed.status;
}

static void read_placed_frame(sandbox *session, void *argument)
{
  Placed *placed = argument;
  uint8_t *pixels;
  uint32_t duration;

  leave_module(session);
  pixels = malloc((size_t)placed->width * placed->height * 4 + 1);
  place(session, placed);
  session->frame_width = placed->width;
  session->frame_height = placed->height;
  placed->status = pixels ? read_frame(session, placed->address, placed->format, pixels, (size_t)placed->width * 4, &duration) : SANDBOX_OUT_OF_MEMORY;
  free(pixels);
  enter_module(session);
}

int sandbox_read_frame(const sandbox_limits *limits, uint32_t width, uint32_t height, uint32_t address, const uint8_t *data, uint32_t length,
                       char *message)
{
  Placed placed = {.address = address, .length = length, .format = PIXELS_BGRA, .width = width, .height = height, .data = data};
  int status = run_test(limits, 0, read_placed_frame, &placed, message);

  return status ? status : placed.status;
}
