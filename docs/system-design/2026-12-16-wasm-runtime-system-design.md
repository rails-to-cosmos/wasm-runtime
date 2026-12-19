# How wasm-runtime executes a call

The [Lisp interface](../../wasm-runtime.el) loads the
[dynamic module](../../src/wasm-runtime-native.c) from `native/` in
packages or beside the Lisp file in source checkouts. The module links
Wasmtime statically and runs inside the Emacs process. Synchronous
calls use the Emacs thread, and background jobs use native workers. Emacs
user pointers identify core instances, function references, jobs and
pools. Unlinked instances get their own store and watchdog. A lazily
created Wasmtime engine serves all loads in the Emacs process.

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

During synchronous calls, ordinary traps preserve state changes.
A deadline or fuel trap closes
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

## Submitting a background call

Build the [Go reactor fixture](../../test/go-reactor/main.go) and load
it with `(setq example-core (wasm-load-reactor "/tmp/go-reactor.wasm"))`.
Submit `(wasm-submit example-core "count_x" (unibyte-string ?a ?x ?x ?a))`
and keep the core and returned job. A later `wasm-poll` returns `(ok 2)`. Polling
while work remains queued or running returns `nil`.

Submission on the Emacs thread resolves the export and validates its
signature. It copies numeric values and bytes to native storage, takes
a reference to the store, and reserves one of 16 job slots. One worker
takes queued jobs in submission order. For this job it uses the usual
buffer ABI to allocate guest memory, copy the four bytes, call the
export and release the allocation. The worker publishes the terminal
state under a mutex and relinquishes the store. Polling on the Emacs
thread converts the result to Lisp and frees the queue slot. Repeated
polls on a retained handle see the same terminal result.

| Condition | What the caller sees |
|---|---|
| All slots occupied, including terminal jobs awaiting polling | Submission fails. Poll a completed job and retry. |
| A job owns the requested store | Calls, submissions and memory linking on that store fail until completion. Other stores remain usable. |
| Cancellation or expiry before execution | The job reports `(cancelled)` or `(timeout MESSAGE)`. The store keeps its state. |
| Cancellation or expiry during execution | The watchdog wakes the store through the shared engine epoch. The worker rejects further calls and memory linking on that store, including linked siblings. Unload the affected cores and load fresh ones. |
| Guest trap without cancellation or expiry | The job reports `(error MESSAGE)`. The store becomes available again. |
| The originating core is unloaded or collected | The runtime requests cancellation and retains the store until the worker stops using it. A retained job can still be polled. |
| The last job handle is collected before polling | The runtime requests cancellation and frees the slot after completion. |
| `wasm-shutdown` or Emacs exit | The runtime cancels outstanding jobs, joins the worker and releases all slots. Retained handles keep their terminal results. New submissions can start another worker. |

The worker receives native data and never calls Emacs. Cancellation and
completion select one terminal outcome under the same mutex. A cancelled
store's deadline callback checks its own cancellation flag. The
watchdog keeps advancing the engine epoch until the worker disarms it,
so another store's wake and epoch update cannot defer cancellation
indefinitely. The Go fixture and integration tests exercise real guest
execution, byte copying, queue capacity and restart after shutdown.

The [job measurements](../perf/jobs.org) recorded a median 3 µs to
submit a scalar call. The 95th percentile from requesting cancellation
to reading the terminal result was 16 µs with immediate polling. If
you poll every 10 ms, the next poll can add about 10 ms or longer when
Emacs is busy.


## Running independent jobs in a reactor pool

Build the [Go reactor fixture](../../test/go-reactor/main.go) and
start with the example in the [README](../../README.org). Create a
pool of two workers and submit `count_x` on worker 0 with `axxa` and
on worker 1 with `xxx`. The two job handles eventually report
`(ok 2)` and `(ok 3)` respectively.

Creation reads the local file and obtains one compiled module through
the shared cache. The Emacs thread initializes a fresh restricted
WASI store for each worker before returning a pool handle. Each store
has the configured memory limit, independent linear memory and its
own epoch watchdog. At most eight pool stores are live at once, with
up to 64 MiB of configured linear memory per store. The cap excludes
compiled code, worker stacks and allocator overhead. The default job
worker remains available and supplies the shared queue mutex through
global shutdown.

Submission validates the export and copies arguments on the Emacs
thread. The shared mutex protects admission and publication of each
job. The two workers run guest instructions concurrently after
releasing that mutex. Each returns its result through the existing
polling API. Callers choose a worker index explicitly and may keep
input in that worker's guest memory for later calls. The default job
worker and all pools share a limit of 16 unacknowledged jobs. A job accepts
up to 1 MiB of decoded input and the native UTF-8 transfer allocation
can hold up to 2 MiB plus one terminating byte.

| Condition | What the caller sees |
|---|---|
| A worker is executing or has a job waiting | Submission and reset on that index fail. Poll the outstanding job or choose an idle worker for independent work. |
| A job completes or traps normally | Poll returns its terminal result. The worker retains its state and can accept another job. |
| Cancellation or timeout interrupts a running job | The affected worker rejects later calls. Other workers continue. Reset the affected index after acknowledgement to initialize fresh state from the retained compiled module. |
| Initialization fails during create or reset | Creation releases all partially created workers and stores. A failed reset leaves that index unavailable until reset succeeds again. |
| Pool close or collection | Cancellation requests go to every pending pool job before joining workers and releasing their stores and compiled module reference. Retained jobs remain pollable. |
| Global shutdown | Pending jobs are cancelled and all pools close before the shared queue mutex is released. Retained results stay pollable. |

The [pool comparison](../perf/pool.org) checked the result of every
32 KiB arithmetic call. For 384 requests with resident input, going
from one to four workers reduced elapsed time from 237.949 to
59.521 ms. Copying the input for every request took 280.636 and
95.925 ms respectively. The [pool tests](../../test/test-wasm-runtime.el)
exercise cancellation, reset and closing a pool with retained handles.

## Reading parallel results in input order

You have the [Go fixture](../../test/go-reactor/main.go) on disk and
two free workers. In the [ordered count example](../../README.org),
you call `wasm-pool-map` with `count_x` and three argument lists
containing `axxa`, `xxx` and `axxa`. Polling returns the counts
`(ok 2)`, `(ok 3)`, `(ok 2)`, then `:done`. The two copies of
`axxa` have distinct positions.

[Emacs Lisp](../../wasm-runtime.el) opens a private pool of two
workers and submits positions 0 and 1 before returning the map.
It uses at most as many workers as requests. Empty input produces
a finished map without loading a file. The caller owns the input
sequence and must leave it and its arguments unchanged. Each job
copies its own input at submission. The map captures the timeout
at creation and each job's clock starts when submitted.

Suppose worker 1 finishes first. Its result waits in its native job.
A poll checks only position 0 and returns `nil` while that job runs.
No third job can start yet. When you read position 0, the map reuses
worker 0 for position 2. The next poll delivers position 1 even if
position 2 has finished. The last result closes the pool. A timer
can drive these polls. If you stop polling, submissions stop too.

| What changes in the example | What you observe |
|---|---|
| The second argument list is invalid | Initial submission signals an error and closes the pool before returning a map. |
| The third argument list is invalid | The first two counts are still readable. Polling position 2 signals the submission error and closes the pool. |
| The second job traps, times out or is cancelled | After the first count, you receive the terminal job result once. Later work is discarded. Further polls return `:done`. |
| You call `wasm-map-cancel` while waiting for position 0 | Both workers stop, unread results are discarded and the next poll returns `:done`. Other pools continue. |

Use `unwind-protect` to cancel on early exit. Closing a map joins its
workers synchronously. Results already returned belong to the caller.
Retry by starting another map with the remaining independent inputs.
The [map tests](../../test/test-wasm-runtime.el) exercise the window
and cleanup. The [Go check](../../test/go-reactor/check.el) verifies
byte transfers against a compiled reactor.

The [ordered map benchmark](../perf/ordered-map.org) processed 384
copied 32 KiB requests in 270.658 ms with one worker and 93.403 ms
with four. Each input required the same amount of arithmetic.
