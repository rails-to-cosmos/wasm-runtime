#include "../src/wasm-runtime-native.c"

#undef NDEBUG
#include <assert.h>
#ifndef _WIN32
#include <sched.h>
#endif

static Core NewTestCore(wasmtime_module_t* module) {
  Failure problem = {0};
  Core guest = {.owner = NewStore(&problem)};
  assert(guest.owner);
  assert(InitializeStore(guest.owner, 1, &problem));
  struct timespec until = MakeDeadline(30);
  assert(BeginExecution(guest.owner, until, &problem));
  assert(InstantiateModule(&guest, module, NULL, 0, &problem));
  assert(EndExecution(guest.owner, true, &problem));
  return guest;
}

typedef struct {
  bool entered;
  bool released;
} TestGate;

static wasm_trap_t* GateCall(void* data, wasmtime_caller_t* caller,
                             const wasmtime_val_t* args, size_t nargs,
                             wasmtime_val_t* results, size_t nresults) {
  (void)caller;
  (void)args;
  (void)nargs;
  (void)results;
  (void)nresults;
  TestGate* gate = data;
  LockWorker(&executor.worker);
  gate->entered = true;
  WakeWorker(&executor.worker);
  while (!gate->released) WaitForWake(&executor.worker, &executor.worker);
  UnlockWorker(&executor.worker);
  return NULL;
}

static bool WatchdogWoke(Store* owner) {
  Watchdog* timer = &owner->timer;
  const struct timespec until = MakeDeadline(5);
  do {
    LockWorker(&timer->worker);
    // Cancellation sets an expired wake time. The watchdog moves it into
    // the future only after incrementing the engine epoch.
    bool woke = !Expired(timer->wake_at);
    UnlockWorker(&timer->worker);
    if (woke) return true;
#ifdef _WIN32
    Sleep(0);
#else
    sched_yield();
#endif
  } while (!Expired(until));
  return false;
}

static void CheckJobCancellation(Core* healthy, const wasmtime_func_t* answer,
                                 wasmtime_module_t* idle_module,
                                 bool unload_origin) {
  const char wat[] =
      "(module (import \"test\" \"gate\" (func $gate))"
      " (func (export \"run\") call $gate (loop $again br $again)))";
  wasm_byte_vec_t bytes;
  assert(!wasmtime_wat2wasm(wat, sizeof(wat) - 1, &bytes));
  Failure problem = {0};
  wasmtime_module_t* module =
      CompileModule((const uint8_t*)bytes.data, bytes.size, &problem);
  assert(module);
  wasm_byte_vec_delete(&bytes);

  Core core = {.owner = NewStore(&problem)};
  assert(core.owner && InitializeStore(core.owner, 1, &problem));
  TestGate gate = {0};
  wasmtime_extern_t gate_import = {.kind = WASMTIME_EXTERN_FUNC};
  wasm_functype_t* type = wasm_functype_new_0_0();
  wasmtime_func_new(core.owner->context, type, GateCall, &gate, NULL,
                    &gate_import.of.func);
  wasm_functype_delete(type);
  struct timespec until = MakeDeadline(30);
  assert(BeginExecution(core.owner, until, &problem));
  assert(InstantiateModule(&core, module, &gate_import, 1, &problem));
  assert(EndExecution(core.owner, true, &problem));
  wasmtime_module_delete(module);

  Job running = {.guest = core, .origin = &core, .deadline = until};
  Job queued = {.guest = *healthy,
                .origin = healthy,
                .function = *answer,
                .nresults = 1,
                .deadline = until};
  Core pending = NewTestCore(idle_module);
  Job* abandoned = calloc(1, sizeof(*abandoned));
  assert(abandoned);
  *abandoned = (Job){
      .guest = pending, .origin = &pending, .nresults = 1, .deadline = until};
  assert(GetFunction(&pending, "answer", 6, &abandoned->function));
  Store* shared = core.owner;
  Core sibling = {.owner = shared};
  atomic_fetch_add(&shared->references, 2);
  live_cores += 2;
  assert(GetFunction(&core, "run", 3, &running.function));
  assert(StartWorker(&executor.worker, ExecuteJobs, &executor));
  LockWorker(&executor.worker);
  EnqueueJob(&executor, &running, 0);
  EnqueueJob(&executor, &queued, 1);
  EnqueueJob(&executor, abandoned, 2);
  assert(RequestCancel(&queued));
  while (!gate.entered) WaitForWake(&executor.worker, &executor.worker);
  assert(StoreUnavailable(sibling.owner) && running.state == JOB_RUNNING);
  assert(StoreUnavailable(healthy->owner) && queued.state == JOB_QUEUED);
  assert(abandoned->state == JOB_QUEUED);
  UnlockWorker(&executor.worker);

  FinalizeJob(abandoned);
  CloseCore(&sibling);
  assert(!atomic_load(&shared->cancelled));
  if (unload_origin) CloseCore(&core);
  LockWorker(&executor.worker);
  if (!unload_origin) assert(RequestCancel(&running));
  assert(atomic_load(&shared->cancelled));
  assert(!RequestCancel(&running));
  assert(WatchdogWoke(shared));
  gate.released = true;
  WakeWorker(&executor.worker);
  UnlockWorker(&executor.worker);

  StopWorker(&executor.worker);
  assert(running.state == JOB_CANCELLED && queued.state == JOB_CANCELLED);
  assert(strstr(running.problem.text, "WebAssembly job cancelled"));
  assert(StoreUnavailable(shared));
  assert(slots[2] == NULL);
  assert(!StoreUnavailable(pending.owner));
  assert(!healthy->owner->poisoned);
  assert(!atomic_load(&healthy->owner->busy));
  DetachJob(&running);
  DetachJob(&queued);
  if (!unload_origin) CloseCore(&core);
  ReleaseStore(shared);
  ReleaseStore(pending.owner);
}

int main(void) {
  const char wat[] =
      "(module (func (export \"answer\") (result i32) i32.const 42))";
  wasm_byte_vec_t bytes;
  assert(!wasmtime_wat2wasm(wat, sizeof(wat) - 1, &bytes));
  Failure problem = {0};
  wasmtime_module_t* module =
      CompileModule((const uint8_t*)bytes.data, bytes.size, &problem);
  assert(module);
  wasm_byte_vec_delete(&bytes);

  Core expired = NewTestCore(module);
  Core healthy = NewTestCore(module);
  wasmtime_func_t expired_func, healthy_func;
  assert(GetFunction(&expired, "answer", 6, &expired_func));
  assert(GetFunction(&healthy, "answer", 6, &healthy_func));

  struct timespec until = MakeDeadline(30);
  assert(BeginExecution(expired.owner, until, &problem));
  assert(BeginExecution(healthy.owner, until, &problem));

  // Arrange expiry in one store and deliver its watchdog wake to both.
  // Inject the wake directly so scheduler timing cannot determine the result.
  expired.owner->deadline = (struct timespec){0};
  wasmtime_engine_increment_epoch(engine);
  wasmtime_val_t result;
  assert(!Run(&expired, &expired_func, NULL, 0, &result, 1, &problem));
  assert(!EndExecution(expired.owner, false, &problem));
  assert(problem.timeout);
  ReleaseStore(expired.owner);

  problem = (Failure){0};
  assert(Run(&healthy, &healthy_func, NULL, 0, &result, 1, &problem));
  assert(EndExecution(healthy.owner, true, &problem));
  assert(result.kind == WASMTIME_I32 && result.of.i32 == 42);
  CheckJobCancellation(&healthy, &healthy_func, module, false);
  CheckJobCancellation(&healthy, &healthy_func, module, true);
  wasmtime_module_delete(module);
  ReleaseStore(healthy.owner);
  while (cache_count) EvictModule();
  wasm_engine_delete(engine);
}
