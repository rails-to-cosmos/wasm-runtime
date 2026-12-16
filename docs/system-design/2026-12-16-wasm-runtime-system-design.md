# How wasm-runtime executes a call

The [Lisp interface](../../wasm-runtime.el) loads the
[dynamic module](../../src/wasm-runtime-native.c) from `native/` in
packages or beside the Lisp file in source checkouts. The module links
Wasmtime statically and runs synchronously inside Emacs without a
helper process. Each Lisp handle holds an Emacs user pointer to an
instance. Unlinked instances get their own store, engine and watchdog.

## Loading and upgrading the native module

The package builder keeps the archive's standard Emacs name and places
it in an OS and CPU directory. It records source file digests and the
compiled module's digest in the package and writes an archive checksum
alongside the tarball.

On the first runtime call, Emacs checks the installed package's platform
and module digest before loading the library. It then checks the
module's ABI and remembers the loaded directory and ABI for the rest
of the session. A Lisp wrapper from another package directory or ABI
requires a restart, since existing native handles refer to the module
that created them. Source checkouts can load locally built modules using
the same ABI check.

## Loading and sharing memory

`wasm-load` reads and compiles a local binary. Explicit traps keep
Wasmtime from installing signal handlers in Emacs. Wasmtime validates
the module and runs any start function. The deadline covers file I/O and
compilation, with a check after synchronous compilation returns.

When a module declares a memory import, the native module looks up its
module name in the supplied alist and resolves the named memory export.
It compiles the consumer for the provider's engine, then instantiates
in the provider's store. Wasmtime checks the import's type and limits.
Loads without imports still create independent stores.

The provider and its consumers share the same memory and can re-export
it. A store permits one memory, with a default cap of 256 pages and a
configurable maximum of 1024 pages. It keeps allocated instances until
the last core closes and allows 64 instance slots over its lifetime.
Closing one handle leaves the other instances and their memory usable.

## Tracing a typed call

1. `wasm-call` resolves the export and checks the requested arguments
   and results against its Wasmtime signature before executing guest code.
   Integer widths are checked, and floating-point values are transferred
   as unsigned bits without converting them to Lisp floats.
2. Null references map to `nil`. A non-null function reference can only
   go back to its originating live core. Its handle retains the identity
   used for that check. External-reference integers map to store-local
   tokens rooted for the store's lifetime. Each invocation releases its
   temporary argument and result roots after conversion.
3. The native module sets fuel and the relative epoch deadline, then
   arms the store's watchdog. The watchdog uses a monotonic clock,
   advances only its engine's epoch and never calls Emacs. Completion
   disarms it. Windows uses a native condition variable and performance
   counter for this watchdog and opens guest paths as UTF-16. Results
   are returned in declared order.
4. For a leading unibyte buffer, the module checks the store's memory
   limit and the allocator signatures before invoking the allocator.
   It copies the bytes within the validated allocation and passes
   its pointer and length. It calls `og_free` after return or an
   ordinary trap.

Ordinary traps preserve state changes. A deadline or fuel trap closes
only the affected instance handle, and prior writes remain visible
through linked cores. `wasm-let` loads cores in order before binding their
names. It unloads them in reverse order on every exit, including a
failed load. For example, if the second load fails, the first handle
is released before the error reaches the caller. The legacy
`with-wasm-core` macro expands to one binding. The finalizer releases
unreachable handles. Closing the last handle joins the watchdog and
releases the store and engine.

See the [Lisp API and limits](../../README.org), [pinned suites](../../test/README.org)
and [performance reports](../perf/index.org).
