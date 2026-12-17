# Org Glance replay benchmark · 17 December 2026

The benchmark asks whether a WebAssembly guest can reduce a synthetic Org Glance log quickly enough to cover the cost of packing IDs, transferring batches and reconstructing records. The `--guest` run compares full Lisp replay with a freshly loaded guest and a reused guest. The `--check-guest` run compares returned states with the pinned Lisp reducer before interpreting timings. [Benchmark driver](../perf/replay-baseline.py) · [Performance report](../perf/replay.org)

## Replay a segmented log

Consider a sealed segment with A at sequence 99 and B at sequence 3. The open segment has an A tombstone, C, a B tombstone and a re-added A without a sequence. The scanner visits sealed segments in manifest order and the open segment last. The order and sequence fields in this example are fixed by the parity test. [Pinned scanner and reducer](https://github.com/rails-to-cosmos/org-glance/blob/10de14cfc9d3c5d1cb36e43460896531c382a42e/src/data/org-glance-graph.el#L390-L439) · [Fixture](../perf/replay-guest-test.el)

| Position | Segment | Record | Sequence |
|---:|---|---|---:|
| 0 | Sealed | A | 99 |
| 1 | Sealed | B | 3 |
| 2 | Open | A tombstone | 12 |
| 3 | Open | C | 4 |
| 4 | Open | B tombstone | 2 |
| 5 | Open | A re-added | |

Full Lisp replay tracks IDs in first-seen order and replaces each ID’s record with the latest one encountered. The guest path uses the same scanner. The adapter retains the decoded records in scan order, tracks distinct IDs for validation and computes the maximum sequence in Lisp. It sends a batch base and length-prefixed UTF-8 IDs through the existing byte call. The base is the absolute position of the batch’s first record. The runtime copies the bytes into guest scratch space. The guest copies each newly seen ID into its own table before scratch is released. Subsequent sightings update the position of that table entry. [Lisp adapter](../perf/replay-guest.el) · [Guest reducer](../perf/replay-guest.c) · [Runtime byte interface](../../README.org#count-a-byte)

The guest checks the total and returns the number of distinct IDs. A result call requests a page starting at a distinct-ID ordinal and returns 16 signed integers. Each integer names an absolute position in the retained records, with `-1` for unused slots. In this example the first page begins `[5, 4, 3]` followed by thirteen `-1` values. Lisp checks the reported cardinality against its own ID set, validates page length, index range and padding, and consumes each returned ID once. This checks coverage and treats guest output as untrusted across the API boundary. Separate parity tests check latest-record selection and first-seen order against Lisp. [Page export](../perf/replay-page.s) · [Validation and parity checks](../perf/replay-guest-test.el)

The returned state contains the re-added A, the B tombstone and C in that order. The raw count is six and the maximum sequence is 99 because the host considers every decoded record, including the overwritten first A. Both replay paths return the same state to the harness. All data lives in temporary fixtures and process memory.

## Limits, lifetime and errors

The experimental adapter accepts at most 8,192 records, 1,024 IDs per input batch and 255 UTF-8 bytes per ID. An empty log returns an empty state without fetching a result page. The scanner accepts a malformed final line without a trailing newline in the open segment as a torn append. Malformed sealed records and malformed complete open lines raise a JSON error.

The cold sample measures the guest load, reset, scan, reconstruction and scoped unload. The reused sample first replays a separate two-record fixture with the same instance and resets that instance inside the measured replay. A host error, invalid result or guest trap aborts the replay without returning a partial state. The runtime releases copied batch input on return or ordinary trap and the benchmark’s scoped binding unloads the guest on exit. A subsequent replay begins with a reset or a new instance and rereads the fixture. The harness detects a failed worker process and stops the run. [Scoped runtime calls](../../wasm-runtime.el) · [Failure and recovery checks](../perf/replay-guest-test.el)

## Measured outcome

On the 8,192-record workload with 16 hot IDs, the median scan took 8.043 ms in Lisp, 18.095 ms with a cold guest and 9.915 ms with a reused guest. The median paired increase for reuse was 1.846 ms. Both guest modes were slower and used more peak memory on all four workloads. The experiment supports keeping replay in Lisp. [Measurements and reproduction](../perf/replay.org)
