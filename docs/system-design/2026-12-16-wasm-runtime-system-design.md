# How wasm-runtime executes a call

The [Lisp interface](../../wasm-runtime.el) loads the adjacent
[dynamic module](../../src/wasm-runtime-native.c). The module links
Wasmtime statically and runs synchronously inside Emacs without a
helper process. Each Lisp handle holds an Emacs user pointer to one
engine, store, instance and watchdog.

## Loading and limits

`wasm-load` reads and compiles a local binary. Explicit traps keep
Wasmtime from installing signal handlers in Emacs. The store permits
one memory up to 16 MiB. Instantiation supplies no host imports.

The deadline includes file I/O and compilation. The module checks it
after synchronous compilation returns. Before instantiation or a call,
the module sets fuel and the relative epoch deadline, then arms the
watchdog. The watchdog uses a monotonic clock, advances only its own
engine's epoch and never calls Emacs. Completion disarms it.

## Counting a byte

1. `wasm-call` resolves the export and checks the signed integer
   parameters and result against the Wasmtime signature.
2. Lisp maps the leading unibyte string to Latin-1 code points.
   The module recovers the bytes through Emacs's UTF-8 API and
   checks guest memory and both allocator signatures.
3. After `og_alloc`, the module checks the range against current
   memory, copies the bytes and calls the counter with pointer,
   length and target byte.
4. The module calls `og_free` on return or ordinary trap. Ordinary traps
   preserve state changes. Fuel or deadline exhaustion discards the core.

`with-wasm-core` calls `wasm-unload` on return, error or quit.
Unload joins the watchdog and releases the store and engine.
The finalizer does the same for unreachable handles.

See the [API and limits](../../README.org), [tests](../../test/README.org)
and [measured load and call costs](../perf/native.org).
