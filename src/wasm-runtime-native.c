/* Wasmtime backend for wasm-runtime.el. */

#define _POSIX_C_SOURCE 200809L
#ifdef _WIN32
struct emacs_runtime;
__declspec(dllexport) int emacs_module_init(struct emacs_runtime*);
#endif
#include <emacs-module.h>
#include <limits.h>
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
#define WASM_MODULE_EXPORT __declspec(dllexport)
#else
#include <errno.h>
#include <pthread.h>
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

enum { BYTE_LIMIT = 16 * 1024 * 1024, FUEL_LIMIT = 10000000 };

typedef struct {
  char text[1024];
  bool timeout;
} Failure;

/* The worker touches only timer state and the engine's thread-safe epoch. */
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
  bool armed;
  struct timespec deadline;
  wasm_engine_t* engine;
} Watchdog;

typedef struct ExternToken {
  int64_t value;
  wasmtime_externref_t root;
  struct ExternToken* next;
} ExternToken;

// Cores sharing imports retain one store. Wasmtime owns their instances
// until the last core releases the store.
typedef struct {
  wasm_engine_t* engine;
  wasmtime_store_t* store;
  wasmtime_context_t* context;
  Watchdog timer;
  ExternToken* externrefs;
  size_t memory_limit;
  size_t cores;
} Store;

typedef struct {
  Store* owner;
  wasmtime_instance_t instance;
  size_t handles;
} Core;

typedef struct {
  Core* origin;
  wasmtime_func_t function;
} FuncRef;

static intmax_t live_cores;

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

static void LockWatchdog(Watchdog* timer) {
#ifdef _WIN32
  EnterCriticalSection(&timer->lock);
#else
  pthread_mutex_lock(&timer->lock);
#endif
}

static void UnlockWatchdog(Watchdog* timer) {
#ifdef _WIN32
  LeaveCriticalSection(&timer->lock);
#else
  pthread_mutex_unlock(&timer->lock);
#endif
}

static void WakeWatchdog(Watchdog* timer) {
#ifdef _WIN32
  WakeConditionVariable(&timer->wake);
#else
  pthread_cond_signal(&timer->wake);
#endif
}

static bool WaitUntil(Watchdog* timer) {
#ifdef _WIN32
  DWORD wait = INFINITE;
  if (timer->armed) {
    struct timespec remaining = Remaining(timer->deadline);
    if (remaining.tv_sec < 0) return true;
    uint64_t millis = (uint64_t)remaining.tv_sec * 1000 +
                      (uint64_t)(remaining.tv_nsec + 999999) / 1000000;
    wait = millis >= INFINITE ? INFINITE - 1 : (DWORD)millis;
  }
  return !SleepConditionVariableCS(&timer->wake, &timer->lock, wait) &&
         GetLastError() == ERROR_TIMEOUT;
#else
  if (!timer->armed) {
    pthread_cond_wait(&timer->wake, &timer->lock);
    return false;
  }
#ifdef __APPLE__
  struct timespec remaining = Remaining(timer->deadline);
  return remaining.tv_sec < 0 ||
         pthread_cond_timedwait_relative_np(&timer->wake, &timer->lock,
                                            &remaining) == ETIMEDOUT;
#else
  return pthread_cond_timedwait(&timer->wake, &timer->lock, &timer->deadline) ==
         ETIMEDOUT;
#endif
#endif
}

#ifdef _WIN32
static DWORD WINAPI WatchDeadline(void* data) {
#else
static void* WatchDeadline(void* data) {
#endif
  Watchdog* timer = data;
  LockWatchdog(timer);
  while (!timer->stopping) {
    if (WaitUntil(timer) && timer->armed && Expired(timer->deadline)) {
      timer->armed = false;
      wasmtime_engine_increment_epoch(timer->engine);
    }
  }
  UnlockWatchdog(timer);
  return 0;
}

static bool StartWatchdog(Watchdog* timer, wasm_engine_t* engine) {
  timer->engine = engine;
#ifdef _WIN32
  if (!InitializeCriticalSectionEx(&timer->lock, 0, 0)) return false;
  InitializeConditionVariable(&timer->wake);
  timer->thread = CreateThread(NULL, 0, WatchDeadline, timer, 0, NULL);
  if (!timer->thread) {
    DeleteCriticalSection(&timer->lock);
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
  int status = pthread_cond_init(&timer->wake, &attributes);
  pthread_condattr_destroy(&attributes);
  if (status != 0) return false;
  if (pthread_mutex_init(&timer->lock, NULL) != 0) {
    pthread_cond_destroy(&timer->wake);
    return false;
  }
  if (pthread_create(&timer->thread, NULL, WatchDeadline, timer) != 0) {
    pthread_mutex_destroy(&timer->lock);
    pthread_cond_destroy(&timer->wake);
    return false;
  }
#endif
  timer->started = true;
  return true;
}

static void StopWatchdog(Watchdog* timer) {
  if (!timer->started) return;
  LockWatchdog(timer);
  timer->stopping = true;
  WakeWatchdog(timer);
  UnlockWatchdog(timer);
#ifdef _WIN32
  WaitForSingleObject(timer->thread, INFINITE);
  CloseHandle(timer->thread);
  DeleteCriticalSection(&timer->lock);
#else
  pthread_join(timer->thread, NULL);
  pthread_cond_destroy(&timer->wake);
  pthread_mutex_destroy(&timer->lock);
#endif
  timer->started = false;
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
  Watchdog* timer = &owner->timer;
  LockWatchdog(timer);
  wasmtime_context_set_epoch_deadline(owner->context, 1);
  timer->deadline = until;
  timer->armed = true;
  WakeWatchdog(timer);
  UnlockWatchdog(timer);
  return true;
}

static bool EndExecution(Store* owner, struct timespec until, bool success,
                         Failure* problem) {
  Watchdog* timer = &owner->timer;
  LockWatchdog(timer);
  timer->armed = false;
  WakeWatchdog(timer);
  UnlockWatchdog(timer);
  return CheckDeadline(until, problem) && success;
}

static void ReleaseStore(Store* owner) {
  if (--owner->cores != 0) return;
  StopWatchdog(&owner->timer);
  for (ExternToken* token = owner->externrefs; token; token = token->next)
    wasmtime_externref_unroot(&token->root);
  if (owner->store) wasmtime_store_delete(owner->store);
  while (owner->externrefs) {
    ExternToken* token = owner->externrefs;
    owner->externrefs = token->next;
    free(token);
  }
  if (owner->engine) wasm_engine_delete(owner->engine);
  free(owner);
}

static void CloseCore(Core* guest) {
  if (!guest->owner) return;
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

static Core* GetCore(emacs_env* env, emacs_value handle) {
  if (!env->eq(env, env->type_of(env, handle), env->intern(env, "user-ptr")) ||
      env->get_user_finalizer(env, handle) != FinalizeCore) {
    Fail(env, "Expected a wasm-runtime core handle");
    return NULL;
  }
  return env->get_user_ptr(env, handle);
}

static char* CopyUtf8(emacs_env* env, emacs_value text, ptrdiff_t* size) {
  if (!env->copy_string_contents(env, text, NULL, size)) return NULL;
  char* result = malloc((size_t)*size);
  if (!result) {
    Fail(env, "Unable to allocate a string buffer");
    return NULL;
  }
  if (!env->copy_string_contents(env, text, result, size)) {
    free(result);
    return NULL;
  }
  return result;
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
  owner->cores = 1;
  wasm_config_t* config = wasm_config_new();
  if (config) {
    wasmtime_config_signals_based_traps_set(config, false);
    wasmtime_config_consume_fuel_set(config, true);
    wasmtime_config_epoch_interruption_set(config, true);
    // Keep host external references and exclude guest-created GC objects.
    wasmtime_config_wasm_gc_set(config, false);
    owner->engine = wasm_engine_new_with_config(config);
  }
  if (!owner->engine) {
    SetFailure(problem, "Unable to create Wasmtime engine");
    ReleaseStore(owner);
    return NULL;
  }
  return owner;
}

static wasmtime_module_t* CompileModule(Store* owner, const uint8_t* bytes,
                                        size_t size, Failure* problem) {
  wasmtime_module_t* module = NULL;
  wasmtime_error_t* error =
      wasmtime_module_new(owner->engine, bytes, size, &module);
  if (error) CaptureFailure(problem, error, NULL);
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
  if (!provider || !provider->owner ||
      !GetExport(provider, name->size ? name->data : "", name->size,
                 WASMTIME_EXTERN_MEMORY, memory)) {
    SetFailure(problem,
               "No live provider exports the requested WebAssembly memory");
    return NULL;
  }
  return provider;
}

static bool Instantiate(emacs_env* env, Core* guest, const uint8_t* bytes,
                        size_t size, struct timespec until, int64_t pages,
                        emacs_value bindings, Failure* problem) {
  Store* owner = NewStore(problem);
  if (!owner) return false;
  guest->owner = owner;
  live_cores++;
  wasmtime_module_t* module = CompileModule(owner, bytes, size, problem);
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
  if (provider) {
    wasmtime_module_delete(module);
    ReleaseStore(owner);
    owner = provider->owner;
    guest->owner = owner;
    owner->cores++;
    // Wasmtime requires the module and its imports to use the store's engine.
    module = CompileModule(owner, bytes, size, problem);
    if (!module) goto cleanup;
  } else {
    owner->store = wasmtime_store_new(owner->engine, NULL, NULL);
    if (!owner->store || !StartWatchdog(&owner->timer, owner->engine)) {
      SetFailure(problem, "Unable to create Wasmtime store or watchdog");
      goto cleanup;
    }
    owner->context = wasmtime_store_context(owner->store);
    owner->memory_limit = (size_t)pages * 65536;
    wasmtime_store_limiter(owner->store, (int64_t)owner->memory_limit, 65536,
                           64, 16, 1);
  }

  if (BeginExecution(owner, until, problem)) {
    wasm_trap_t* trap = NULL;
    wasmtime_error_t* error =
        wasmtime_instance_new(owner->context, module, count ? &memory : NULL,
                              count, &guest->instance, &trap);
    ok = !error && !trap;
    if (!ok) CaptureFailure(problem, error, trap);
    ok = EndExecution(owner, until, ok, problem);
  }

cleanup:
  if (module) wasmtime_module_delete(module);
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

static emacs_value LoadCore(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                            void* data) {
  (void)nargs;
  (void)data;
  struct timespec until;
  if (!TimeoutValue(env, args[1], &until)) return NULL;
  intmax_t pages = env->extract_integer(env, args[2]);
  if (Pending(env)) return NULL;
  if (pages < 0 || pages > 1024)
    return Fail(env, "Expected a memory limit from 0 to 1024 pages");
  ptrdiff_t path_size;
  char* path = CopyUtf8(env, args[0], &path_size);
  if (!path) return NULL;
  size_t path_length = (size_t)path_size - 1;
  bool wat = path_length >= 4 && memcmp(path + path_length - 4, ".wat", 4) == 0;
  size_t size = 0;
  uint8_t* bytes = strlen(path) == path_length ? ReadModule(path, &size) : NULL;
  free(path);
  if (!bytes)
    return Fail(env, "Unable to read a nonempty WebAssembly file up to 16 MiB");
  Core* guest = calloc(1, sizeof(*guest));
  if (!guest) {
    free(bytes);
    return Fail(env, "Unable to allocate a wasm-runtime core");
  }
  guest->handles = 1;
  Failure problem = {0};
  bool ok = InstantiateInput(env, guest, bytes, size, wat, until, pages,
                             args[3], &problem);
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
  wasmtime_extern_t item;
  if (!GetExport(guest, "memory", 6, WASMTIME_EXTERN_MEMORY, &item))
    return false;
  *memory = item.of.memory;
  wasmtime_extern_delete(&item);
  wasm_memorytype_t* type = wasmtime_memory_type(guest->owner->context, memory);
  bool supported =
      !wasmtime_memorytype_is64(type) && !wasmtime_memorytype_isshared(type);
  wasm_memorytype_delete(type);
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

static bool ResolveBufferAbi(Core* guest, BufferAbi* abi) {
  if (!GetMemory(guest, &abi->memory) ||
      !GetFunction(guest, "og_alloc", 8, &abi->alloc) ||
      !GetFunction(guest, "og_free", 7, &abi->release))
    return false;
  wasm_functype_t* alloc =
      wasmtime_func_type(guest->owner->context, &abi->alloc);
  wasm_functype_t* release =
      wasmtime_func_type(guest->owner->context, &abi->release);
  const wasm_valtype_vec_t* ap = wasm_functype_params(alloc);
  const wasm_valtype_vec_t* ar = wasm_functype_results(alloc);
  const wasm_valtype_vec_t* rp = wasm_functype_params(release);
  const wasm_valtype_vec_t* rr = wasm_functype_results(release);
  bool ok = ap->size == 1 && ar->size == 1 && rp->size == 2 && rr->size == 0 &&
            ValueKind(ap->data[0]) == WASMTIME_I32 &&
            ValueKind(ar->data[0]) == WASMTIME_I32 &&
            ValueKind(rp->data[0]) == WASMTIME_I32 &&
            ValueKind(rp->data[1]) == WASMTIME_I32;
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

  if (!problem->timeout) {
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
  if (!env->eq(env, env->type_of(env, arg), env->intern(env, "user-ptr")) ||
      env->get_user_finalizer(env, arg) != FinalizeFuncRef) {
    Fail(env, "Expected a WebAssembly function reference");
    return false;
  }
  FuncRef* reference = env->get_user_ptr(env, arg);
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

static emacs_value CallCore(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                            void* data) {
  (void)data;
  struct timespec until;
  if (!TimeoutValue(env, args[2], &until)) return NULL;
  Core* guest = GetCore(env, args[0]);
  if (!guest) return NULL;
  if (!guest->owner) return Fail(env, "The core is unloaded");

  ptrdiff_t name_size;
  char* name = CopyUtf8(env, args[1], &name_size);
  if (!name) return NULL;
  wasmtime_func_t function;
  bool found = GetFunction(guest, name, (size_t)name_size - 1, &function);
  free(name);
  if (!found) return Fail(env, "No exported function with that name");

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
    if (!ResolveBufferAbi(guest, &abi)) {
      Fail(
          env,
          "Byte arguments require exported 32-bit memory and og_alloc/og_free");
      ok = false;
    } else {
      ptrdiff_t length;
      bytes = (uint8_t*)CopyUtf8(env, args[3], &length);
      ok = bytes && DecodeBuffer(bytes, (size_t)length - 1, &size) &&
           size <= guest->owner->memory_limit;
      if (!ok && !Pending(env)) Fail(env, "Invalid or oversized byte buffer");
    }
  }

  Failure problem = {0};
  if (ok) {
    ok = BeginExecution(guest->owner, until, &problem);
    if (ok) {
      ok = byte_call ? RunWithBuffer(guest, &function, &abi, values, count,
                                     output, nresults, bytes, size, &problem)
                     : Run(guest, &function, values, count, output, nresults,
                           &problem);
      ok = EndExecution(guest->owner, until, ok, &problem);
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

static emacs_value ModuleAbi(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                             void* data) {
  (void)nargs;
  (void)args;
  (void)data;
  return env->make_integer(env, 1);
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
  Bind(env, "wasm--native-call", 4, emacs_variadic_function, CallCore);
  Bind(env, "wasm--native-unload", 1, 1, UnloadCore);
  Bind(env, "wasm--native-live-cores", 0, 0, CountCores);
  return Pending(env) ? 1 : 0;
}
