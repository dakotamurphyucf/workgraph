# Workspace resource text search

Search keeps its limits of 32 resources, 64 KiB per resource and 1 MiB of
aggregate prefix bytes. The persistence owner reuses the exact prefix outcome
for the content digest, backing location and requested byte budget. Each open
store retains at most 128 entries, 2 MiB of source prefix bytes and 128 KiB of
trigram filters. A hit checks the regular file's device, inode, size and
modification and change times. This assumes a local filesystem that exposes
changes through those attributes. Search rechecks packed extents against their
SHA-256 digests after a backing-file change, including a planning journal append.
Loose misses retain bounded range reads.

Resource filters reject prefixes missing a query trigram. The exact
case-insensitive matcher still determines whether the remaining prefixes match
and where. Needles shorter than three bytes go to the exact matcher. Coverage
counts include resources regardless of candidate filtering. A budget that cuts
inside the first UTF-8 code point can report `prefix_only` with zero indexed
bytes.

## Dispatch and storage

The connection selects eligible resources from the captured planning state.
For resource-backed requests, the dispatcher waits for the persistence owner
to validate the workspace generation and capture those prefixes. File checks,
packed extent hashing on misses or changed stamps, bounded loose reads, and
UTF-8 validation of newly read bytes can delay other requests using that FIFO.
An active resource search also holds a search slot while obtaining its prefix
capture.

The search worker builds each eligible prefix's trigram filter on its first
use and atomically publishes the completed immutable filter. If two active
workers receive the same cold prefix, both can compute it and only one copy
is retained. Eviction or workspace close releases the store's references.
Work already holding a captured prefix can finish using its own reference.

Moving file verification off the persistence owner would require a capture to
retain a pinned workspace generation and backing-file descriptor or equivalent
read lease, with rules for concurrent close, reopen, and fencing. The worker
currently receives only the verified in-memory capture.

## Measured on macOS ARM64

This measurement predates moving filter creation to the search worker. The
current benchmark reports that first filtered query separately. The fixture
contained 16 distinct packed 64 KiB text resources. The first resource capture,
including filter creation, took **24.62 ms**. Across 400 warm captures it took
**52.83 µs median, 79.58 µs p95**. The first capture and cache added about
**1.02 MiB** to the OCaml live heap after a major collection. Across 40
unrelated planning appends, the first capture after each append took
**9.18 ms median, 9.37 ms p95**. It rehashed the affected packed extents and
reused the verified UTF-8 outcomes and trigram filters.

The table gives separate in-process search timings over the same captured
resources. Each row compares 100 queries per path, with byte-identical
canonical responses checked before timing. Capture, socket transport and the
final JSON-RPC envelope are outside this timing.

| Needle | Exact median / p95 | With prefix filters median / p95 |
| --- | ---: | ---: |
| Absent, `qzvn-absent` | 5.74 / 5.91 ms | 15.96 / 21.75 µs |
| One match, `rare resource phrase` | 6.29 / 8.36 ms | 1.69 / 1.76 ms |
| Dense, `the` | 76.33 / 93.21 µs | 76.25 / 91.88 µs |
| Absent, two bytes, `ql` | 5.83 / 5.96 ms | 5.78 / 5.96 ms |

The selective phrase shared trigrams with other prefixes. Those candidates
still required a text scan.

On the final worker-built filter path, a separate run under concurrent host
load measured 7.28 ms for the first filtered search, then 17 µs for a warm
miss, 1.73 ms for a selective hit, 77 µs for a dense hit, and 5.94 ms for a
short miss (medians). Cold capture took 58 ms. Warm capture and the first
capture after a journal change took 1.51 ms and 44.6 ms median respectively.
These storage timings varied substantially across host conditions. This run
confirms that the first query pays to build the filters and subsequent queries
reuse them.

## Reproduce

Run from the repository root with the pinned development switch.

```sh
fixture=$(mktemp -d)
./dev build bench/resource_search_bench.exe bin/main.exe \
  test/client_workflow.exe test/platform_fixture.exe test/store_fixture.exe
_build/default/bench/resource_search_bench.exe "$fixture/workspace" "$PWD/README.md"
python3 test/integration.py \
  _build/default/bin/main.exe _build/default/test/client_workflow.exe \
  _build/default/test/platform_fixture.exe _build/default/test/store_fixture.exe \
  Integration.test_search_prefix_reuse_preserves_budget_and_current_version \
  Integration.test_warm_search_rechecks_modified_packed_resource \
  Integration.test_warm_search_rejects_replaced_loose_resource_path
./dev build @test/history/runtest
```

The socket regressions exercise a budget boundary with a zero-byte UTF-8
prefix, reuse before a resource update, packed corruption after cache warm-up
with the original mtime restored, and replacement of a loose blob by a
symlink. The history expect suite checks byte and entry eviction bounds,
case-folded substring preservation, and two domains sharing a cold filter.
