# WebAssembly runtime priorities · 17 December 2026

At [930bd1f](https://github.com/rails-to-cosmos/wasm-runtime/tree/930bd1fa537fb4bf48a27e4cece161abc66c76c0), the next decision was whether to measure batch processing or reorganize the source tree. The [original assessment](https://github.com/rails-to-cosmos/wasm-runtime/blob/2e32dd6/docs/reports/2026-12-17-proposal-prioritization.md) records the proposal before implementation.

## Priorities

1. **Measure batch transfers.** The [native benchmarks](../perf/native.org) showed that a warm byte counter could run quickly. They left open how much time an Emacs caller would spend preparing input and reconstructing a large result. Compare equivalent Lisp and WebAssembly operations, including memory use and the costs of both fresh and reused instances. [M4 results](../perf/replay.org)
2. **Defer language-specific source directories.** The runtime has one C file and one Lisp file. Moving them would affect [source loading](../../README.org#L31-L35), [package staging](../../tools/stage-package.el) and [versioning](../../tools/bump-version.el). Reconsider when either implementation spans several files.

## Closed and historical items

| ID | Disposition | Evidence |
| --- | --- | --- |
| M1 | DONE | [Native execution and cleanup](../roadmap.org#L7-L13), [comparison with interpreter](../perf/native.org). |
| M2 | DONE | [6,623 executable commands in 21 suites](../../test/README.org), [typed calls](../perf/interface.org), [direct WAT loading](../perf/wat-load.org). |
| M3 | DONE | [Package checks](../../test/install.el), [platform evidence](../roadmap.org#L29-L35). Windows evidence belongs to the distribution milestone. |
| H1 | Superseded | [Pure Lisp interpreter](https://github.com/rails-to-cosmos/wasm-runtime/blob/6b7e96a/docs/roadmap.org) replaced by M1. M2 retains the coverage goal. |
| H2 | Withdrawn | [Verified F★ counter](https://github.com/rails-to-cosmos/wasm-runtime/blob/3dc5bcd/docs/roadmap.org) removed at the user's request. The WAT counter does not establish formal verification. |
