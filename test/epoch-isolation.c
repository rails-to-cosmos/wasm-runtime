#include "../src/wasm-runtime-native.c"

#undef NDEBUG
#include <assert.h>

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
  wasmtime_module_delete(module);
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
  ReleaseStore(healthy.owner);
  while (cache_count) EvictModule();
  wasm_engine_delete(engine);
}
