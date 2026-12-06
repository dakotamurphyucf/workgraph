# Where ticket context and planning search spend their time

This experiment traces the steady mixed workload from the [transcript ingestion
qualification](history-scale.md#real-time-transcript-capture-and-search). It
follows each read from its scheduled arrival to the validated reply on the
client. The server executes planning search on a dedicated domain, so search
waits for a slot and a dispatcher capture before matching. Ticket context uses
the service domain and either runs against the published revision directly
during a durable write or goes through the dispatcher.

In the full-throughput trace, much of the latency around the 95th
percentile accrued before the client started the RPC. Ticket context
spent most of its daemon time assembling and encoding the response. A
more severe planning-search tail came from waiting for the dispatcher
during history publication. The single search slot was already held when the capture
queued, so the delay also reached later searches.

## Workload and clocks

The source was `c8838bbe44fda5b11759b8d4428f97babf7ee82d`. A Debian 12
Linux ARM64 container ran with a three-CPU quota, 4 GiB of memory, and local
overlay storage. The build used OCaml 5.3.0 and Dune 3.23.1. The driver used
CPython 3.12.13. The client and daemon ran in the same container.

Each 30-second trial offered 500 RPCs per second, repeating a ticket context,
ticket list, ticket context, workspace search, and single-event transcript
append. The workspace started with 1,000 tickets, 2,000 comments, and 16,384
history events, each with 2 KiB of searchable content. The driver primed the
history index before measurement and opened a new Unix socket for each RPC.
It chose a different ticket on successive reads and searched for
`synthetic ticket N`, which matches ticket-title substrings. There were no
uploaded resource texts and no transcript searches during the timed window.
The driver checked each read and, for each completed trial, restarted the
daemon to verify the exact payload and sequence of every seeded and
acknowledged history event.

The diagnostic build records in-memory timestamps and writes them at shutdown.
The client and server marks use Linux `CLOCK_MONOTONIC`, and each trace joins
the same wire request ID. The daemon marks frame receipt, envelope validation,
admission, dispatch, query work, response projection, typed validation, and
socket framing. The search domain returns its own timestamps with the result.
Unmodified controls bracketed the traced trials to check whether the
long search tail also occurred without measurement code.

## Runs

The reported end-to-end interval starts at the scheduled arrival. All
issued calls succeeded in the completed runs. The earlier ingestion
measurement used the original driver and is included to identify the
latencies that motivated this experiment.

| Trial | Completed / offered | Skipped | Ticket context p95 / p99 (ms) | Search p95 / p99 (ms) | Verified history events |
| --- | ---: | ---: | ---: | ---: | ---: |
| Earlier unmodified run | 15,000 / 15,000 | 0 | 3.82 / 4.15 | 4.49 / 4.98 | 19,384 |
| Unmodified control A | 15,000 / 15,000 | 0 | 3.22 / 3.50 | 3.42 / 3.63 | 19,384 |
| Trace A | 15,000 / 15,000 | 0 | 2.91 / 3.59 | 3.20 / 31.24 | 19,384 |
| Trace C | 13,105 / 15,000 | 1,895 | 3.80 / 5.89 | 2,367.90 / 2,559.33 | 19,050 |
| Unmodified control B | 15,000 / 15,000 | 0 | 3.58 / 5.44 | 24.70 / 1,794.74 | 19,384 |

Unmodified control B independently reproduced a seconds-scale search
tail. It took 1.62 s to drain after the arrival window, and its append
p99 was 1,038 ms. The earlier original run and control A completed at
the offered rate with the smaller p95 and p99 shown in the table.
The same 500 offered RPC/s produced different latency and backlog
outcomes across runs on this host.

Trace C skipped 778 context, 467 list, 316 search, and 334 append
arrivals at the client’s 128-call concurrency limit. Its offered 500 RPC/s
translated to 433 successful RPC/s including drain. It finished 0.25 s
after the arrival window. The first traced attempt after A also hit this
limit. Trace B issued 8,190 calls and reported zero issued RPC errors.
The driver stopped at its skip assertion before saving client timings or
replaying history. Its daemon log independently shows that 1,843 searches
completed, with accept-to-write p95 of 2,647 ms. We changed the driver to
retain partial-load results and replay acknowledged events, then ran trace
C at the same offered rate. Trace timing and host variability preclude
claiming an instrumentation overhead or a stable p99 from these runs.

## Which delays accumulated

For tail attribution, we ranked calls by end-to-end duration and
aggregated every stage over the same selected calls. The intervals
cover the full time from each
scheduled arrival through the caller’s response check. The unrounded
intervals sum to the elapsed time for every joined call. Receive and send
intervals include scheduler delays at both ends, and search handoff spans
include fiber and domain scheduling. These spans are elapsed time.

| Trace A elapsed span | Ticket context p50 / p95 / p99 (ms) | Planning search p50 / p95 / p99 (ms) |
| --- | ---: | ---: |
| Scheduled arrival to checked reply | 2.08 / 2.91 / 3.59 | 1.37 / 3.20 / 31.24 |
| Client coroutine start to checked reply | 0.98 / 1.28 / 1.62 | 1.25 / 1.82 / 31.73 |
| Server frame receipt through reply encoded | 0.65 / 0.84 / 1.03 | 0.74 / 1.38 / 31.45 |
| Daemon query, including typed result sizing | 0.36 / 0.58 / 0.69 | 0.58 / 0.80 / 0.97 |
| Search document collection and exact match/rank | — | 0.54 / 0.74 / 0.91 |

The table reports percentiles of measured spans. Each server-frame row
excludes reply I/O. The query span starts after ticket context captures the
published state, or when the search worker begins. Search collection and
matching together took 537 µs at the median, including 2,000 comments in
the searchable planning fixture. This is the comparison point for an
execution-only search target.

| Mean span on trace A's slowest calls (ms) | Context, slowest 5% (300) | Search, slowest 5% (150) |
| --- | ---: | ---: |
| Scheduled arrival to coroutine start | 2.07 | 1.56 |
| Client preparation and connect | 0.16 | 0.15 |
| Request socket and envelope decode | 0.08 | 0.24 |
| Admission, queue and handoffs | 0.03 | 28.43 |
| Capture/dispatch validation and query decoding | 0.02 | 0.02 |
| Context assembly or search collection, matching and assembly | 0.21 | 0.73 |
| Typed result sizing, projection, validation and frame encoding | 0.53 | 0.09 |
| Reply socket, client decoding and resume | 0.22 | 0.19 |
| Mean end to end | 3.31 | 31.40 |

Within the ticket-context encoding total on these calls, typed result
construction and sizing cost 0.28 ms, final projection and validation
cost 0.17 ms, and frame encoding cost 0.09 ms. The corresponding
response bodies had a median of 7,584 bytes across all context requests
and 895 bytes across all searches. In the search tail, waiting on the slot
accounted for 24.95 ms, waiting in the capture queue for 3.28 ms, and the
remaining admission and handoffs for 0.21 ms.

The 30 search requests immediately above p95 averaged 3.46 ms end to end.
On those calls the arrival delay averaged 1.95 ms, the search slot and
capture queue together averaged 0.33 ms, and document collection plus
matching averaged 0.61 ms. The slowest 1% averaged 132.49 ms with 120.33 ms
waiting for the slot and 9.70 ms for capture. This explains why a
millisecond-scale p95 coexisted with a much larger p99 and maximum.

The search slot and capture queue tell different parts of the same sequence.
Once a search acquires the slot, it holds it through dispatcher capture and
worker execution. In trace A, five capture waits lasted 31–69 ms. Each
overlapped 7–13 ticket-context calls that could run directly against the
published revision during history appends. Every one of the 63 ticket-context
arrivals from 4.54 to 4.85 seconds took that direct path. Meanwhile, the
slowest search lasted 217 ms, including 206 ms at the slot and 10 ms waiting
for its own capture. This identifies the wait during publication and its
effect on later searches. The trace has no filesystem sync or device timing.

Trace C reproduced the slot backlog at longer timescales. On its
135 slowest completed searches, the mean end-to-end time was 2,481 ms,
including 2,460 ms waiting for the slot and 16.71 ms for capture. Actual
capture averaged 0.03 ms and search collection, matching and assembly
averaged 1.25 ms on those same calls. The median search worker
execution span including typed result sizing remained 0.63 ms. Context
on the same run had a slowest-5% mean of 5.44 ms, including 1.84 ms before
the coroutine started, 0.21 ms in admission, queues and handoffs, and
1.19 ms in typed result sizing, validation and frame encoding.

The client schedules at two-millisecond intervals via Python’s asyncio
timer. The signed arrival span measures the difference between the planned
arrival and when the request coroutine runs. It includes event-loop wakeup
and runnable coroutine scheduling. Some timers advanced by up to about
one millisecond in trace A, and the analysis retains those signed values.
Each request made one connection attempt. Connection time excludes the time
between the client’s send and the daemon’s frame receipt. The latter can
include a wait for the server to accept and schedule the connection.

## Candidate read paths

The candidate captures the published planning revision on the service domain
when a search needs no resource-file reads and no workspace lifecycle change
is queued. The search still acquires the slot before it captures the revision
and submits to the search domain. Its worker reuses the immutable ticket
search documents and applies a byte-pair check before exact matching. The
transport builds its response validators once and reuses them across calls.

The candidate trials use the same populated workload and clocks as the
baseline. They use strict appends, with their replies checked for durability.
The plain trial uses the qualification executable and the unmodified RPC
client. The traced trial uses a separate build that marks the candidate's
immediate capture or its queued fallback.

| Candidate trial | Completed / offered | Skipped | Ticket context p50 / p95 / p99 (ms) | Search p50 / p95 / p99 (ms) | Verified history events |
| --- | ---: | ---: | ---: | ---: | ---: |
| Unmodified | 15,000 / 15,000 | 0 | 1.53 / 3.67 / 4.34 | 1.58 / 3.68 / 4.33 | 19,384 |
| Traced | 15,000 / 15,000 | 0 | 1.70 / 3.72 / 4.55 | 1.52 / 3.67 / 4.60 | 19,384 |

Both trials completed without errors. The unmodified trial drained in
5.5 ms after the 30-second arrival window. Ticket-list p95 and p99 were
3.16 and 3.53 ms. Strict append p95 and p99 were 10.73 and 35.18 ms
unmodified and 104.86 and 306.03 ms traced. The append tails show
substantial variation across these two trials.

| Search span | Baseline trace A p50 / p95 / p99 (µs) | Candidate trace p50 / p95 / p99 (µs) |
| --- | ---: | ---: |
| Document collection and exact matching | 537 / 737 / 914 | 282 / 619 / 865 |
| Whole worker query, including typed result sizing | 579 / 795 / 975 | 325 / 680 / 946 |
| Wait for the search slot | 0.5 / 2.7 / 21,517 | 0.6 / 2.1 / 4.7 |

All 3,000 traced searches captured the revision immediately after acquiring
the slot. The maximum slot wait was 0.132 ms, compared with 206 ms in
baseline trace A. Document collection and exact matching took 282 µs at
the median, an execution span still above 200 µs.

| Mean span on the candidate trace's slowest calls (ms) | Context, slowest 5% (300) | Search, slowest 5% (150) |
| --- | ---: | ---: |
| Scheduled arrival to coroutine start | 2.617 | 2.458 |
| Client preparation and connect | 0.212 | 0.196 |
| Request socket and envelope decode | 0.245 | 0.476 |
| Admission, queue and handoffs | 0.185 | 0.317 |
| Capture/dispatch validation and query decoding | 0.023 | 0.028 |
| Context assembly or search collection, matching and assembly | 0.262 | 0.622 |
| Typed result sizing, projection, validation and frame encoding | 0.584 | 0.097 |
| Reply socket, client decoding and resume | 0.388 | 0.380 |
| Mean end to end | 4.516 | 4.572 |

The same-request spans add up to elapsed time with zero unrounded residual.
The pre-RPC arrival span accounts for 58% of the context tail and 54% of the
search tail in this trace. Slot wait averaged 2 µs on those slowest 150
searches. The remaining search handoff time includes waiting for the worker
to start and returning to the service domain after it finishes.

## Reproduce

Use two disposable Linux source directories and the provisioned OCaml switch.
Export the source at `c8838bb` into each directory. The Workgraph source
checkout or source archive for this report supplies `bench/read_timing.py`
and `bench/read_timing.patch`. Set `WORKGRAPH_BENCH_SOURCE` to the absolute
path of that checkout or extracted source archive.

```sh
# Run in the clean copy.
cp "$WORKGRAPH_BENCH_SOURCE/bench/read_timing.py" bench/
WORKGRAPH_OPAM_SWITCH=5.3 ./dev build bin/main.exe
python3 bench/read_timing.py _build/default/bin/main.exe /tmp/workgraph-read-control

# Run in the diagnostic copy.
cp "$WORKGRAPH_BENCH_SOURCE/bench/read_timing.py" bench/
git apply "$WORKGRAPH_BENCH_SOURCE/bench/read_timing.patch"
WORKGRAPH_OPAM_SWITCH=5.3 ./dev build bin/main.exe
python3 bench/read_timing.py _build/default/bin/main.exe /tmp/workgraph-read-trace --trace
```

The driver writes the per-method percentiles to `summary.json`. In trace mode
it also writes `joined.jsonl` with client and server marks, and the stage
durations for each read. Give each trial a fresh output directory. Keep the
daemon and driver in the same Linux clock namespace.

Run the first command sequence against an unmodified candidate checkout to
repeat the plain candidate trial. The baseline diagnostic patch targets
`c8838bb`. The candidate trace uses the same markers with added timestamps
around the service's immediate search capture.

## Mean workspace search latency

The joined candidate trace contained 3,000 successful planning searches. For
the title queries in this fixture, mean elapsed time from the RPC client's
start through the reply was **1.051 ms** (p95 **1.674 ms**). The daemon took
**632 µs** on average from receiving the frame to encoding the reply. Inside
that interval, the search worker averaged **392 µs** including typed result
sizing. Collecting and matching documents took **348 µs**, of which matching
after collection took **106 µs**. These intervals overlap. Client scheduling
before the RPC is excluded from all five measurements.

Most queries matched a single ticket title (2,703 of 3,000). The others
matched 11 or 111 ticket titles, with five results allowed per response.
This measures workspace search on planning data. It does not measure transcript
search, reading uploaded resources, or sustained system capacity.
