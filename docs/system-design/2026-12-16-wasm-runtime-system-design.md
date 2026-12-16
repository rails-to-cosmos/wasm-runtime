# How wasm-runtime executes a call

The [interpreter](../../wasm-runtime.el) runs synchronously inside Emacs.
Each core owns its decoded functions, mutable globals and optional memory.
Each function call gets a local vector and an operand stack.

## Tracing a byte count

1. `wasm-load` reads a local binary, verifies the header and decodes each
   section within its bounds. It initializes globals and active data segments.
2. `wasm-call` resolves the export and checks the arguments. A leading byte
   string also requires the [guest memory and allocator exports](../../README.org).
3. The interpreter calls `og_alloc`, checks the range and copies the bytes.
   The [counter](../../README.org) reads each byte with `i32.load8_u` until
   the loop reaches the supplied length.
4. On return or trap, `og_free` releases the allocation. Traps preserve
   earlier writes. A timeout stops guest execution and discards the core.
   Reload the binary to restore its initial state.
5. On exit, `with-wasm-core` releases references to the module state.

The [API and limits](../../README.org) apply to trusted binaries.
[Build checks](../../Makefile) exercise the [fixtures](../../test/README.org).
