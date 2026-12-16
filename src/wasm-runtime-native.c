/* Wasmtime backend for wasm-runtime.el. */

#define _POSIX_C_SOURCE 200809L
#include <emacs-module.h>
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wasmtime.h>

#if WASMTIME_VERSION_MAJOR != 51 || WASMTIME_VERSION_MINOR != 0 || \
    WASMTIME_VERSION_PATCH != 0
#error "Build wasm-runtime against the Wasmtime 51.0.0 C API"
#endif

int plugin_is_GPL_compatible;

enum { BYTE_LIMIT = 16 * 1024 * 1024, FUEL_LIMIT = 10000000 };

typedef struct {
  char text[1024];
  bool timeout;
} Failure;

/* The worker touches only timer state and the engine's thread-safe epoch. */
typedef struct {
  pthread_mutex_t lock;
  pthread_cond_t wake;
  pthread_t thread;
  bool started;
  bool stopping;
  bool armed;
  struct timespec deadline;
  wasm_engine_t* engine;
} Watchdog;

typedef struct {
  wasm_engine_t* engine;
  wasmtime_store_t* store;
  wasmtime_context_t* context;
  wasmtime_instance_t instance;
  Watchdog timer;
  bool live;
} Core;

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

static emacs_value Fail(emacs_env* env, const char* message) {
  Failure problem = {0};
  snprintf(problem.text, sizeof(problem.text), "%s", message);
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
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return now;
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

static int WaitUntil(Watchdog* timer) {
#ifdef __APPLE__
  struct timespec now = MonotonicNow();
  struct timespec remaining = {
      .tv_sec = timer->deadline.tv_sec - now.tv_sec,
      .tv_nsec = timer->deadline.tv_nsec - now.tv_nsec};
  if (remaining.tv_nsec < 0) {
    remaining.tv_sec--;
    remaining.tv_nsec += 1000000000L;
  }
  if (remaining.tv_sec < 0) return ETIMEDOUT;
  return pthread_cond_timedwait_relative_np(&timer->wake, &timer->lock,
                                            &remaining);
#else
  return pthread_cond_timedwait(&timer->wake, &timer->lock, &timer->deadline);
#endif
}

static void* WatchDeadline(void* data) {
  Watchdog* timer = data;
  pthread_mutex_lock(&timer->lock);
  while (!timer->stopping) {
    if (!timer->armed) {
      pthread_cond_wait(&timer->wake, &timer->lock);
    } else if (WaitUntil(timer) == ETIMEDOUT && timer->armed &&
               Expired(timer->deadline)) {
      timer->armed = false;
      wasmtime_engine_increment_epoch(timer->engine);
    }
  }
  pthread_mutex_unlock(&timer->lock);
  return NULL;
}

static bool StartWatchdog(Watchdog* timer, wasm_engine_t* engine) {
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
  timer->engine = engine;
  if (pthread_create(&timer->thread, NULL, WatchDeadline, timer) != 0) {
    pthread_mutex_destroy(&timer->lock);
    pthread_cond_destroy(&timer->wake);
    return false;
  }
  timer->started = true;
  return true;
}

static void StopWatchdog(Watchdog* timer) {
  if (!timer->started) return;
  pthread_mutex_lock(&timer->lock);
  timer->stopping = true;
  pthread_cond_signal(&timer->wake);
  pthread_mutex_unlock(&timer->lock);
  pthread_join(timer->thread, NULL);
  pthread_cond_destroy(&timer->wake);
  pthread_mutex_destroy(&timer->lock);
  timer->started = false;
}

static bool BeginExecution(Core* guest, struct timespec until,
                           Failure* problem) {
  if (Expired(until)) {
    *problem =
        (Failure){.text = "WebAssembly deadline expired", .timeout = true};
    return false;
  }
  wasmtime_error_t* error =
      wasmtime_context_set_fuel(guest->context, FUEL_LIMIT);
  if (error) {
    CaptureFailure(problem, error, NULL);
    return false;
  }
  Watchdog* timer = &guest->timer;
  pthread_mutex_lock(&timer->lock);
  wasmtime_context_set_epoch_deadline(guest->context, 1);
  timer->deadline = until;
  timer->armed = true;
  pthread_cond_signal(&timer->wake);
  pthread_mutex_unlock(&timer->lock);
  return true;
}

static bool EndExecution(Core* guest, struct timespec until, bool success,
                         Failure* problem) {
  Watchdog* timer = &guest->timer;
  pthread_mutex_lock(&timer->lock);
  timer->armed = false;
  pthread_cond_signal(&timer->wake);
  pthread_mutex_unlock(&timer->lock);
  if (Expired(until)) {
    *problem =
        (Failure){.text = "WebAssembly deadline expired", .timeout = true};
    return false;
  }
  return success;
}

static void CloseCore(Core* guest) {
  StopWatchdog(&guest->timer);
  if (guest->store) {
    wasmtime_store_delete(guest->store);
    guest->store = NULL;
  }
  if (guest->engine) {
    wasm_engine_delete(guest->engine);
    guest->engine = NULL;
  }
  if (guest->live) {
    guest->live = false;
    live_cores--;
  }
}

static void FinalizeCore(void* pointer) {
  Core* guest = pointer;
  CloseCore(guest);
  free(guest);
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

static uint8_t* ReadModule(const char* path, size_t* size) {
  FILE* file = fopen(path, "rb");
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

static bool Instantiate(Core* guest, uint8_t* bytes, size_t size,
                        struct timespec until, Failure* problem) {
  wasm_config_t* config = wasm_config_new();
  if (!config) {
    snprintf(problem->text, sizeof(problem->text),
             "Unable to create Wasmtime config");
    return false;
  }
  wasmtime_config_signals_based_traps_set(config, false);
  wasmtime_config_consume_fuel_set(config, true);
  wasmtime_config_epoch_interruption_set(config, true);
  guest->engine = wasm_engine_new_with_config(config);
  if (!guest->engine) {
    snprintf(problem->text, sizeof(problem->text),
             "Unable to create Wasmtime engine");
    return false;
  }

  wasmtime_module_t* module = NULL;
  wasmtime_error_t* error =
      wasmtime_module_new(guest->engine, bytes, size, &module);
  if (error) {
    CaptureFailure(problem, error, NULL);
    return false;
  }
  guest->store = wasmtime_store_new(guest->engine, NULL, NULL);
  if (!guest->store || !StartWatchdog(&guest->timer, guest->engine)) {
    snprintf(problem->text, sizeof(problem->text),
             "Unable to create Wasmtime store or watchdog");
    wasmtime_module_delete(module);
    return false;
  }
  guest->context = wasmtime_store_context(guest->store);
  wasmtime_store_limiter(guest->store, BYTE_LIMIT, 65536, 1, 16, 1);
  if (!BeginExecution(guest, until, problem)) {
    wasmtime_module_delete(module);
    return false;
  }
  wasm_trap_t* trap = NULL;
  error = wasmtime_instance_new(guest->context, module, NULL, 0,
                                &guest->instance, &trap);
  wasmtime_module_delete(module);
  bool ok = !error && !trap;
  if (!ok) CaptureFailure(problem, error, trap);
  return EndExecution(guest, until, ok, problem);
}

static emacs_value LoadCore(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                            void* data) {
  (void)nargs;
  (void)data;
  struct timespec until;
  if (!TimeoutValue(env, args[1], &until)) return NULL;
  ptrdiff_t path_size;
  char* path = CopyUtf8(env, args[0], &path_size);
  if (!path) return NULL;
  size_t size = 0;
  uint8_t* bytes =
      strlen(path) == (size_t)path_size - 1 ? ReadModule(path, &size) : NULL;
  free(path);
  if (!bytes)
    return Fail(env,
                "Unable to read a nonempty WebAssembly binary up to 16 MiB");
  Core* guest = calloc(1, sizeof(*guest));
  if (!guest) {
    free(bytes);
    return Fail(env, "Unable to allocate a wasm-runtime core");
  }
  Failure problem = {0};
  bool ok = Instantiate(guest, bytes, size, until, &problem);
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
  guest->live = true;
  live_cores++;
  return handle;
}

static bool GetExport(Core* guest, const char* name, size_t length,
                      wasmtime_extern_kind_t kind, wasmtime_extern_t* item) {
  if (!wasmtime_instance_export_get(guest->context, &guest->instance, name,
                                    length, item))
    return false;
  if (item->kind == kind) return true;
  wasmtime_extern_delete(item);
  return false;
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
  wasm_memorytype_t* type = wasmtime_memory_type(guest->context, memory);
  bool supported =
      !wasmtime_memorytype_is64(type) && !wasmtime_memorytype_isshared(type);
  wasm_memorytype_delete(type);
  return supported;
}

static wasmtime_val_t I32(int32_t value) {
  return (wasmtime_val_t){.kind = WASMTIME_I32, .of.i32 = value};
}

static bool Run(Core* guest, const wasmtime_func_t* function,
                wasmtime_val_t* args, size_t nargs, wasmtime_val_t* result,
                Failure* problem) {
  wasm_trap_t* trap = NULL;
  wasmtime_error_t* error = wasmtime_func_call(
      guest->context, function, args, nargs, result, result ? 1 : 0, &trap);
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

static wasmtime_valtype_kind_t ValueTypeKind(const wasm_valtype_t* type) {
  // The legacy wasm_valtype_kind cannot represent all Wasmtime types.
  wasmtime_valtype_t native;
  wasmtime_valtype_new(type, &native);
  wasmtime_valtype_kind_t kind = native.kind;
  wasmtime_valtype_delete(&native);
  return kind;
}

static bool ResolveBufferAbi(Core* guest, BufferAbi* abi) {
  if (!GetMemory(guest, &abi->memory) ||
      !GetFunction(guest, "og_alloc", 8, &abi->alloc) ||
      !GetFunction(guest, "og_free", 7, &abi->release))
    return false;
  wasm_functype_t* alloc = wasmtime_func_type(guest->context, &abi->alloc);
  wasm_functype_t* release = wasmtime_func_type(guest->context, &abi->release);
  const wasm_valtype_vec_t* ap = wasm_functype_params(alloc);
  const wasm_valtype_vec_t* ar = wasm_functype_results(alloc);
  const wasm_valtype_vec_t* rp = wasm_functype_params(release);
  const wasm_valtype_vec_t* rr = wasm_functype_results(release);
  bool ok = ap->size == 1 && ar->size == 1 && rp->size == 2 && rr->size == 0 &&
            ValueTypeKind(ap->data[0]) == WASMTIME_VALTYPE_KIND_I32 &&
            ValueTypeKind(ar->data[0]) == WASMTIME_VALTYPE_KIND_I32 &&
            ValueTypeKind(rp->data[0]) == WASMTIME_VALTYPE_KIND_I32 &&
            ValueTypeKind(rp->data[1]) == WASMTIME_VALTYPE_KIND_I32;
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
                          wasmtime_val_t* result, const uint8_t* bytes,
                          size_t size, Failure* problem) {
  args[1] = I32((int32_t)size);
  if (!Run(guest, &abi->alloc, args + 1, 1, args, problem)) return false;

  size_t offset = (uint32_t)args[0].of.i32;
  size_t length = wasmtime_memory_data_size(guest->context, &abi->memory);
  bool ok = offset <= length && size <= length - offset;
  if (ok) {
    if (size)
      memcpy(wasmtime_memory_data(guest->context, &abi->memory) + offset, bytes,
             size);
    ok = Run(guest, function, args, nargs, result, problem);
  } else {
    snprintf(problem->text, sizeof(problem->text),
             "Guest allocation is out of memory bounds");
  }

  if (!problem->timeout) {
    Failure cleanup = {0};
    if (!Run(guest, &abi->release, args, 2, NULL, &cleanup)) {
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

static bool ConvertArguments(emacs_env* env, const wasm_valtype_vec_t* params,
                             size_t leading, wasmtime_val_t* values,
                             emacs_value* args) {
  for (size_t i = leading; i < params->size; i++) {
    emacs_value arg = args[i - leading];
    wasmtime_valtype_kind_t kind = ValueTypeKind(params->data[i]);
    if (kind != WASMTIME_VALTYPE_KIND_I32 &&
        kind != WASMTIME_VALTYPE_KIND_I64) {
      Fail(env,
           "Expected signed integer arguments matching the Wasm signature");
      return false;
    }
    intmax_t value = env->extract_integer(env, arg);
    if (Pending(env)) {
      env->non_local_exit_clear(env);
      Fail(env, "Expected a Lisp integer within signed i64 range");
      return false;
    }
    if (kind == WASMTIME_VALTYPE_KIND_I32) {
      if (value < INT32_MIN || value > INT32_MAX) {
        Fail(env, "WebAssembly integer argument exceeds signed i32 range");
        return false;
      }
      values[i] = I32((int32_t)value);
    } else {
      values[i] =
          (wasmtime_val_t){.kind = WASMTIME_I64, .of.i64 = (int64_t)value};
    }
  }
  return true;
}

static emacs_value CallCore(emacs_env* env, ptrdiff_t nargs, emacs_value* args,
                            void* data) {
  (void)data;
  struct timespec until;
  if (!TimeoutValue(env, args[2], &until)) return NULL;
  Core* guest = GetCore(env, args[0]);
  if (!guest) return NULL;
  if (!guest->live) return Fail(env, "The core is unloaded");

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
  wasm_functype_t* type = wasmtime_func_type(guest->context, &function);
  const wasm_valtype_vec_t* params = wasm_functype_params(type);
  const wasm_valtype_vec_t* results = wasm_functype_results(type);
  size_t nresults = results->size;
  wasmtime_valtype_kind_t output_kind = nresults == 1
                                            ? ValueTypeKind(results->data[0])
                                            : WASMTIME_VALTYPE_KIND_I32;
  if (params->size != count ||
      (byte_call &&
       (ValueTypeKind(params->data[0]) != WASMTIME_VALTYPE_KIND_I32 ||
        ValueTypeKind(params->data[1]) != WASMTIME_VALTYPE_KIND_I32)) ||
      nresults > 1 ||
      (output_kind != WASMTIME_VALTYPE_KIND_I32 &&
       output_kind != WASMTIME_VALTYPE_KIND_I64)) {
    wasm_functype_delete(type);
    return Fail(env,
                "Unsupported WebAssembly call signature or argument count");
  }
  wasmtime_val_t* values = count ? calloc(count, sizeof(*values)) : NULL;
  if (count && !values) {
    wasm_functype_delete(type);
    return Fail(env, "Unable to allocate WebAssembly call arguments");
  }
  bool ok = ConvertArguments(env, params, leading, values, args + 4);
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
           size <= BYTE_LIMIT;
      if (!ok && !Pending(env)) Fail(env, "Invalid or oversized byte buffer");
    }
  }

  Failure problem = {0};
  wasmtime_val_t storage;
  wasmtime_val_t* result = nresults ? &storage : NULL;
  if (ok) {
    ok = BeginExecution(guest, until, &problem);
    if (ok) {
      ok = byte_call ? RunWithBuffer(guest, &function, &abi, values, count,
                                     result, bytes, size, &problem)
                     : Run(guest, &function, values, count, result, &problem);
      ok = EndExecution(guest, until, ok, &problem);
    }
  }
  free(values);
  free(bytes);
  if (!ok) {
    if (problem.timeout) CloseCore(guest);
    return SignalFailure(env, &problem);
  }
  if (result)
    return env->make_integer(env, output_kind == WASMTIME_VALTYPE_KIND_I64
                                      ? result->of.i64
                                      : result->of.i32);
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

static void Bind(emacs_env* env, const char* name, ptrdiff_t min, ptrdiff_t max,
                 emacs_value (*function)(emacs_env*, ptrdiff_t, emacs_value*,
                                         void*)) {
  if (Pending(env)) return;
  emacs_value args[] = {
      env->intern(env, name),
      env->make_function(env, min, max, function, NULL, NULL)};
  env->funcall(env, env->intern(env, "fset"), 2, args);
}

int emacs_module_init(struct emacs_runtime* runtime) {
  emacs_env* env = runtime->get_environment(runtime);
  Bind(env, "wasm--native-load", 2, 2, LoadCore);
  Bind(env, "wasm--native-call", 4, emacs_variadic_function, CallCore);
  Bind(env, "wasm--native-unload", 1, 1, UnloadCore);
  Bind(env, "wasm--native-live-cores", 0, 0, CountCores);
  return Pending(env) ? 1 : 0;
}
