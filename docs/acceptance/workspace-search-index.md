# Workspace search under concurrent reads and writes

A planning write becomes visible to direct reads when it is durable. The daemon
publishes that planning revision without building a lexical index or waiting
for one. A single dedicated OCaml domain builds the index from two immutable
states. The service keeps the last completed state and coalesces newer durable
publications into one pending target per open workspace. A 10 ms coalescing
interval can combine a burst of small writes. CPU, memory bandwidth, and
garbage collection are shared across domains.

Default searches use the last completed indexed revision. A caller that needs
to search immediately after a write can send `"freshness":"published"`.
That search waits for an index covering the durable revision captured by the
service. It holds no search execution slot while waiting. After restart, the
first search waits for an initial complete index. Every result, including
resource coverage, describes the same indexed revision. Pagination against
a revision the daemon can no longer serve returns a conflict. Close/reopen
starts an independent workspace generation.

## Matching and paging

The index groups documents with identical searchable fields and records their
case-folded byte trigrams. Selective searches start with rare trigrams. Dense
and very short queries can use an ordered scan. The existing substring matcher
verifies hits and produces snippets using original UTF-8 byte offsets.
High-entropy text and content that exceeds the posting budget remain searchable.
The index is derived from the journal and introduces no durable format.

Exact counts and source order remain the defaults. Use `"count_mode":"bounded"`
when the consumer needs one page with a continuation. A bounded page checks
for one additional match, and reports an unknown remainder when it has not
counted to the end. Each workspace gets a turn when a search slot becomes free.
[API contract](../../skills/workgraph/references/api/search.query.md).
[Resource capture costs and verification](workspace-search-resources.md).

## Qualification

The differential fixture compares indexed results with the direct matcher,
including edits, deletes, archive visibility, linked resources, offsets,
budget clipping, and coalesced replay. The scheduling tests pause index
maintenance while real socket clients read, write, search a previous revision,
and wait for publication. They exercise close/reopen while an earlier build
is in progress.

The formatting, test and installation build targets passed on macOS ARM64
and Linux ARM64. Seven Chromium scenarios exercised browser search against
a real daemon.

### In-process execution

On Linux ARM64, the pure query benchmark built 1,000 tickets and 12,000
comments. Each cell is the median of 100 complete in-process planning queries
with a five-hit limit. It includes result assembly and byte-budget fitting.
Exact response hashes agreed before and after.

| Query | Previous exact | Indexed exact | Indexed bounded |
| --- | ---: | ---: | ---: |
| One ticket with a unique marker | 147 µs | 18 µs | 20 µs |
| Absent phrase | 142 µs | 12 µs | 13 µs |
| Phrase present in every comment | 3.02 ms | 1.88 ms | 46 µs |
| Common single byte | 3.22 ms | 1.94 ms | 52 µs |

The previous and indexed fixtures retained 35.8 MiB and 38.5 MiB on the OCaml
heap after a major collection. This is total live fixture memory. Process RSS
also includes heap capacity, the runtime, and concurrent requests. The
repetitive fixture shares many postings. A workspace with many unrelated
texts has a different memory profile. Groups exceeding 4,096 distinct
trigrams or the workspace budget of two million postings use exact fallback.

### Socket latency and isolation

Two daemons reopened the same durable fixture, including a second workspace
with one ticket. Whole responses for each checked query matched across builds.
With six dense search clients active on the larger workspace, p95 ticket
context latency was 15.4 ms on the previous build and 2.40 ms on the candidate.
A search on the small workspace took 102 ms and 7.81 ms p95 respectively.
These are one pair of sequential trials on a busy shared host. Across two
baseline trials the larger workspace reopened in 0.73–2.35 seconds. One
candidate trial admitted connections at 1.00 seconds and served the explicit
published search after 2.41 seconds total, including the benchmark's schema
probe and validation queries.

A diagnostic run offered 500 requests/s for 180 seconds with an initially
12,000-comment workspace. Among 17,650 search samples, mean search slot
occupancy was 1.18 ms, median 358 µs and p95 4.90 ms. Execution on the search
domain took 167 µs median and 738 µs p95. Pre-slot waiting took 13 µs median,
43 µs p95 and 25.3 ms p99. These wall-clock measurements also include runtime
scheduling. The run completed 490/s with 1,775 unsent opportunities at the
512-request client limit. Disk, client scheduling, ingress and response writes
can dominate the request even when the search slot has spare capacity.

### Sustained mixed traffic

Each trial offered 80% reads (40% ticket context, 20% list, 20% workspace
search) and 20% durable comment writes for three minutes on a three-vCPU-quota,
4 GiB Linux ARM64 VM. Fixtures started with 1,000 tickets and 12,000 comments.
The driver skipped arrivals when 512 calls were already outstanding. Completed
rates include final drain time. The table reports client RPC p95 in milliseconds
and excludes the driver's pre-dispatch delay.

| Offered/s and write text | Build | Completed/s | Skipped | Search p95 | Context p95 | Write p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 500, different text every write | Previous | 448.58 | 6,756 | 8,260 | 25.52 | 121.80 |
| 500, different text every write | Indexed, one worker | 499.96 | 0 | 13.99 | 10.59 | 112.51 |
| 1,000, repeated progress text | Previous | 930.82 | 12,450 | 3,113 | 64.15 | 213.98 |
| 1,000, repeated progress text | Indexed, one worker | 895.78 | 18,759 | 681 | 704 | 2,039 |
| 1,000, repeated progress text | Indexed, two workers | 831.62 | 30,247 | 739 | 793 | 3,098 |

All issued requests completed successfully in those trials. The varied-text
candidate processed all 90,000 arrivals, verified the durable revision span,
and ended at 658 MiB RSS, versus 451 MiB on the older build. At 1,000 offered
with one search worker, observed index lag relative to previously acknowledged
writes was 3 revisions and 7.88 ms p95. At 500/s with distinct text it was
3 revisions and 6.97 ms p95. Time lag is estimated from the earliest missing
acknowledgement known to the client when it launched the search. It does not
measure the exact instant of durable publication and imposes no deadline on
freshness.

A repeat on the same VM yielded 870.08/s on the previous binary and
983.82/s on the one-worker candidate. Search RPC p95 was 3,567 ms and 1.98 ms
respectively. The candidate still skipped 2,910 of 180,000 arrivals and had
an overall scheduled-latency p99 of 587 ms. Its index lag was 8.48 ms p95.
The change in both binaries' throughput across trials illustrates the
variability of this shared virtualized host. A Linux I/O pressure sample
during the matrix also showed substantial waits. These runs do not isolate
a single cause of saturation or establish a low-latency 1,000/s capacity.

The final-source run also removed the older per-comment signature computation
from write preparation. The legacy pure helper computes its candidate
signature on demand. The daemon uses the worker-built index. This final
three-minute run at 1,000/s completed 176,378 of 180,000 arrivals (979.87/s),
with zero RPC errors and 3,622 arrivals skipped by the client. End-to-end
RPC p95 was 231 ms for search, 281 ms for context and 462 ms for writes. End
RSS was 847 MiB. Observed freshness lag was 8.48 ms p95 and 10.7 ms maximum
in this trial. This was a verification run, not a controlled estimate of
the contribution of removing the legacy signature.

Keep one search execution worker by default on this host. The data supports
the native OCaml index for selective searches and optional bounded pages for
interactive broad searches. It does not qualify a 5 GB corpus or establish
that a different search engine would improve the mixed workload.

The [queued-arrival follow-up](queued-arrivals.md) measures the same fixture when the client retains work at its concurrency limit, with separate timing of journal and search stalls.

### Reproduce locally

Build and retain the baseline and candidate separately with the pinned
toolchain. Run one timed process at a time, retaining the complete JSON output.

```sh
./dev build bin/main.exe bench/query_bench.exe
_build/default/bench/query_bench.exe 12 bounded
python3 bench/search_contention.py "$OLD" "$NEW"
python3 bench/steady_rate.py "$NEW" 80-20 500 180 --fixture-comments 12 --max-in-flight 512 --distinct-comments
python3 bench/steady_rate.py "$NEW" 80-20 1000 180 --fixture-comments 12 --max-in-flight 512 --search-workers 1
python3 bench/steady_rate.py "$NEW" 80-20 1000 180 --fixture-comments 12 --max-in-flight 512 --search-workers 2
```

To measure admission and worker timings, run
`python3 bench/search_occupancy.py --instrument "$DISPOSABLE_SOURCE_COPY"`,
build that copy, and set `WG_SEARCH_TIMINGS` to a fresh local file when
starting the benchmark. Run `python3 bench/search_occupancy.py --summarize "$FILE"`
after the trial. The production daemon contains no timing probes.
