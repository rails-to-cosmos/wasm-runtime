/* Wasmtime backend for wasm-runtime.el. */

#define _POSIX_C_SOURCE 200809L
#ifdef _WIN32
struct emacs_runtime;
__declspec(dllexport) int emacs_module_init(struct emacs_runtime*);
#endif
#include <emacs-module.h>
#include <limits.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wasmtime.h>

#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
// bcrypt.h uses Windows types declared by windows.h.
#include <bcrypt.h>
#define WASM_MODULE_EXPORT __declspec(dllexport)
#else
#include <errno.h>
#include <pthread.h>
#include <sys/random.h>
#define WASM_MODULE_EXPORT
#endif

#if WASMTIME_VERSION_MAJOR != 51 || WASMTIME_VERSION_MINOR != 0 || \
    WASMTIME_VERSION_PATCH != 0
#error "Build wasm-runtime against the Wasmtime 51.0.0 C API"
#endif
#ifndef WASMTIME_FEATURE_WAT
#error "Build wasm-runtime with the Wasmtime C API's WAT feature enabled"
#endif

WASM_MODULE_EXPORT int plugin_is_GPL_compatible;

enum {
  BYTE_LIMIT = 16 * 1024 * 1024,
  FUEL_LIMIT = 10000000,
  CACHE_ENTRY_LIMIT = 32,
  CACHE_BYTE_LIMIT = 32 * 1024 * 1024
};

typedef struct {
  uint8_t* bytes;
  size_t size;
  size_t cost;
  wasmtime_module_t* module;
} CachedModule;

// The Emacs thread owns the cache and creates the process-lifetime engine.
// Watchdogs only advance the shared engine's epoch.
static wasm_engine_t* engine;
static CachedModule module_cache[CACHE_ENTRY_LIMIT];
static size_t cache_count;
static size_t cache_bytes;
static uint32_t cache_hits;
static uint32_t cache_misses;

typedef struct {
  char text[1024];
  bool timeout;
} Failure;

typedef struct {
#ifdef _WIN32
  CRITICAL_SECTION lock;
  CONDITION_VARIABLE wake;
  HANDLE thread;
#else
  pthread_mutex_t lock;
  pthread_cond_t wake;
  pthread_t thread;
#endif
  bool started;
  bool stopping;
} Worker;

typedef struct {
  Worker worker;
  bool armed;
  struct timespec wake_at;
} Watchdog;

typedef struct ExternToken {
  int64_t value;
  wasmtime_externref_t root;
  struct ExternToken* next;
} ExternToken;

// Cores and active jobs retain a store. Wasmtime owns its instances.
typedef struct Job Job;
typedef struct {
  wasmtime_store_t* store;
  wasmtime_context_t* context;
  Watchdog timer;
  struct timespec deadline;
  ExternToken* externrefs;
  size_t memory_limit;
  atomic_size_t references;
  atomic_bool busy;
  atomic_bool cancelled;
  // Terminal handoff publishes poisoned before clearing busy.
  bool poisoned;
  Job* job;
} Store;

typedef struct {
  Store* owner;
  wasmtime_instance_t instance;
  void* initializer;
  size_t handles;
} Core;

typedef struct {
  Core* origin;
  wasmtime_func_t function;
} FuncRef;

static intmax_t live_cores;

static void CancelCoreJob(Core* guest);

static bool StoreUnavailable(const Store* owner) {
  return atomic_load(&owner->busy) || owner->poisoned;
}

static bool Pending(emacs_env* env) {
  return env->non_local_exit_check(env) != emacs_funcall_exit_return;
}

static emacs_value SignalFailure(emacs_env* env, const Failure* problem) {
  if (!Pending(env)) {
    emacs_value text =
        env->make_string(env, problem->text, (ptrdiff_t)strlen(problem->text));
    emacs_value list = env->funcall(env, env->intern(env, "list"), 1, &text);
    env->non_local_exit_signal(
        env,
        env->intern(env, problem->timeout ? "wasm-runtime-timeout"
                                          : "wasm-runtime-error"),
        list);
  }
  return NULL;
}

static void SetFailure(Failure* problem, const char* message) {
  snprintf(problem->text, sizeof(problem->text), "%s", message);
}

static emacs_value Fail(emacs_env* env, const char* message) {
  Failure problem = {0};
  SetFailure(&problem, message);
  return SignalFailure(env, &problem);
}

static void CaptureFailure(Failure* problem, wasmtime_error_t* error,
                           wasm_trap_t* trap) {
  wasm_byte_vec_t detail;
  if (error) {
    wasmtime_error_message(error, &detail);
    wasmtime_error_delete(error);
  } else {
    wasmtime_trap_code_t code;
    problem->timeout = wasmtime_trap_code(trap, &code) &&
                       (code == WASMTIME_TRAP_CODE_INTERRUPT ||
                        code == WASMTIME_TRAP_CODE_OUT_OF_FUEL);
    wasm_trap_message(trap, &detail);
    wasm_trap_delete(trap);
  }
  size_t length = detail.size;
  if (length >= sizeof(problem->text)) {
    length = sizeof(problem->text) - 1;
    while (length && ((unsigned char)detail.data[length] & 0xc0) == 0x80)
      length--;
  }
  if (length) memcpy(problem->text, detail.data, length);
  problem->text[length] = '\0';
  wasm_byte_vec_delete(&detail);
}

static struct timespec MonotonicNow(void) {
#ifdef _WIN32
  LARGE_INTEGER count, frequency;
  QueryPerformanceCounter(&count);
  QueryPerformanceFrequency(&frequency);
  return (struct timespec){
      .tv_sec = (time_t)(count.QuadPart / frequency.QuadPart),
      .tv_nsec = (long)((double)(count.QuadPart % frequency.QuadPart) /
                        (double)frequency.QuadPart * 1000000000.0)};
#else
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return now;
#endif
}

static struct timespec MakeDeadline(double timeout) {
  struct timespec until = MonotonicNow();
  time_t seconds = (time_t)timeout;
  until.tv_sec += seconds;
  until.tv_nsec += (long)((timeout - (double)seconds) * 1000000000.0);
  if (until.tv_nsec >= 1000000000L) {
    until.tv_nsec -= 1000000000L;
    until.tv_sec++;
  }
  return until;
}

static bool Expired(struct timespec until) {
  struct timespec now = MonotonicNow();
  return now.tv_sec > until.tv_sec ||
         (now.tv_sec == until.tv_sec && now.tv_nsec >= until.tv_nsec);
}

static bool CheckDeadline(struct timespec until, Failure* problem) {
  if (!Expired(until)) return true;
  *problem = (Failure){.text = "WebAssembly deadline expired", .timeout = true};
  return false;
}

#if defined(__APPLE__) || defined(_WIN32)
static struct timespec Remaining(struct timespec until) {
  struct timespec now = MonotonicNow();
  struct timespec remaining = {.tv_sec = until.tv_sec - now.tv_sec,
                               .tv_nsec = until.tv_nsec - now.tv_nsec};
  if (remaining.tv_nsec < 0) {
    remaining.tv_sec--;
    remaining.tv_nsec += 1000000000L;
  }
  return remaining;
}
#endif

static void LockWorker(Worker* worker) {
#ifdef _WIN32
  EnterCriticalSection(&worker->lock);
#else
  pthread_mutex_lock(&worker->lock);
#endif
}

static void UnlockWorker(Worker* worker) {
#ifdef _WIN32
  LeaveCriticalSection(&worker->lock);
#else
  pthread_mutex_unlock(&worker->lock);
#endif
}

static void WakeWorker(Worker* worker) {
#ifdef _WIN32
  WakeConditionVariable(&worker->wake);
#else
  pthread_cond_signal(&worker->wake);
#endif
}

static void WaitForWake(Worker* worker, Worker* mutex) {
#ifdef _WIN32
  SleepConditionVariableCS(&worker->wake, &mutex->lock, INFINITE);
#else
  pthread_cond_wait(&worker->wake, &mutex->lock);
#endif
}

static bool WaitUntil(Watchdog* timer) {
#ifdef _WIN32
  struct timespec remaining = Remaining(timer->wake_at);
  if (remaining.tv_sec < 0) return true;
  uint64_t millis = (uint64_t)remaining.tv_sec * 1000 +
                    (uint64_t)(remaining.tv_nsec + 999999) / 1000000;
  DWORD wait = millis >= INFINITE ? INFINITE - 1 : (DWORD)millis;
  return !SleepConditionVariableCS(&timer->worker.wake, &timer->worker.lock,
                                   wait) &&
         GetLastError() == ERROR_TIMEOUT;
#else
#ifdef __APPLE__
  struct timespec remaining = Remaining(timer->wake_at);
  return remaining.tv_sec < 0 ||
         pthread_cond_timedwait_relative_np(
             &timer->worker.wake, &timer->worker.lock, &remaining) == ETIMEDOUT;
#else
  return pthread_cond_timedwait(&timer->worker.wake, &timer->worker.lock,
                                &timer->wake_at) == ETIMEDOUT;
#endif
#endif
}

#ifdef _WIN32
static DWORD WINAPI WatchDeadline(void* data) {
#else
static void* WatchDeadline(void* data) {
#endif
  Watchdog* timer = data;
  LockWorker(&timer->worker);
  while (!timer->worker.stopping) {
    if (!timer->armed) {
      WaitForWake(&timer->worker, &timer->worker);
    } else if (WaitUntil(timer) && timer->armed && Expired(timer->wake_at)) {
      wasmtime_engine_increment_epoch(engine);
      // A store resuming after a foreign wake can reset its relative
      // deadline just after our increment. Keep waking until disarmed.
      timer->wake_at = MakeDeadline(0.001);
    }
  }
  UnlockWorker(&timer->worker);
  return 0;
}

#ifdef _WIN32
typedef DWORD(WINAPI* WorkerEntry)(void*);
#else
typedef void* (*WorkerEntry)(void*);
#endif

static bool StartWorker(Worker* worker, WorkerEntry entry, void* data) {
  worker->stopping = false;
#ifdef _WIN32
  if (!InitializeCriticalSectionEx(&worker->lock, 0, 0)) return false;
  InitializeConditionVariable(&worker->wake);
  worker->thread = CreateThread(NULL, 0, entry, data, 0, NULL);
  if (!worker->thread) {
    DeleteCriticalSection(&worker->lock);
    return false;
  }
#else
  pthread_condattr_t attributes;
  if (pthread_condattr_init(&attributes) != 0) return false;
#ifndef __APPLE__
  if (pthread_condattr_setclock(&attributes, CLOCK_MONOTONIC) != 0) {
    pthread_condattr_destroy(&attributes);
    return false;
  }
#endif
  int status = pthread_cond_init(&worker->wake, &attributes);
  pthread_condattr_destroy(&attributes);
  if (status != 0) return false;
  if (pthread_mutex_init(&worker->lock, NULL) != 0) {
    pthread_cond_destroy(&worker->wake);
    return false;
  }
  if (pthread_create(&worker->thread, NULL, entry, data) != 0) {
    pthread_mutex_destroy(&worker->lock);
    pthread_cond_destroy(&worker->wake);
    return false;
  }
#endif
  worker->started = true;
  return true;
}

static void JoinWorker(Worker* worker) {
#ifdef _WIN32
  WaitForSingleObject(worker->thread, INFINITE);
  CloseHandle(worker->thread);
  DeleteCriticalSection(&worker->lock);
#else
  pthread_join(worker->thread, NULL);
  pthread_cond_destroy(&worker->wake);
  pthread_mutex_destroy(&worker->lock);
#endif
  worker->started = false;
}

static void StopWorker(Worker* worker) {
  if (!worker->started) return;
  LockWorker(worker);
  worker->stopping = true;
  WakeWorker(worker);
  UnlockWorker(worker);
  JoinWorker(worker);
}

static wasmtime_error_t* CheckEpochDeadline(
    const wasmtime_context_t* context, void* data, uint64_t* delta,
    wasmtime_update_deadline_kind_t* kind) {
  (void)context;
  Store* owner = data;
  if (atomic_load(&owner->cancelled))
    return wasmtime_error_new("WebAssembly job cancelled");
  if (Expired(owner->deadline))
    return wasmtime_error_new("WebAssembly deadline expired");
  *delta = 1;
  *kind = WASMTIME_UPDATE_DEADLINE_CONTINUE;
  return NULL;
}

static bool BeginExecution(Store* owner, struct timespec until,
                           Failure* problem) {
  if (!CheckDeadline(until, problem)) return false;
  wasmtime_error_t* error =
      wasmtime_context_set_fuel(owner->context, FUEL_LIMIT);
  if (error) {
    CaptureFailure(problem, error, NULL);
    return false;
  }
  owner->deadline = until;
  Watchdog* timer = &owner->timer;
  LockWorker(&timer->worker);
  wasmtime_context_set_epoch_deadline(owner->context, 1);
  timer->wake_at = atomic_load(&owner->cancelled) ? MakeDeadline(0) : until;
  timer->armed = true;
  WakeWorker(&timer->worker);
  UnlockWorker(&timer->worker);
  return true;
}

static bool EndExecution(Store* owner, bool success, Failure* problem) {
  Watchdog* timer = &owner->timer;
  LockWorker(&timer->worker);
  timer->armed = false;
  WakeWorker(&timer->worker);
  UnlockWorker(&timer->worker);
  return CheckDeadline(owner->deadline, problem) && success;
}

static void ReleaseStore(Store* owner) {
  if (atomic_fetch_sub(&owner->references, 1) != 1) return;
  StopWorker(&owner->timer.worker);
  for (ExternToken* token = owner->externrefs; token; token = token->next)
    wasmtime_externref_unroot(&token->root);
  if (owner->store) wasmtime_store_delete(owner->store);
  while (owner->externrefs) {
    ExternToken* token = owner->externrefs;
    owner->externrefs = token->next;
    free(token);
  }
  free(owner);
}

static void CloseCore(Core* guest) {
  if (!guest->owner) return;
  if (atomic_load(&guest->owner->busy)) CancelCoreJob(guest);
  ReleaseStore(guest->owner);
  guest->owner = NULL;
  live_cores--;
}

static void ReleaseCoreHandle(Core* guest) {
  if (--guest->handles == 0) free(guest);
}

static void FinalizeCore(void* pointer) {
  Core* guest = pointer;
  CloseCore(guest);
  ReleaseCoreHandle(guest);
}

static void FinalizeFuncRef(void* pointer) {
  FuncRef* reference = pointer;
  ReleaseCoreHandle(reference->origin);
  free(reference);
}

static void* GetHandle(emacs_env* env, emacs_value handle,
                       emacs_finalizer finalizer, const char* diagnostic) {
  if (!env->eq(env, env->type_of(env, handle), env->intern(env, "user-ptr")) ||
      env->get_user_finalizer(env, handle) != finalizer) {
    Fail(env, diagnostic);
    return NULL;
  }
  return env->get_user_ptr(env, handle);
}

static Core* GetCore(emacs_env* env, emacs_value handle) {
  return GetHandle(env, handle, FinalizeCore,
                   "Expected a wasm-runtime core handle");
}

static char* CopyUtf8Sized(emacs_env* env, emacs_value text, ptrdiff_t size) {
  char* result = malloc((size_t)size);
  if (!result) {
    Fail(env, "Unable to allocate a string buffer");
    return NULL;
  }
  if (!env->copy_string_contents(env, text, result, &size)) {
    free(result);
    return NULL;
  }
  return result;
}

static char* CopyUtf8(emacs_env* env, emacs_value text, ptrdiff_t* size) {
  if (!env->copy_string_contents(env, text, NULL, size)) return NULL;
  return CopyUtf8Sized(env, text, *size);
}

static FILE* OpenModule(const char* path) {
#ifdef _WIN32
  int length =
      MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
  if (length <= 0) return NULL;
  wchar_t* wide = calloc((size_t)length, sizeof(*wide));
  if (!wide) return NULL;
  FILE* result = NULL;
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide,
                          length))
    result = _wfopen(wide, L"rb");
  free(wide);
  return result;
#else
  return fopen(path, "rb");
#endif
}

static uint8_t* ReadModule(const char* path, size_t* size) {
  FILE* file = OpenModule(path);
  if (!file) return NULL;
  uint8_t* bytes = NULL;
  if (fseek(file, 0, SEEK_END) == 0) {
    long length = ftell(file);
    if (length > 0 && length <= BYTE_LIMIT && fseek(file, 0, SEEK_SET) == 0) {
      *size = (size_t)length;
      bytes = malloc(*size);
      if (bytes && fread(bytes, 1, *size, file) != *size) {
        free(bytes);
        bytes = NULL;
      }
    }
  }
  fclose(file);
  return bytes;
}

static bool TimeoutValue(emacs_env* env, emacs_value arg,
                         struct timespec* until) {
  double seconds = env->extract_float(env, arg);
  if (Pending(env)) return false;
  if (!(seconds > 0 && seconds <= INT32_MAX)) {
    Fail(env,
         "Expected a positive, finite timeout of at most 2147483647 seconds");
    return false;
  }
  *until = MakeDeadline(seconds);
  return true;
}

static bool GetExport(Core* guest, const char* name, size_t length,
                      wasmtime_extern_kind_t kind, wasmtime_extern_t* item) {
  if (!wasmtime_instance_export_get(guest->owner->context, &guest->instance,
                                    name, length, item))
    return false;
  if (item->kind == kind) return true;
  wasmtime_extern_delete(item);
  return false;
}

static Store* NewStore(Failure* problem) {
  Store* owner = calloc(1, sizeof(*owner));
  if (!owner) {
    SetFailure(problem, "Unable to allocate a Wasmtime store");
    return NULL;
  }
  atomic_init(&owner->references, 1);
  atomic_init(&owner->busy, false);
  atomic_init(&owner->cancelled, false);
  return owner;
}

static bool EnsureEngine(Failure* problem) {
  if (engine) return true;
  wasm_config_t* config = wasm_config_new();
  if (config) {
    wasmtime_config_signals_based_traps_set(config, false);
    wasmtime_config_consume_fuel_set(config, true);
    wasmtime_config_epoch_interruption_set(config, true);
    // Keep host external references and exclude guest-created GC objects.
    wasmtime_config_wasm_gc_set(config, false);
    engine = wasm_engine_new_with_config(config);
  }
  if (engine) return true;
  SetFailure(problem, "Unable to create Wasmtime engine");
  return false;
}

static void EvictModule(void) {
  CachedModule* oldest = &module_cache[0];
  cache_bytes -= oldest->cost;
  free(oldest->bytes);
  wasmtime_module_delete(oldest->module);
  cache_count--;
  memmove(module_cache, module_cache + 1, cache_count * sizeof(*module_cache));
}

static void CacheModule(const uint8_t* bytes, size_t size,
                        wasmtime_module_t* module) {
  void* start;
  void* end;
  wasmtime_module_image_range(module, &start, &end);
  uintptr_t image_size = (uintptr_t)end - (uintptr_t)start;
  if (size > CACHE_BYTE_LIMIT || image_size > CACHE_BYTE_LIMIT - size) return;
  size_t cost = size + image_size;
  uint8_t* key = malloc(size);
  if (!key) return;
  memcpy(key, bytes, size);
  while (cache_count == CACHE_ENTRY_LIMIT ||
         cache_bytes > CACHE_BYTE_LIMIT - cost)
    EvictModule();
  module_cache[cache_count++] =
      (CachedModule){key, size, cost, wasmtime_module_clone(module)};
  cache_bytes += cost;
}

static wasmtime_module_t* CompileModule(const uint8_t* bytes, size_t size,
                                        Failure* problem) {
  if (!EnsureEngine(problem)) return NULL;
  for (size_t i = cache_count; i > 0; i--) {
    CachedModule entry = module_cache[i - 1];
    if (entry.size == size && memcmp(entry.bytes, bytes, size) == 0) {
      // The end of the array holds the most recently used reference.
      memmove(module_cache + i - 1, module_cache + i,
              (cache_count - i) * sizeof(*module_cache));
      module_cache[cache_count - 1] = entry;
      cache_hits++;
      return wasmtime_module_clone(entry.module);
    }
  }
  cache_misses++;
  wasmtime_module_t* module = NULL;
  wasmtime_error_t* error = wasmtime_module_new(engine, bytes, size, &module);
  if (error) {
    CaptureFailure(problem, error, NULL);
  } else {
    CacheModule(bytes, size, module);
  }
  return module;
}

static Core* FindProvider(emacs_env* env, emacs_value bindings,
                          const wasm_name_t* module) {
  ptrdiff_t length = env->vec_size(env, bindings);
  for (ptrdiff_t i = 0; i < length; i += 2) {
    ptrdiff_t size;
    char* name = CopyUtf8(env, env->vec_get(env, bindings, i), &size);
    if (!name) return NULL;
    bool match =
        (size_t)size - 1 == module->size &&
        (module->size == 0 || memcmp(name, module->data, module->size) == 0);
    free(name);
    if (match) return GetCore(env, env->vec_get(env, bindings, i + 1));
  }
  return NULL;
}

static Core* ResolveMemoryImport(emacs_env* env, emacs_value bindings,
                                 const wasm_importtype_t* import,
                                 wasmtime_extern_t* memory, Failure* problem) {
  const wasm_name_t* module = wasm_importtype_module(import);
  const wasm_name_t* name = wasm_importtype_name(import);
  Core* provider = FindProvider(env, bindings, module);
  if (provider && provider->owner && StoreUnavailable(provider->owner)) {
    SetFailure(problem, "The provider store is busy or was interrupted");
    return NULL;
  }
  if (!provider || !provider->owner ||
      !GetExport(provider, name->size ? name->data : "", name->size,
                 WASMTIME_EXTERN_MEMORY, memory)) {
    SetFailure(problem,
               "No live provider exports the requested WebAssembly memory");
    return NULL;
  }
  return provider;
}

static bool InitializeStore(Store* owner, int64_t pages, Failure* problem) {
  owner->store = wasmtime_store_new(engine, NULL, NULL);
  if (!owner->store ||
      !StartWorker(&owner->timer.worker, WatchDeadline, &owner->timer)) {
    SetFailure(problem, "Unable to create Wasmtime store or watchdog");
    return false;
  }
  owner->context = wasmtime_store_context(owner->store);
  wasmtime_store_epoch_deadline_callback(owner->store, CheckEpochDeadline,
                                         owner, NULL);
  owner->memory_limit = (size_t)pages * 65536;
  wasmtime_store_limiter(owner->store, (int64_t)owner->memory_limit, 65536, 64,
                         16, 1);
  return true;
}

static bool InstantiateModule(Core* guest, const wasmtime_module_t* module,
                              const wasmtime_extern_t* imports, size_t count,
                              Failure* problem) {
  wasm_trap_t* trap = NULL;
  wasmtime_error_t* error = wasmtime_instance_new(
      guest->owner->context, module, imports, count, &guest->instance, &trap);
  if (!error && !trap) return true;
  CaptureFailure(problem, error, trap);
  return false;
}

static bool Instantiate(emacs_env* env, Core* guest, const uint8_t* bytes,
                        size_t size, struct timespec until, int64_t pages,
                        emacs_value bindings, Failure* problem) {
  wasmtime_module_t* module = CompileModule(bytes, size, problem);
  if (!module) return false;

  wasm_importtype_vec_t imports;
  wasmtime_module_imports(module, &imports);
  wasmtime_extern_t memory;
  size_t count = imports.size;
  Core* provider = count == 1
                       ? ResolveMemoryImport(env, bindings, imports.data[0],
                                             &memory, problem)
                       : NULL;
  wasm_importtype_vec_delete(&imports);

  bool ok = false;
  if (count && !provider) {
    if (count > 1) SetFailure(problem, "Only one memory import is supported");
    goto cleanup;
  }
  Store* owner = provider ? provider->owner : NewStore(problem);
  if (!owner) goto cleanup;
  if (provider) atomic_fetch_add(&owner->references, 1);
  guest->owner = owner;
  live_cores++;
  if (!provider && !InitializeStore(owner, pages, problem)) goto cleanup;

  if (BeginExecution(owner, until, problem)) {
    ok = InstantiateModule(guest, module, count ? &memory : NULL, count,
                           problem);
    ok = EndExecution(owner, ok, problem);
  }

cleanup:
  wasmtime_module_delete(module);
  if (provider) wasmtime_extern_delete(&memory);
  return ok;
}

static bool InstantiateInput(emacs_env* env, Core* guest, const uint8_t* bytes,
                             size_t size, bool wat, struct timespec until,
                             int64_t pages, emacs_value bindings,
                             Failure* problem) {
  // Keep the binary load path for .wat files containing a binary module.
  if (!wat || (size >= 4 && memcmp(bytes, "\0asm", 4) == 0))
    return Instantiate(env, guest, bytes, size, until, pages, bindings,
                       problem);

  wasm_byte_vec_t binary;
  wasmtime_error_t* error =
      wasmtime_wat2wasm((const char*)bytes, size, &binary);
  if (error) {
    CaptureFailure(problem, error, NULL);
    return false;
  }

  bool ok = false;
  if (binary.size > BYTE_LIMIT) {
    SetFailure(problem, "Assembled WebAssembly binary exceeds 16 MiB");
  } else if (CheckDeadline(until, problem)) {
    ok = Instantiate(env, guest, (const uint8_t*)binary.data, binary.size,
                     until, pages, bindings, problem);
  }
  wasm_byte_vec_delete(&binary);
  return ok;
}

static wasmtime_module_t* CompileReactor(const uint8_t* bytes, size_t size,
                                         Failure* problem);
static bool InstantiateReactor(Core* guest, const wasmtime_module_t* module,
                               struct timespec until, int64_t pages,
                               Failure* problem);

static uint8_t* ReadInput(emacs_env* env, emacs_value file, size_t* size,
                          bool* wat) {
  ptrdiff_t path_size;
  char* path = CopyUtf8(env, file, &path_size);
  if (!path) return NULL;
  size_t path_length = (size_t)path_size - 1;
  if (wat)
    *wat = path_length >= 4 && memcmp(path + path_length - 4, ".wat", 4) == 0;
  uint8_t* bytes = strlen(path) == path_length ? ReadModule(path, size) : NULL;
  free(path);
  if (!bytes)
    Fail(env, "Unable to read a nonempty WebAssembly file up to 16 MiB");
  return bytes;
}

static emacs_value LoadInput(emacs_env* env, emacs_value* args, bool reactor) {
  struct timespec until;
  if (!TimeoutValue(env, args[1], &until)) return NULL;
  intmax_t pages = env->extract_integer(env, args[2]);
  if (Pending(env)) return NULL;
  if (pages < 0 || pages > 1024)
    return Fail(env, "Expected a memory limit from 0 to 1024 pages");
  bool wat;
  size_t size;
  uint8_t* bytes = ReadInput(env, args[0], &size, &wat);
  if (!bytes) return NULL;
  Core* guest = calloc(1, sizeof(*guest));
  if (!guest) {
    free(bytes);
    return Fail(env, "Unable to allocate a wasm-runtime core");
  }
  guest->handles = 1;
  Failure problem = {0};
  bool ok;
  if (reactor) {
    wasmtime_module_t* module = CompileReactor(bytes, size, &problem);
    ok = module && InstantiateReactor(guest, module, until, pages, &problem);
    if (module) wasmtime_module_delete(module);
  } else {
    ok = InstantiateInput(env, guest, bytes, size, wat, until, pages, args[3],
                          &problem);
  }
  free(bytes);
  if (!ok) {
    FinalizeCore(guest);
    return SignalFailure(env, &problem);
  }
  emacs_value handle = env->make_user_ptr(env, FinalizeCore, guest);
  if (Pending(env)) {
    FinalizeCore(guest);
    return NULL;
  }
  return handle;
}

static emacs_value LoadCore(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                            void* data) {
  (void)nargs;
  (void)data;
  return LoadInput(env, args, false);
}

static emacs_value LoadReactor(emacs_env* env, ptrdiff_t nargs,
                               emacs_value* args, void* data) {
  (void)nargs;
  (void)data;
  return LoadInput(env, args, true);
}

static bool GetFunction(Core* guest, const char* name, size_t length,
                        wasmtime_func_t* function) {
  wasmtime_extern_t item;
  if (!GetExport(guest, name, length, WASMTIME_EXTERN_FUNC, &item))
    return false;
  *function = item.of.func;
  wasmtime_extern_delete(&item);
  return true;
}

static bool GetMemory(Core* guest, wasmtime_memory_t* memory) {
  wasmtime_context_t* context = guest->owner->context;
  wasmtime_extern_t item;
  if (!wasmtime_instance_export_get(context, &guest->instance, "memory", 6,
                                    &item))
    return memory == NULL;
  if (item.kind != WASMTIME_EXTERN_MEMORY) {
    wasmtime_extern_delete(&item);
    return false;
  }
  wasm_memorytype_t* type = wasmtime_memory_type(context, &item.of.memory);
  bool supported =
      !wasmtime_memorytype_is64(type) && !wasmtime_memorytype_isshared(type);
  wasm_memorytype_delete(type);
  if (supported && memory) *memory = item.of.memory;
  wasmtime_extern_delete(&item);
  return supported;
}

static wasmtime_val_t I32(int32_t value) {
  return (wasmtime_val_t){.kind = WASMTIME_I32, .of.i32 = value};
}

static bool Run(Core* guest, const wasmtime_func_t* function,
                wasmtime_val_t* args, size_t nargs, wasmtime_val_t* results,
                size_t nresults, Failure* problem) {
  wasm_trap_t* trap = NULL;
  wasmtime_error_t* error = wasmtime_func_call(
      guest->owner->context, function, args, nargs, results, nresults, &trap);
  if (error || trap) {
    CaptureFailure(problem, error, trap);
    return false;
  }
  return true;
}

static bool IsInitializer(Core* guest, const wasmtime_func_t* function) {
  return guest->initializer &&
         guest->initializer ==
             wasmtime_func_to_raw(guest->owner->context, function);
}

typedef struct {
  wasmtime_func_t alloc;
  wasmtime_func_t release;
  wasmtime_memory_t memory;
} BufferAbi;

enum { UNSUPPORTED_KIND = UINT8_MAX };

// Convert with Wasmtime's extended types so unsupported SIMD and reference
// signatures never reach an aborting legacy kind accessor.
static wasmtime_valkind_t ValueKind(const wasm_valtype_t* type) {
  wasmtime_valtype_t native;
  wasmtime_valtype_new(type, &native);
  wasmtime_valkind_t kind = UNSUPPORTED_KIND;
  // Wasmtime 51 assigns the four scalar kinds consecutive indices 0–3.
  static const wasmtime_valkind_t scalars[] = {
      [WASMTIME_VALTYPE_KIND_I32] = WASMTIME_I32,
      [WASMTIME_VALTYPE_KIND_I64] = WASMTIME_I64,
      [WASMTIME_VALTYPE_KIND_F32] = WASMTIME_F32,
      [WASMTIME_VALTYPE_KIND_F64] = WASMTIME_F64,
  };
  if (native.kind < sizeof(scalars) / sizeof(*scalars)) {
    kind = scalars[native.kind];
  } else if (native.kind == WASMTIME_VALTYPE_KIND_REF &&
             native.reftype.nullable) {
    if (native.reftype.heaptype.kind == WASMTIME_HEAPTYPE_KIND_EXTERN)
      kind = WASMTIME_EXTERNREF;
    if (native.reftype.heaptype.kind == WASMTIME_HEAPTYPE_KIND_FUNC)
      kind = WASMTIME_FUNCREF;
  }
  wasmtime_valtype_delete(&native);
  return kind;
}

enum {
  WASI_SUCCESS = 0,
  WASI_BADF = 8,
  WASI_FAULT = 21,
  WASI_INVAL = 28,
  WASI_IO = 29,
  WASI_NOSYS = 52,
  WASI_RANDOM_LIMIT = 65536,
};

typedef enum {
  WASI_EMPTY,
  WASI_EMPTY_SIZES,
  WASI_CLOCK,
  WASI_RANDOM,
  WASI_WRITE,
  WASI_POLL,
  WASI_EXIT,
} WasiOperation;

typedef struct {
  const char* name;
  const char* parameters;
  WasiOperation operation;
} WasiImport;

static const WasiImport wasi_imports[] = {
    {"args_get", "ii", WASI_EMPTY},
    {"args_sizes_get", "ii", WASI_EMPTY_SIZES},
    {"clock_time_get", "iIi", WASI_CLOCK},
    {"environ_get", "ii", WASI_EMPTY},
    {"environ_sizes_get", "ii", WASI_EMPTY_SIZES},
    {"fd_write", "iiii", WASI_WRITE},
    {"poll_oneoff", "iiii", WASI_POLL},
    {"proc_exit", "i", WASI_EXIT},
    {"random_get", "ii", WASI_RANDOM},
    {"sched_yield", "", WASI_EMPTY},
};

static bool NameIs(const wasm_name_t* name, const char* expected) {
  size_t size = strlen(expected);
  return size == name->size && memcmp(name->data, expected, size) == 0;
}

// The module is validated before scanning section IDs and lengths.
static bool HasStartSection(const uint8_t* bytes, size_t size) {
  for (size_t pos = 8; pos < size;) {
    if (bytes[pos++] == 8) return true;
    uint32_t length = 0;
    for (unsigned shift = 0; shift <= 28; shift += 7) {
      uint8_t part = bytes[pos++];
      length |= (uint32_t)(part & 0x7f) << shift;
      if (!(part & 0x80)) break;
    }
    pos += length;
  }
  return false;
}

static uint8_t* WasiMemory(wasmtime_caller_t* caller, uint32_t offset,
                           size_t length) {
  wasmtime_extern_t item;
  if (!wasmtime_caller_export_get(caller, "memory", 6, &item)) return NULL;
  uint8_t* data = NULL;
  if (item.kind == WASMTIME_EXTERN_MEMORY) {
    wasmtime_context_t* context = wasmtime_caller_context(caller);
    size_t size = wasmtime_memory_data_size(context, &item.of.memory);
    if (length <= size && offset <= size - length)
      data = wasmtime_memory_data(context, &item.of.memory) + offset;
  }
  wasmtime_extern_delete(&item);
  return data;
}

static int32_t WasiEmptySizes(wasmtime_caller_t* caller,
                              const wasmtime_val_t* args) {
  uint8_t* count = WasiMemory(caller, (uint32_t)args[0].of.i32, 4);
  uint8_t* length = WasiMemory(caller, (uint32_t)args[1].of.i32, 4);
  if (!count || !length) return WASI_FAULT;
  memset(count, 0, 4);
  memset(length, 0, 4);
  return WASI_SUCCESS;
}

static int32_t WasiClock(wasmtime_caller_t* caller,
                         const wasmtime_val_t* args) {
  struct timespec now;
  switch (args[0].of.i32) {
    case 0:
      if (!timespec_get(&now, TIME_UTC)) return WASI_IO;
      break;
    case 1:
      now = MonotonicNow();
      break;
    default:
      return WASI_INVAL;
  }
  uint8_t* out = WasiMemory(caller, (uint32_t)args[2].of.i32, 8);
  if (!out) return WASI_FAULT;
  uint64_t nanos =
      (uint64_t)now.tv_sec * UINT64_C(1000000000) + (uint64_t)now.tv_nsec;
  for (size_t i = 0; i < 8; i++) out[i] = (uint8_t)(nanos >> (8 * i));
  return WASI_SUCCESS;
}

static bool FillRandom(uint8_t* out, size_t length) {
#ifdef _WIN32
  return BCryptGenRandom(NULL, out, (ULONG)length,
                         BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0;
#elif defined(__APPLE__)
  // getentropy accepts at most 256 bytes per call.
  while (length) {
    size_t count = length < 256 ? length : 256;
    if (getentropy(out, count) != 0) return false;
    out += count;
    length -= count;
  }
  return true;
#else
  return getrandom(out, length, GRND_NONBLOCK) == (ssize_t)length;
#endif
}

static wasm_trap_t* WasiCall(void* data, wasmtime_caller_t* caller,
                             const wasmtime_val_t* args, size_t nargs,
                             wasmtime_val_t* results, size_t nresults) {
  (void)nargs;
  (void)nresults;
  const WasiImport* import = data;
  int32_t result = WASI_SUCCESS;
  switch (import->operation) {
    case WASI_EMPTY:
      break;
    case WASI_EMPTY_SIZES:
      result = WasiEmptySizes(caller, args);
      break;
    case WASI_CLOCK:
      result = WasiClock(caller, args);
      break;
    case WASI_RANDOM: {
      uint32_t length = (uint32_t)args[1].of.i32;
      if (length > WASI_RANDOM_LIMIT) {
        result = WASI_INVAL;
        break;
      }
      if (!length) break;
      uint8_t* out = WasiMemory(caller, (uint32_t)args[0].of.i32, length);
      if (!out) {
        result = WASI_FAULT;
        break;
      }
      // Charge for guest-directed host work as well as Wasm instructions.
      wasmtime_context_t* context = wasmtime_caller_context(caller);
      uint64_t fuel;
      wasmtime_error_t* error = wasmtime_context_get_fuel(context, &fuel);
      if (!error && fuel >= length)
        error = wasmtime_context_set_fuel(context, fuel - length);
      if (error) {
        wasmtime_error_delete(error);
        result = WASI_IO;
      } else if (fuel < length) {
        return wasmtime_trap_new_code(WASMTIME_TRAP_CODE_OUT_OF_FUEL);
      } else if (!FillRandom(out, length)) {
        result = WASI_IO;
      }
      break;
    }
    case WASI_WRITE:
      result = WASI_BADF;
      break;
    case WASI_POLL:
      result = WASI_NOSYS;
      break;
    case WASI_EXIT: {
      static const char message[] = "WASI proc_exit is unavailable in reactors";
      return wasmtime_trap_new(message, sizeof(message) - 1);
    }
  }
  results[0] = I32(result);
  return NULL;
}

// Fixed host signatures use i for i32 and I for i64 parameters.
static bool MatchType(const wasm_functype_t* type, const char* parameters,
                      bool returns_i32) {
  const wasm_valtype_vec_t* params = wasm_functype_params(type);
  const wasm_valtype_vec_t* results = wasm_functype_results(type);
  if (params->size != strlen(parameters) ||
      results->size != (size_t)returns_i32 ||
      (results->size && ValueKind(results->data[0]) != WASMTIME_I32))
    return false;
  for (size_t i = 0; i < params->size; i++) {
    if (ValueKind(params->data[i]) !=
        (parameters[i] == 'I' ? WASMTIME_I64 : WASMTIME_I32))
      return false;
  }
  return true;
}

static bool ResolveWasiImport(Store* owner, const wasm_importtype_t* type,
                              wasmtime_extern_t* result, Failure* problem) {
  const wasm_functype_t* function =
      wasm_externtype_as_functype_const(wasm_importtype_type(type));
  if (function &&
      NameIs(wasm_importtype_module(type), "wasi_snapshot_preview1")) {
    for (size_t i = 0; i < sizeof(wasi_imports) / sizeof(*wasi_imports); i++) {
      const WasiImport* import = &wasi_imports[i];
      if (!NameIs(wasm_importtype_name(type), import->name)) continue;
      if (!MatchType(function, import->parameters,
                     import->operation != WASI_EXIT)) {
        SetFailure(problem, "Invalid WASI Preview 1 import signature");
        return false;
      }
      result->kind = WASMTIME_EXTERN_FUNC;
      wasmtime_func_new(owner->context, function, WasiCall, (void*)import, NULL,
                        &result->of.func);
      return true;
    }
  }
  SetFailure(problem, "Unsupported WASI Preview 1 reactor import");
  return false;
}

static bool RunInitializer(Core* guest, Failure* problem) {
  wasmtime_extern_t command;
  if (wasmtime_instance_export_get(guest->owner->context, &guest->instance,
                                   "_start", 6, &command)) {
    wasmtime_extern_delete(&command);
    SetFailure(problem, "Expected a reactor without a _start export");
    return false;
  }
  wasmtime_func_t initializer;
  if (!GetFunction(guest, "_initialize", 11, &initializer)) {
    SetFailure(problem, "Expected an exported reactor _initialize function");
    return false;
  }
  wasmtime_context_t* context = guest->owner->context;
  wasm_functype_t* type = wasmtime_func_type(context, &initializer);
  bool valid = MatchType(type, "", false);
  wasm_functype_delete(type);
  if (!valid) {
    SetFailure(problem,
               "Expected reactor _initialize with no arguments or results");
    return false;
  }
  if (!GetMemory(guest, NULL)) {
    SetFailure(problem, "Expected a non-shared 32-bit reactor memory");
    return false;
  }
  if (!Run(guest, &initializer, NULL, 0, NULL, 0, problem)) return false;
  guest->initializer = wasmtime_func_to_raw(context, &initializer);
  return true;
}

static wasmtime_module_t* CompileReactor(const uint8_t* bytes, size_t size,
                                         Failure* problem) {
  if (size < 8 || memcmp(bytes, "\0asm", 4) != 0) {
    SetFailure(problem, "Expected a WebAssembly reactor binary");
    return NULL;
  }
  wasmtime_module_t* module = CompileModule(bytes, size, problem);
  if (module && HasStartSection(bytes, size)) {
    wasmtime_module_delete(module);
    SetFailure(problem, "A WebAssembly reactor cannot contain a start section");
    return NULL;
  }
  return module;
}

static bool InstantiateReactor(Core* guest, const wasmtime_module_t* module,
                               struct timespec until, int64_t pages,
                               Failure* problem) {
  Store* owner = NewStore(problem);
  if (!owner) return false;
  guest->owner = owner;
  live_cores++;
  bool ok = false;
  if (InitializeStore(owner, pages, problem)) {
    wasm_importtype_vec_t imports;
    wasmtime_module_imports(module, &imports);
    size_t count = imports.size;
    wasmtime_extern_t* resolved =
        count ? calloc(count, sizeof(*resolved)) : NULL;
    if (count && !resolved) {
      SetFailure(problem, "Unable to allocate WASI Preview 1 imports");
    } else {
      size_t i = 0;
      while (i < count &&
             ResolveWasiImport(owner, imports.data[i], &resolved[i], problem))
        i++;
      if (i == count && BeginExecution(owner, until, problem)) {
        ok = InstantiateModule(guest, module, resolved, count, problem) &&
             RunInitializer(guest, problem);
        ok = EndExecution(owner, ok, problem);
      }
    }
    free(resolved);
    wasm_importtype_vec_delete(&imports);
  }
  return ok;
}

static bool ResolveBufferAbi(Core* guest, BufferAbi* abi) {
  if (!GetMemory(guest, &abi->memory) ||
      !GetFunction(guest, "og_alloc", 8, &abi->alloc) ||
      !GetFunction(guest, "og_free", 7, &abi->release))
    return false;
  wasm_functype_t* alloc =
      wasmtime_func_type(guest->owner->context, &abi->alloc);
  wasm_functype_t* release =
      wasmtime_func_type(guest->owner->context, &abi->release);
  bool ok = MatchType(alloc, "i", true) && MatchType(release, "ii", false);
  wasm_functype_delete(alloc);
  wasm_functype_delete(release);
  return ok;
}

/* Lisp maps each unibyte string byte to the corresponding Latin-1 code point.
   Emacs copies Unicode strings as UTF-8. Recover the original bytes in place.
 */
static bool DecodeBuffer(uint8_t* bytes, size_t length, size_t* size) {
  size_t output = 0;
  for (size_t i = 0; i < length; i++) {
    unsigned value = bytes[i];
    if (value >= 128) {
      if ((value != 0xc2 && value != 0xc3) || ++i == length ||
          (bytes[i] & 0xc0) != 0x80)
        return false;
      value = ((value & 3) << 6) | (bytes[i] & 63);
    }
    bytes[output++] = (uint8_t)value;
  }
  *size = output;
  return true;
}

static uint8_t* PrepareBuffer(emacs_env* env, Core* guest, emacs_value text,
                              BufferAbi* abi, size_t limit, size_t* size,
                              const char* invalid) {
  if (!ResolveBufferAbi(guest, abi)) {
    Fail(env,
         "Byte arguments require exported 32-bit memory and og_alloc/og_free");
    return NULL;
  }
  if (limit > guest->owner->memory_limit) limit = guest->owner->memory_limit;
  ptrdiff_t length;
  if (!env->copy_string_contents(env, text, NULL, &length)) return NULL;
  // Each Latin-1 code point uses at most two UTF-8 bytes.
  if ((size_t)length <= 2 * limit + 1) {
    uint8_t* bytes = (uint8_t*)CopyUtf8Sized(env, text, length);
    if (!bytes) return NULL;
    if (DecodeBuffer(bytes, (size_t)length - 1, size) && *size <= limit)
      return bytes;
    free(bytes);
  }
  Fail(env, invalid);
  return NULL;
}

static bool RunWithBuffer(Core* guest, const wasmtime_func_t* function,
                          BufferAbi* abi, wasmtime_val_t* args, size_t nargs,
                          wasmtime_val_t* results, size_t nresults,
                          const uint8_t* bytes, size_t size, Failure* problem) {
  args[1] = I32((int32_t)size);
  if (!Run(guest, &abi->alloc, args + 1, 1, args, 1, problem)) return false;

  size_t offset = (uint32_t)args[0].of.i32;
  size_t length =
      wasmtime_memory_data_size(guest->owner->context, &abi->memory);
  bool ok = offset <= length && size <= length - offset;
  if (ok) {
    if (size)
      memcpy(wasmtime_memory_data(guest->owner->context, &abi->memory) + offset,
             bytes, size);
    ok = Run(guest, function, args, nargs, results, nresults, problem);
  } else {
    SetFailure(problem, "Guest allocation is out of memory bounds");
  }

  if (!problem->timeout && !atomic_load(&guest->owner->cancelled)) {
    Failure cleanup = {0};
    if (!Run(guest, &abi->release, args, 2, NULL, 0, &cleanup)) {
      if (ok || cleanup.timeout)
        *problem = cleanup;
      else {
        size_t used = strlen(problem->text);
        snprintf(problem->text + used, sizeof(problem->text) - used,
                 " (og_free also trapped)");
      }
      ok = false;
    }
  }
  return ok;
}

enum { U64_LIMBS = sizeof(uint64_t) / sizeof(emacs_limb_t) };

static bool ExtractBits(emacs_env* env, emacs_value arg, uint64_t* bits) {
  emacs_limb_t limbs[U64_LIMBS] = {0};
  ptrdiff_t count = U64_LIMBS;
  int sign;
  if (!env->extract_big_integer(env, arg, &sign, &count, limbs) || sign < 0) {
    if (Pending(env)) env->non_local_exit_clear(env);
    Fail(env, "Expected an unsigned integer bit pattern");
    return false;
  }
  *bits = 0;
  if (sign > 0) {
    for (ptrdiff_t i = 0; i < count; i++)
      *bits |= (uint64_t)limbs[i] << (i * sizeof(emacs_limb_t) * CHAR_BIT);
  }
  return true;
}

static emacs_value MakeBits(emacs_env* env, uint64_t bits) {
  if (bits <= INTMAX_MAX) return env->make_integer(env, (intmax_t)bits);
  emacs_limb_t limbs[U64_LIMBS];
  for (size_t i = 0; i < U64_LIMBS; i++)
    limbs[i] = (emacs_limb_t)(bits >> (i * sizeof(emacs_limb_t) * CHAR_BIT));
  return env->make_big_integer(env, 1, U64_LIMBS, limbs);
}

static bool ExtractSigned(emacs_env* env, emacs_value arg, int64_t* result) {
  intmax_t value = env->extract_integer(env, arg);
  if (Pending(env)) {
    env->non_local_exit_clear(env);
    Fail(env, "Expected a Lisp integer within signed i64 range");
    return false;
  }
  *result = (int64_t)value;
  return true;
}

static bool GetExternRef(emacs_env* env, Store* owner, int64_t value,
                         wasmtime_externref_t* result) {
  ExternToken* token = owner->externrefs;
  while (token && token->value != value) token = token->next;
  if (!token) {
    token = malloc(sizeof(*token));
    if (!token ||
        !wasmtime_externref_new(owner->context, token, NULL, &token->root)) {
      free(token);
      Fail(env, "Unable to allocate an external reference");
      return false;
    }
    token->value = value;
    token->next = owner->externrefs;
    owner->externrefs = token;
  }
  wasmtime_externref_clone(&token->root, result);
  return true;
}

static bool GetFuncRef(emacs_env* env, Core* guest, emacs_value arg,
                       wasmtime_func_t* result) {
  FuncRef* reference = GetHandle(env, arg, FinalizeFuncRef,
                                 "Expected a WebAssembly function reference");
  if (Pending(env)) return false;
  if (!reference || reference->origin != guest) {
    Fail(env, "Function reference belongs to a different or unloaded core");
    return false;
  }
  *result = reference->function;
  return true;
}

static bool ConvertArgument(emacs_env* env, Core* guest,
                            wasmtime_valkind_t kind, emacs_value arg,
                            wasmtime_val_t* value) {
  int64_t integer;
  uint64_t bits;
  wasmtime_val_t converted = {.kind = kind};
  switch (kind) {
    case WASMTIME_I32:
    case WASMTIME_I64:
      if (!ExtractSigned(env, arg, &integer)) return false;
      if (kind == WASMTIME_I32) {
        if (integer < INT32_MIN || integer > INT32_MAX) {
          Fail(env, "WebAssembly integer argument exceeds signed i32 range");
          return false;
        }
        converted.of.i32 = (int32_t)integer;
      } else {
        converted.of.i64 = integer;
      }
      break;
    case WASMTIME_F32:
    case WASMTIME_F64:
      if (!ExtractBits(env, arg, &bits)) return false;
      if (kind == WASMTIME_F32) {
        if (bits > UINT32_MAX) {
          Fail(env, "Bit pattern exceeds f32 width");
          return false;
        }
        uint32_t single = (uint32_t)bits;
        memcpy(&converted.of.f32, &single, sizeof(single));
      } else {
        memcpy(&converted.of.f64, &bits, sizeof(bits));
      }
      break;
    case WASMTIME_EXTERNREF:
      if (env->is_not_nil(env, arg)) {
        if (!ExtractSigned(env, arg, &integer) ||
            !GetExternRef(env, guest->owner, integer, &converted.of.externref))
          return false;
      } else {
        wasmtime_externref_set_null(&converted.of.externref);
      }
      break;
    case WASMTIME_FUNCREF:
      if (env->is_not_nil(env, arg)) {
        if (!GetFuncRef(env, guest, arg, &converted.of.funcref)) return false;
      } else {
        wasmtime_funcref_set_null(&converted.of.funcref);
      }
      break;
    default:
      Fail(env, "Unsupported WebAssembly argument type");
      return false;
  }
  *value = converted;
  return true;
}

static bool ConvertArguments(emacs_env* env, Core* guest,
                             const wasm_valtype_vec_t* params, size_t leading,
                             wasmtime_val_t* values, emacs_value* args) {
  for (size_t i = leading; i < params->size; i++) {
    if (!ConvertArgument(env, guest, ValueKind(params->data[i]),
                         args[i - leading], &values[i]))
      return false;
  }
  return true;
}

static bool SupportedResults(const wasm_valtype_vec_t* results) {
  for (size_t i = 0; i < results->size; i++) {
    if (ValueKind(results->data[i]) == UNSUPPORTED_KIND) return false;
  }
  return true;
}

static emacs_value ExportFuncRef(emacs_env* env, Core* guest,
                                 wasmtime_func_t function) {
  if (wasmtime_funcref_is_null(&function)) return env->intern(env, "nil");
  if (IsInitializer(guest, &function))
    return Fail(env, "The reactor initializer is reserved for loading");
  FuncRef* reference = malloc(sizeof(*reference));
  if (!reference) return Fail(env, "Unable to allocate a function reference");
  *reference = (FuncRef){.origin = guest, .function = function};
  guest->handles++;
  emacs_value handle = env->make_user_ptr(env, FinalizeFuncRef, reference);
  if (Pending(env)) {
    FinalizeFuncRef(reference);
    return NULL;
  }
  return handle;
}

static emacs_value ExportExternRef(emacs_env* env, Store* owner,
                                   const wasmtime_externref_t* ref) {
  if (wasmtime_externref_is_null(ref)) return env->intern(env, "nil");
  const void* data = wasmtime_externref_data(owner->context, ref);
  for (ExternToken* token = owner->externrefs; token; token = token->next) {
    if (token == data) return env->make_integer(env, token->value);
  }
  return Fail(
      env, "WebAssembly returned an external reference without a host token");
}

static emacs_value ConvertResult(emacs_env* env, Core* guest,
                                 const wasmtime_val_t* result) {
  switch (result->kind) {
    case WASMTIME_I32:
      return env->make_integer(env, result->of.i32);
    case WASMTIME_I64:
      return env->make_integer(env, result->of.i64);
    case WASMTIME_F32: {
      uint32_t bits;
      memcpy(&bits, &result->of.f32, sizeof(bits));
      return MakeBits(env, bits);
    }
    case WASMTIME_F64: {
      uint64_t bits;
      memcpy(&bits, &result->of.f64, sizeof(bits));
      return MakeBits(env, bits);
    }
    case WASMTIME_EXTERNREF:
      return ExportExternRef(env, guest->owner, &result->of.externref);
    case WASMTIME_FUNCREF:
      return ExportFuncRef(env, guest, result->of.funcref);
    default:
      return Fail(env, "Unsupported WebAssembly result type");
  }
}

static emacs_value ConvertResults(emacs_env* env, Core* guest,
                                  const wasmtime_val_t* results, size_t count) {
  if (count == 1) return ConvertResult(env, guest, results);
  emacs_value result = env->intern(env, "nil");
  for (size_t i = count; i > 0; i--) {
    emacs_value value = ConvertResult(env, guest, &results[i - 1]);
    if (Pending(env)) return NULL;
    emacs_value pair[] = {value, result};
    result = env->funcall(env, env->intern(env, "cons"), 2, pair);
    if (Pending(env)) return NULL;
  }
  return result;
}

static void UnrootValues(wasmtime_val_t* values, size_t count) {
  for (size_t i = 0; i < count; i++) {
    if (values[i].kind == WASMTIME_EXTERNREF) wasmtime_val_unroot(&values[i]);
  }
}

static bool ResolveCall(emacs_env* env, Core* guest, emacs_value export,
                        wasmtime_func_t* function) {
  ptrdiff_t name_size;
  char* name = CopyUtf8(env, export, &name_size);
  if (!name) return false;
  bool found = GetFunction(guest, name, (size_t)name_size - 1, function);
  free(name);
  if (!found)
    Fail(env, "No exported function with that name");
  else if (IsInitializer(guest, function))
    Fail(env, "The reactor initializer is reserved for loading");
  else
    return true;
  return false;
}

static emacs_value CallCore(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                            void* data) {
  (void)data;
  struct timespec until;
  if (!TimeoutValue(env, args[2], &until)) return NULL;
  Core* guest = GetCore(env, args[0]);
  if (!guest) return NULL;
  if (!guest->owner) return Fail(env, "The core is unloaded");
  if (StoreUnavailable(guest->owner))
    return Fail(env, "The store is busy or was interrupted");

  wasmtime_func_t function;
  if (!ResolveCall(env, guest, args[1], &function)) return NULL;

  bool byte_call = env->is_not_nil(env, args[3]);
  size_t leading = byte_call ? 2 : 0;
  size_t count = (size_t)(nargs - 4) + leading;
  wasm_functype_t* type = wasmtime_func_type(guest->owner->context, &function);
  const wasm_valtype_vec_t* params = wasm_functype_params(type);
  const wasm_valtype_vec_t* results = wasm_functype_results(type);
  size_t nresults = results->size;
  if (params->size != count ||
      (byte_call && (ValueKind(params->data[0]) != WASMTIME_I32 ||
                     ValueKind(params->data[1]) != WASMTIME_I32)) ||
      !SupportedResults(results)) {
    wasm_functype_delete(type);
    return Fail(env,
                "Unsupported WebAssembly call signature or argument count");
  }
  if (nresults > SIZE_MAX - count) {
    wasm_functype_delete(type);
    return Fail(env, "Unable to allocate WebAssembly call values");
  }
  size_t slots = count + nresults;
  wasmtime_val_t local[4] = {0};
  wasmtime_val_t* values = slots <= 4 ? local : calloc(slots, sizeof(*values));
  if (!values) {
    wasm_functype_delete(type);
    return Fail(env, "Unable to allocate WebAssembly call values");
  }
  wasmtime_val_t* output = nresults ? values + count : NULL;
  bool ok = ConvertArguments(env, guest, params, leading, values, args + 4);
  wasm_functype_delete(type);

  uint8_t* bytes = NULL;
  size_t size = 0;
  BufferAbi abi;
  if (ok && byte_call) {
    bytes = PrepareBuffer(env, guest, args[3], &abi, guest->owner->memory_limit,
                          &size, "Invalid or oversized byte buffer");
    ok = bytes != NULL;
  }

  Failure problem = {0};
  if (ok) {
    ok = BeginExecution(guest->owner, until, &problem);
    if (ok) {
      ok = byte_call ? RunWithBuffer(guest, &function, &abi, values, count,
                                     output, nresults, bytes, size, &problem)
                     : Run(guest, &function, values, count, output, nresults,
                           &problem);
      ok = EndExecution(guest->owner, ok, &problem);
    }
  }
  free(bytes);
  emacs_value lisp_result =
      ok ? ConvertResults(env, guest, output, nresults) : NULL;
  UnrootValues(values, slots);
  if (values != local) free(values);
  if (!ok) {
    if (problem.timeout) CloseCore(guest);
    return SignalFailure(env, &problem);
  }
  return lisp_result;
}

enum { JOB_LIMIT = 16, JOB_ARGS = 16, JOB_BYTES = 1024 * 1024 };

typedef enum {
  JOB_QUEUED,
  JOB_RUNNING,
  JOB_OK,
  JOB_FAILED,
  JOB_CANCELLED,
} JobState;

// Emacs owns handles and slots. The worker accesses mutable job state under
// the executor mutex, except for its private call inputs and outputs.
struct Job {
  Core guest;
  Core* origin;
  wasmtime_func_t function;
  BufferAbi abi;
  wasmtime_val_t args[JOB_ARGS + 2];
  wasmtime_val_t result;
  uint8_t* bytes;
  size_t size;
  size_t nargs;
  size_t nresults;
  struct timespec deadline;
  Failure problem;
  JobState state;
  bool abandoned;
  const struct Pool* pool;
};

typedef struct {
  Worker worker;
  Job* queue[JOB_LIMIT];
  size_t size;
} Executor;

// The default worker mutex protects every queue, slot and job handoff.
// Each executor has its own condition variable and runs guest code unlocked.
static Executor executor;
static Job* slots[JOB_LIMIT];

static bool JobPending(const Job* job) {
  return job->state == JOB_QUEUED || job->state == JOB_RUNNING;
}

static void DetachJob(Job* job) {
  for (size_t i = 0; i < JOB_LIMIT; i++) {
    if (slots[i] == job) {
      slots[i] = NULL;
      return;
    }
  }
}

static bool RequestCancel(Job* job) {
  if (!JobPending(job) || atomic_exchange(&job->guest.owner->cancelled, true))
    return false;
  if (job->state == JOB_RUNNING) {
    Watchdog* timer = &job->guest.owner->timer;
    LockWorker(&timer->worker);
    if (timer->armed) {
      timer->wake_at = MakeDeadline(0);
      WakeWorker(&timer->worker);
    }
    UnlockWorker(&timer->worker);
  }
  return true;
}

static void CancelCoreJob(Core* guest) {
  LockWorker(&executor.worker);
  Job* job = guest->owner->job;
  if (job && job->origin == guest) {
    RequestCancel(job);
    job->origin = NULL;
  }
  UnlockWorker(&executor.worker);
}

#ifdef _WIN32
static DWORD WINAPI ExecuteJobs(void* data) {
#else
static void* ExecuteJobs(void* data) {
#endif
  Executor* lane = data;
  LockWorker(&executor.worker);
  for (;;) {
    if (!lane->size) {
      if (lane->worker.stopping) break;
      WaitForWake(&lane->worker, &executor.worker);
      continue;
    }
    Job* job = lane->queue[0];
    lane->size--;
    memmove(lane->queue, lane->queue + 1, lane->size * sizeof(*lane->queue));
    Store* owner = job->guest.owner;
    bool started = false;
    bool ok = false;
    if (!atomic_load(&owner->cancelled)) {
      job->state = JOB_RUNNING;
      UnlockWorker(&executor.worker);
      started = BeginExecution(owner, job->deadline, &job->problem);
      if (started) {
        wasmtime_val_t* result = job->nresults ? &job->result : NULL;
        ok = job->bytes
                 ? RunWithBuffer(&job->guest, &job->function, &job->abi,
                                 job->args, job->nargs, result, job->nresults,
                                 job->bytes, job->size, &job->problem)
                 : Run(&job->guest, &job->function, job->args, job->nargs,
                       result, job->nresults, &job->problem);
        ok = EndExecution(owner, ok, &job->problem);
      }
      LockWorker(&executor.worker);
    }

    bool cancelled = atomic_exchange(&owner->cancelled, false);
    owner->poisoned = started && (cancelled || job->problem.timeout);
    owner->job = NULL;
    atomic_store(&owner->busy, false);
    ReleaseStore(owner);
    job->guest.owner = NULL;
    free(job->bytes);
    job->bytes = NULL;
    job->state = cancelled ? JOB_CANCELLED : ok ? JOB_OK : JOB_FAILED;
    if (job->abandoned) {
      DetachJob(job);
      free(job);
    }
  }
  UnlockWorker(&executor.worker);
  return 0;
}

static void FinalizeJob(void* pointer) {
  Job* job = pointer;
  if (executor.worker.started) LockWorker(&executor.worker);
  if (JobPending(job)) {
    job->abandoned = true;
    RequestCancel(job);
  } else {
    DetachJob(job);
    free(job);
  }
  if (executor.worker.started) UnlockWorker(&executor.worker);
}

static Job* GetJob(emacs_env* env, emacs_value handle) {
  return GetHandle(env, handle, FinalizeJob,
                   "Expected a wasm-runtime job handle");
}

static bool NumericKind(wasmtime_valkind_t kind) {
  return kind == WASMTIME_I32 || kind == WASMTIME_I64 || kind == WASMTIME_F32 ||
         kind == WASMTIME_F64;
}

static bool PrepareJob(emacs_env* env, Job* job, ptrdiff_t nargs,
                       emacs_value* args) {
  if (!ResolveCall(env, &job->guest, args[1], &job->function)) return false;
  const bool buffered = env->is_not_nil(env, args[3]);
  const size_t leading = buffered ? 2 : 0;
  job->nargs = (size_t)(nargs - 4) + leading;
  wasm_functype_t* type =
      wasmtime_func_type(job->guest.owner->context, &job->function);
  const wasm_valtype_vec_t* params = wasm_functype_params(type);
  const wasm_valtype_vec_t* results = wasm_functype_results(type);
  job->nresults = results->size;
  bool ok = params->size == job->nargs && results->size <= 1;
  for (size_t i = 0; ok && i < params->size; i++) {
    wasmtime_valkind_t kind = ValueKind(params->data[i]);
    ok = i < leading ? kind == WASMTIME_I32 : NumericKind(kind);
  }
  if (ok && results->size == 1) ok = NumericKind(ValueKind(results->data[0]));
  if (ok) {
    ok = ConvertArguments(env, &job->guest, params, leading, job->args,
                          args + 4);
  } else {
    Fail(env, "Jobs require numeric arguments and at most one numeric result");
  }
  wasm_functype_delete(type);
  if (!ok || !buffered) return ok;

  job->bytes =
      PrepareBuffer(env, &job->guest, args[3], &job->abi, JOB_BYTES, &job->size,
                    "Invalid or oversized job byte buffer");
  return job->bytes != NULL;
}

// The executor mutex protects reservation and publication to the worker.
static void EnqueueJob(Executor* lane, Job* job, size_t slot) {
  Store* owner = job->guest.owner;
  atomic_fetch_add(&owner->references, 1);
  owner->job = job;
  atomic_store(&owner->busy, true);
  slots[slot] = job;
  lane->queue[lane->size++] = job;
  WakeWorker(&lane->worker);
}

static emacs_value SubmitCall(emacs_env* env, Core* guest, Executor* lane,
                              const struct Pool* pool, ptrdiff_t nargs,
                              emacs_value* args) {
  if (nargs - 4 > JOB_ARGS) return Fail(env, "Too many numeric job arguments");
  struct timespec deadline;
  if (!TimeoutValue(env, args[2], &deadline)) return NULL;
  Store* owner = guest->owner;
  if (!owner || StoreUnavailable(owner))
    return Fail(env,
                "The core is unloaded or its store is busy or was interrupted");

  if (!executor.worker.started &&
      !StartWorker(&executor.worker, ExecuteJobs, &executor))
    return Fail(env, "Unable to start the WebAssembly worker");
  LockWorker(&executor.worker);
  size_t slot = 0;
  while (slot < JOB_LIMIT && slots[slot]) slot++;
  UnlockWorker(&executor.worker);
  if (slot == JOB_LIMIT) return Fail(env, "The WebAssembly job queue is full");

  Job* job = calloc(1, sizeof(*job));
  if (!job) return Fail(env, "Unable to allocate a WebAssembly job");
  job->guest = *guest;
  job->origin = guest;
  job->pool = pool;
  job->deadline = deadline;
  if (!PrepareJob(env, job, nargs, args)) {
    free(job->bytes);
    free(job);
    return NULL;
  }

  emacs_value handle = env->make_user_ptr(env, FinalizeJob, job);
  if (Pending(env)) {
    free(job->bytes);
    free(job);
    return NULL;
  }
  LockWorker(&executor.worker);
  EnqueueJob(lane, job, slot);
  UnlockWorker(&executor.worker);
  return handle;
}

static emacs_value SubmitJob(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                             void* data) {
  (void)data;
  Core* guest = GetCore(env, args[0]);
  return guest ? SubmitCall(env, guest, &executor, NULL, nargs, args) : NULL;
}

static emacs_value PollJob(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                           void* data) {
  (void)nargs;
  (void)data;
  Job* job = GetJob(env, args[0]);
  if (!job) return NULL;
  if (executor.worker.started) LockWorker(&executor.worker);
  bool pending = JobPending(job);
  if (!pending) DetachJob(job);
  if (executor.worker.started) UnlockWorker(&executor.worker);
  if (pending) return env->intern(env, "nil");
  const char* status;
  emacs_value value;
  switch (job->state) {
    case JOB_OK:
      status = "ok";
      value = job->nresults ? ConvertResult(env, NULL, &job->result)
                            : env->intern(env, "nil");
      break;
    case JOB_FAILED:
      status = job->problem.timeout ? "timeout" : "error";
      value =
          env->make_string(env, job->problem.text, strlen(job->problem.text));
      break;
    default: {
      emacs_value result = env->intern(env, "cancelled");
      return env->funcall(env, env->intern(env, "list"), 1, &result);
    }
  }
  if (Pending(env)) return NULL;
  emacs_value result[] = {env->intern(env, status), value};
  return env->funcall(env, env->intern(env, "list"), 2, result);
}

static emacs_value CancelJob(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                             void* data) {
  (void)nargs;
  (void)data;
  Job* job = GetJob(env, args[0]);
  if (!job) return NULL;
  if (!executor.worker.started) return env->intern(env, "nil");
  LockWorker(&executor.worker);
  bool accepted = RequestCancel(job);
  UnlockWorker(&executor.worker);
  return env->intern(env, accepted ? "t" : "nil");
}

static emacs_value JobRunning(emacs_env* env, ptrdiff_t nargs,
                              emacs_value* args, void* data) {
  (void)nargs;
  (void)data;
  Job* job = GetJob(env, args[0]);
  if (!job) return NULL;
  if (!executor.worker.started) return env->intern(env, "nil");
  bool running = false;
  LockWorker(&executor.worker);
  if (job->state == JOB_RUNNING) {
    Watchdog* timer = &job->guest.owner->timer;
    LockWorker(&timer->worker);
    running = timer->armed;
    UnlockWorker(&timer->worker);
  }
  UnlockWorker(&executor.worker);
  return env->intern(env, running ? "t" : "nil");
}

enum { POOL_WORKER_LIMIT = 8 };

typedef struct {
  Executor lane;
  Core guest;
} PoolWorker;

typedef struct Pool {
  struct Pool* next;
  wasmtime_module_t* module;
  size_t size;
  int64_t pages;
  PoolWorker workers[];
} Pool;

// Emacs owns the live pool list and aggregate worker budget.
static Pool* pools;
static size_t pool_workers;

static void ClosePool(Pool* pool) {
  if (!pool->module) return;
  if (executor.worker.started) {
    LockWorker(&executor.worker);
    for (size_t i = 0; i < JOB_LIMIT; i++) {
      if (slots[i] && slots[i]->pool == pool) {
        RequestCancel(slots[i]);
        slots[i] = NULL;
      }
    }
    for (size_t i = 0; i < pool->size; i++) {
      Worker* worker = &pool->workers[i].lane.worker;
      if (worker->started) {
        worker->stopping = true;
        WakeWorker(worker);
      }
    }
    UnlockWorker(&executor.worker);
  }
  for (size_t i = 0; i < pool->size; i++) {
    PoolWorker* worker = &pool->workers[i];
    if (worker->lane.worker.started) JoinWorker(&worker->lane.worker);
    CloseCore(&worker->guest);
  }
  wasmtime_module_delete(pool->module);
  pool->module = NULL;

  Pool** link = &pools;
  while (*link && *link != pool) link = &(*link)->next;
  if (*link) {
    *link = pool->next;
    pool->next = NULL;
    pool_workers -= pool->size;
  }
}

static void FinalizePool(void* pointer) {
  Pool* pool = pointer;
  ClosePool(pool);
  free(pool);
}

static Pool* GetPool(emacs_env* env, emacs_value handle) {
  return GetHandle(env, handle, FinalizePool,
                   "Expected a wasm-runtime pool handle");
}

static PoolWorker* GetPoolWorker(emacs_env* env, Pool* pool, emacs_value arg) {
  if (!pool->module) {
    Fail(env, "The reactor pool is closed");
    return NULL;
  }
  int64_t index;
  if (!ExtractSigned(env, arg, &index)) return NULL;
  if (index < 0 || (uintmax_t)index >= pool->size) {
    Fail(env, "Reactor pool worker index is out of range");
    return NULL;
  }
  return &pool->workers[index];
}

static emacs_value CreatePool(emacs_env* env, ptrdiff_t nargs,
                              emacs_value* args, void* data) {
  (void)nargs;
  (void)data;
  struct timespec until;
  if (!TimeoutValue(env, args[1], &until)) return NULL;
  int64_t pages, count;
  if (!ExtractSigned(env, args[2], &pages) ||
      !ExtractSigned(env, args[3], &count))
    return NULL;
  if (pages < 0 || pages > 1024)
    return Fail(env, "Expected a memory limit from 0 to 1024 pages");
  if (count < 1 || (uint64_t)count > POOL_WORKER_LIMIT - pool_workers)
    return Fail(env, "Reactor pools can use up to eight workers in total");

  size_t size;
  uint8_t* bytes = ReadInput(env, args[0], &size, NULL);
  if (!bytes) return NULL;
  Failure problem = {0};
  wasmtime_module_t* module = CompileReactor(bytes, size, &problem);
  free(bytes);
  if (!module) return SignalFailure(env, &problem);
  Pool* pool = calloc(1, sizeof(*pool) + count * sizeof(*pool->workers));
  if (!pool) {
    wasmtime_module_delete(module);
    return Fail(env, "Unable to allocate a WebAssembly pool");
  }
  pool->size = (size_t)count;
  pool->pages = pages;
  pool->module = module;
  if (!executor.worker.started &&
      !StartWorker(&executor.worker, ExecuteJobs, &executor)) {
    FinalizePool(pool);
    return Fail(env, "Unable to initialize the WebAssembly executor");
  }
  for (size_t i = 0; i < pool->size; i++) {
    PoolWorker* worker = &pool->workers[i];
    if (!InstantiateReactor(&worker->guest, module, until, pages, &problem)) {
      FinalizePool(pool);
      return SignalFailure(env, &problem);
    }
    if (!StartWorker(&worker->lane.worker, ExecuteJobs, &worker->lane)) {
      FinalizePool(pool);
      return Fail(env, "Unable to start a reactor pool worker");
    }
  }

  emacs_value handle = env->make_user_ptr(env, FinalizePool, pool);
  if (Pending(env)) {
    FinalizePool(pool);
    return NULL;
  }
  pool->next = pools;
  pools = pool;
  pool_workers += pool->size;
  return handle;
}

static emacs_value SubmitPoolJob(emacs_env* env, ptrdiff_t nargs,
                                 emacs_value* args, void* data) {
  (void)data;
  Pool* pool = GetPool(env, args[0]);
  if (!pool) return NULL;
  PoolWorker* worker = GetPoolWorker(env, pool, args[1]);
  return worker ? SubmitCall(env, &worker->guest, &worker->lane, pool,
                             nargs - 1, args + 1)
                : NULL;
}

static emacs_value ResetPoolWorker(emacs_env* env, ptrdiff_t nargs,
                                   emacs_value* args, void* data) {
  (void)nargs;
  (void)data;
  Pool* pool = GetPool(env, args[0]);
  if (!pool) return NULL;
  PoolWorker* worker = GetPoolWorker(env, pool, args[1]);
  if (!worker) return NULL;
  struct timespec until;
  if (!TimeoutValue(env, args[2], &until)) return NULL;
  Store* owner = worker->guest.owner;
  if (owner && atomic_load(&owner->busy))
    return Fail(env, "The reactor pool worker is busy");
  CloseCore(&worker->guest);
  Failure problem = {0};
  if (!InstantiateReactor(&worker->guest, pool->module, until, pool->pages,
                          &problem)) {
    CloseCore(&worker->guest);
    return SignalFailure(env, &problem);
  }
  return env->intern(env, "nil");
}

static emacs_value UnloadPool(emacs_env* env, ptrdiff_t nargs,
                              emacs_value* args, void* data) {
  (void)nargs;
  (void)data;
  Pool* pool = GetPool(env, args[0]);
  if (!pool) return NULL;
  ClosePool(pool);
  return env->intern(env, "nil");
}

static emacs_value ShutdownJobs(emacs_env* env, ptrdiff_t nargs,
                                emacs_value* args, void* data) {
  (void)nargs;
  (void)args;
  (void)data;
  if (executor.worker.started) {
    LockWorker(&executor.worker);
    for (size_t i = 0; i < JOB_LIMIT; i++) {
      if (slots[i]) RequestCancel(slots[i]);
    }
    UnlockWorker(&executor.worker);
    while (pools) ClosePool(pools);
    StopWorker(&executor.worker);
    memset(slots, 0, sizeof(slots));
  }
  return env->intern(env, "nil");
}

static emacs_value UnloadCore(emacs_env* env, ptrdiff_t nargs,
                              emacs_value* args, void* data) {
  (void)nargs;
  (void)data;
  Core* guest = GetCore(env, args[0]);
  if (!guest) return NULL;
  CloseCore(guest);
  return env->intern(env, "nil");
}

static emacs_value CountCores(emacs_env* env, ptrdiff_t nargs,
                              emacs_value* args, void* data) {
  (void)nargs;
  (void)args;
  (void)data;
  return env->make_integer(env, live_cores);
}

static emacs_value ClearCache(emacs_env* env, ptrdiff_t nargs,
                              emacs_value* args, void* data) {
  (void)nargs;
  (void)args;
  (void)data;
  while (cache_count) EvictModule();
  cache_hits = 0;
  cache_misses = 0;
  return env->intern(env, "nil");
}

static emacs_value CacheInfo(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                             void* data) {
  (void)nargs;
  (void)args;
  (void)data;
  emacs_value counters[] = {
      env->make_integer(env, cache_hits), env->make_integer(env, cache_misses),
      env->make_integer(env, cache_count), env->make_integer(env, cache_bytes)};
  return env->funcall(env, env->intern(env, "list"), 4, counters);
}

static emacs_value ModuleAbi(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                             void* data) {
  (void)nargs;
  (void)args;
  (void)data;
  return env->make_integer(env, 3);
}

static void Bind(emacs_env* env, const char* name, ptrdiff_t min, ptrdiff_t max,
                 emacs_value (*function)(emacs_env*, ptrdiff_t, emacs_value*,
                                         void*)) {
  if (Pending(env)) return;
  emacs_value args[] = {
      env->intern(env, name),
      env->make_function(env, min, max, function, NULL, NULL)};
  env->funcall(env, env->intern(env, "fset"), 2, args);
}

WASM_MODULE_EXPORT int emacs_module_init(struct emacs_runtime* runtime) {
  emacs_env* env = runtime->get_environment(runtime);
  Bind(env, "wasm--native-abi", 0, 0, ModuleAbi);
  Bind(env, "wasm--native-load", 4, 4, LoadCore);
  Bind(env, "wasm--native-load-reactor", 3, 3, LoadReactor);
  Bind(env, "wasm--native-call", 4, emacs_variadic_function, CallCore);
  Bind(env, "wasm--native-submit", 4, emacs_variadic_function, SubmitJob);
  Bind(env, "wasm--native-pool-create", 4, 4, CreatePool);
  Bind(env, "wasm--native-pool-submit", 5, emacs_variadic_function,
       SubmitPoolJob);
  Bind(env, "wasm--native-pool-reset", 3, 3, ResetPoolWorker);
  Bind(env, "wasm--native-pool-close", 1, 1, UnloadPool);
  Bind(env, "wasm--native-poll", 1, 1, PollJob);
  Bind(env, "wasm--native-cancel", 1, 1, CancelJob);
  Bind(env, "wasm--native-job-running-p", 1, 1, JobRunning);
  Bind(env, "wasm--native-shutdown", 0, 0, ShutdownJobs);
  Bind(env, "wasm--native-unload", 1, 1, UnloadCore);
  Bind(env, "wasm--native-live-cores", 0, 0, CountCores);
  Bind(env, "wasm--native-clear-cache", 0, 0, ClearCache);
  Bind(env, "wasm--native-cache-info", 0, 0, CacheInfo);
  return Pending(env) ? 1 : 0;
}
