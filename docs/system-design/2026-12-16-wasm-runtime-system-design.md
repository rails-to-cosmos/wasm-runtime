# How wasm-runtime executes a call

The [Lisp interface](../../wasm-runtime.el) loads the
[dynamic module](../../src/wasm-runtime-native.c) from `native/` in
packages or beside the Lisp file in source checkouts. The module links
Wasmtime statically and runs synchronously inside Emacs without a
helper process. Each Lisp handle holds an Emacs user pointer to an
instance. Unlinked instances get their own store and watchdog. A
lazily created Wasmtime engine serves all loads in the Emacs process.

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

Both paths look up the exact binary bytes in a process-local cache
under the shared engine's configuration. Load `test/core.wat` twice
with `wasm-load`, then call `add` on the first instance. The second
instance still returns 0 from `get`. Its load reused compiled code
and allocated a fresh store. If you edit the file to change an
instruction, the next load reads and compiles the new binary. The
first two handles keep running their original code. A malformed edit
signals a load error and can be corrected and retried at the same path.

The cache retains at most 32 entries and 32 MiB of binary keys and
Wasmtime compilation images. A hit takes a reference and marks the
entry most recently used. Inserting a new entry evicts the least
recently used entries until both limits are satisfied. A compilation
too large for the cache can still be instantiated. Live instances
retain their code after eviction. The loader releases the converted
bytes after the load attempt, including on failure. Explicit traps
keep Wasmtime from installing signal handlers in Emacs. The deadline
includes file I/O, text conversion and compilation. Guest execution,
including a start function, uses the store's watchdog.
[Cache and loading checks](../../test/test-wasm-runtime.el)

When a module declares a memory import, the native module looks up its
module name in the supplied alist and resolves the named memory export.
For the [memory writer](../../README.org), the loader compiles or
looks up the consumer once and instantiates it in the provider's store.
Wasmtime checks the import's type and limits on each load.
Loads without imports still create independent stores.

The provider and its consumers share the same memory and can re-export
it. A store permits one memory, with a default cap of 256 pages and a
configurable maximum of 1024 pages. It keeps allocated instances until
the last core closes and allows 64 instance slots over its lifetime.
A handle is live while it owns a store reference. A failed load releases
that reference through the same cleanup path as an explicit unload.
Closing one handle leaves the other instances and their memory usable.

## Loading a WASI Preview 1 reactor

Build [the Go example](../../test/go-reactor/main.go) with
`GOOS=wasip1 GOARCH=wasm go build -buildmode=c-shared`, then load the
result with `wasm-load-reactor`. Calling `count_x` with the unibyte
string `axxa` returns 2. A second load starts with separate guest
state. The [README](../../README.org) shows the build, call and unload.

The Lisp wrapper validates the local file and configured limits and
passes the path to the native module. The native module reads the
binary through the same compilation cache and binds only the WASI
Preview 1 imports listed below. Each import must be a function with
the expected name and signature. The module rejects a start section,
a `_start` export, and a missing or wrongly typed `_initialize` export.
Each load repeats these checks and runs `_initialize` in a new store
with the requested memory limit, fuel and deadline before handing
Emacs the core handle. The core retains ownership of its store
reference after load. Opening the same bytes with `wasm-load` still
applies the ordinary import rules. The runtime reserves the initializer by function
identity, including export aliases and returned function references.

| Imports | Behavior |
|---|---|
| `args_get`, `args_sizes_get`, `environ_get`, `environ_sizes_get` | Empty arguments and environment |
| `clock_time_get` | Wall and monotonic clocks |
| `random_get` | OS randomness, up to 64 KiB per invocation and charged to the current call's fuel |
| `sched_yield` | Returns immediately |
| `fd_write` | Returns bad file descriptor |
| `poll_oneoff` | Returns operation unavailable immediately |
| `proc_exit` | Traps the guest |

The host callbacks that write data check the target range in the
reactor's non-shared 32-bit memory export. The profile supplies no
ambient authority to inspect files, inherit streams or access the
network. The native watchdog only advances the engine's epoch. A
load that fails validation, hits a trap or runs out of time or fuel
signals a Lisp error and closes the partially created core. A
corrected binary can be loaded again. After a successful load,
`wasm-call` and `wasm-unload` follow the ordinary handle lifecycle.

The [binary test fixture](../../test/reactor.wat) covers initialization
and the restricted imports without requiring Go. `make check-go`
builds the [Go example](../../test/go-reactor/main.go), verifies its
initializer and calls it with a binary buffer.

On the reference macOS arm64 machine, a cached Go reactor load
through the first scalar result took a median 0.685 ms after native
module setup. A first load with compilation took a median 250.299 ms.
Existing synchronous workloads stayed within 5% of the M5 baseline.
[Measurements and raw samples](../perf/cache.org)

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
   arms the store's watchdog. An expired watchdog advances the shared
   engine's epoch. A store that sees the advance compares its own
   deadline with the monotonic clock. For example, a store with time
   remaining refreshes its epoch threshold and keeps running. The
   expired store traps and signals `wasm-runtime-timeout`. Its watchdog
   keeps advancing the epoch at one-millisecond intervals until
   disarmed, so an epoch refresh racing with the initial wake cannot
   hide expiry. Windows uses a native condition variable and
   performance counter for this watchdog and opens guest paths as
   UTF-16. Results are returned in declared order.
   [Epoch isolation check](../../test/epoch-isolation.c)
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
releases the store. The engine and the bounded compiled cache remain
available for later loads in the same process.

See the [Lisp API and limits](../../README.org), [pinned suites](../../test/README.org)
and [performance reports](../perf/index.org).
