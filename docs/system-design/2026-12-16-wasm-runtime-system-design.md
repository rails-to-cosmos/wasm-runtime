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

`wasm-load` reads up to 16 MiB from a local file. The WebAssembly
binary signature takes precedence over the filename. For text with a
lowercase `.wat` suffix, the native module calls Wasmtime's
`wasmtime_wat2wasm` once per load. It checks the resulting binary
against the same size limit before compilation. A syntax error signals
`wasm-runtime-error` before an instance is created. No temporary file
or external tool is involved.

Both paths feed the same binary to validation and instantiation.
For example, the [memory writer](../../README.org) uses its converted
bytes again when compiled for the counter's engine. The loader releases
the converted bytes after the load attempt, including on failure.
Explicit traps keep Wasmtime from installing signal handlers in Emacs.
The deadline includes file I/O, text conversion and compilation.
Guest execution, including a start function, uses the store's watchdog.

When a module declares a memory import, the native module looks up its
module name in the supplied alist and resolves the named memory export.
It compiles the consumer for the provider's engine, then instantiates
in the provider's store. Wasmtime checks the import's type and limits.
Loads without imports still create independent stores.

The provider and its consumers share the same memory and can re-export
it. A store permits one memory, with a default cap of 256 pages and a
configurable maximum of 1024 pages. It keeps allocated instances until
the last core closes and allows 64 instance slots over its lifetime.
A handle is live while it owns a store reference. A failed load releases
that reference through the same cleanup path as an explicit unload.
Closing one handle leaves the other instances and their memory usable.

## Tracing a typed call

1. `wasm-call` resolves the export and checks the requested arguments
   and results against its Wasmtime signature before executing guest code.
   Integer widths are checked, and floating-point values are transferred
   as unsigned bits without converting them to Lisp floats.
2. Null references map to `nil`. A non-null function reference can only
   go back to its originating live core. Its handle retains the identity
   used for that check. External-reference integers map to store-local
   tokens rooted for the store's lifetime. Arguments and results occupy
   separate parts of one buffer. Up to four values fit on the stack, so
   a call such as `add(20, 22)` uses two input slots and one output slot
   without allocating a heap buffer. Larger calls allocate one buffer.
   Cleanup releases all temporary roots on success and failure.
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
names. `wasm-let*` binds each handle immediately so later modules can
import its memory. Both forms unload cores in reverse order on every
exit. If the second load fails, the first handle is released before
the error reaches the caller. The finalizer releases
unreachable handles. Closing the last handle joins the watchdog and
releases the store and engine.

See the [Lisp API and limits](../../README.org), [pinned suites](../../test/README.org)
and [performance reports](../perf/index.org).
