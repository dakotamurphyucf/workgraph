# Where slow planning requests spend their time

The daemon chooses the concurrent read path when a request arrives. An eligible
ticket read that reaches the normal queue just before a commit starts stays in
that queue, even as later reads use the published state. This is the clearest
opportunity to reduce the slowest ticket waits. Reducing the cost or frequency
of durable writes would also benefit operations that must remain serialized.

## Measurement

We profiled the commit-window implementation at `964c8b8` on an M1 Max running
macOS and a 10-vCPU ARM64 Debian 12 VM using overlayfs. The diagnostic build
recorded monotonic timestamps in memory and emitted them at shutdown. Each
measured client request ID matched one server request. We recorded connection
and retry time, send to parsed request, queueing, execution, response
delivery, storage-worker handoffs and file/directory sync spans. Clock anchors
align the client and server on the same host. Queue and service spans are
measured with the daemon's own clock.

Each platform ran the existing mixed benchmark twice with 500 and twice with
1,000 concurrent clients, in 500/1,000/1,000/500 order. Each client opened a
fresh Unix socket for each of four RPCs. The fixture contained 1,000 tickets
and 2,000 comments. The methods were ticket context, ticket list, search, and
durable comment addition. Each platform also ran one 1,000-agent workflow that
registered, claimed, read context and reported progress three times, and
finished. All 42,000 traced calls succeeded. The mixed harness verified the
contiguous acknowledged write revisions and the workflow verified 1,000
distinct claims and finishes per run.

Within each trial we ranked the actual calls by end-to-end time, selected the
slowest 5%, and averaged the stages **of those same calls**. These numbers
describe people experiencing slow calls. They are neither stage percentiles nor
a prediction of typical latency. For the method-specific ticket analysis, we
ranked each read method separately.

## The mixed workload

All times below are mean milliseconds among the slowest 5% in a trial. The
queue starts at parsed request and includes admission through actual dispatch.
The pre-dispatch socket column spans client send to server parse, including
accept and frame handling. End to end also includes client send and reply
delivery. Rounding can hide small stages.

| Platform, clients, trial | End to end | Connecting | Send to parsed | Queue | Own execution |
| --- | ---: | ---: | ---: | ---: | ---: |
| macOS, 500 A | 1,476 | <1 | 1 | 1,471 | 2 |
| macOS, 500 B | 723 | 172 | 36 | 513 | 1 |
| macOS, 1,000 A | 3,165 | 852 | 38 | 2,272 | 2 |
| macOS, 1,000 B | 1,882 | 945 | 37 | 897 | 2 |
| Linux, 500 A | 892 | 1 | 244 | 644 | 3 |
| Linux, 500 B | 820 | 1 | 246 | 569 | 2 |
| Linux, 1,000 A | 3,993 | <1 | 1 | 3,984 | 7 |
| Linux, 1,000 B | 5,353 | 2 | 695 | 4,640 | 5 |

The slowest single call in macOS trial B was a comment write. Of its 2,859 ms,
1,727 ms went to connecting, 1,124 ms to queueing, and about 1 ms to execution.
In Linux trial B a search took 5,437 ms, including 741 ms between sending and
parsing, 4,667 ms in the queue, and 3 ms executing. That Linux trial had zero
connect retries. A successful socket connection can still wait to be accepted
and serviced.

The original *uninstrumented* macOS 1,000-client mixed trials also had a large
connection tail. Of 1,926 and 1,942 ms average end-to-end in the slowest 5%,
1,000 and 1,111 ms respectively went to connecting, virtually all of it in the
benchmark client's pre-send retry sleeps. Linux's original 1,000-client tail
averaged 1,842 ms, almost entirely after send. New uninstrumented controls
averaged 3,799 ms on macOS and 1,815 ms on Linux for that tail. Trial timing
varied even without probes. The decomposition identifies bottlenecks, while
absolute times depend on host load, scheduling, storage and instrumentation.

## What the requests were waiting behind

We intersected each slow request's queue interval with the execution intervals
of earlier serialized operations. Intervals running on the concurrent read path
were excluded from these operation totals. If a direct read runs while a
serialized write waits for the worker, both can make progress during that time.

| Platform at 1,000 clients | Mean queue wait | Earlier comment writes | Earlier searches | Inside earlier storage commits | Inside their file/directory syncs |
| --- | ---: | ---: | ---: | ---: | ---: |
| macOS A / B | 2,272 / 897 ms | 1,658 / 407 ms | 402 / 338 ms | 1,419 / 279 ms | 349 / 59 ms |
| Linux A / B | 3,984 / 4,640 ms | 3,126 / 3,809 ms | 845 / 683 ms | 2,912 / 3,556 ms | 1,933 / 2,291 ms |

The storage and sync columns are subsets of the comment-write column. They
must not be added to it. Sync spans include scheduling and, for directory
syncs, opening the directory. They measure elapsed time in those operations,
not physical device time. On Linux the individual comment commits averaged
9.0–10.1 ms on the worker. File syncs accounted for 3.35–3.47 ms per commit
and post-rename directory syncs for 2.36–2.72 ms. On macOS worker commits
averaged 1.31–3.19 ms. Search accumulated hundreds of milliseconds ahead of a
reader even though a single search averaged only 1.76–2.77 ms across the four
1,000-client trials. The fixture contained no uploaded resource content.

## Which reads missed the concurrent path

At 1,000 clients, the slowest 5% of each ticket read method comprised 100
requests per trial. The serial queue handled 100/100 and 88/100 of those reads
on macOS, and 98/100 and 100/100 on Linux. **All 386 queued reads were still
waiting when another planning commit started.** Within each trial the average
time from admission at the parsed request to that next worker commit start
was 0.27–2.84 ms. This shows an opportunity to reconsider queued reads. It does
not establish what latency a new scheduling policy would achieve.

In the full 1,000-agent workflow all 150 slowest ticket-context reads per
platform went through the serial queue. Those reads averaged 874 ms waiting
on macOS and 10,313 ms on Linux. The slowest 5% across *all methods* waited
6.60 s and 11.47 s respectively. On macOS earlier run registrations occupied
5.59 s and claims another 1.00 s of that average queue wait. On Linux earlier
progress writes occupied 11.36 s. The heaviest phase of the workflow differed
between hosts. Each host had one traced workflow. Uninstrumented same-host
controls put the overall slowest 5% at 1.32 s on macOS and 12.27 s on Linux,
so the macOS workflow trace in particular should not be used as a capacity
estimate.

## Experiments in priority order

1. **Reconsider waiting ticket reads when a commit starts.** Try a small bounded
   number of eligible reads from the already-admitted backlog per commit.
   Preserve workspace lifecycle barriers, immutable revisions, read-after-ack
   ordering and writer progress. Compare ticket, search and write p95/p99
   together. The previous always-bypass approach worsened connection tails.
2. **Reduce serial commit occupancy.** First measure batching logically related
   updates using the existing transaction API when one caller owns those
   changes. For independent writers, evaluate grouped durability separately
   with per-request ordering, exact receipts, fencing and crash tests. Any
   improvement depends on preserving the durability contract. See
   [Batching related planning writes](transaction-batching.md).
3. **Address connection churn for bursty clients.** Compare staggered arrivals
   against a synchronized burst at the same offered rate. Then trial bounded
   connection reuse for native daemon RPCs. This benchmark's native sockets
   are distinct from the browser UI's HTTP keep-alive. Rerun on Linux to
   distinguish connection retry savings from waiting after a successful send.
4. **Measure planning search outside the serial queue on immutable metadata.**
   The current method builds search documents and schedules a resource-text
   worker call even when there are no resources to extract. Measure the
   metadata-only case separately from disk-backed content. Check revision-bound
   pagination and resource ownership before widening the concurrent read path.

The workload definitions and earlier uninstrumented performance comparisons
are in [Concurrent planning reads](concurrent-planning-reads.md).

## Follow-up results

- [Queued ticket reads](queued-ticket-reads.md) documents the optional daemon switch, ordering tests and comparative tails.
- [Transaction batching](transaction-batching.md) compares caller-owned batches and includes an offline grouped publication probe.
- [Grouped planning publication](grouped-planning-writes.md) measures the live daemon's opt-in path for independent callers.
- [Native connection churn](native-connection-churn.md) compares synchronized and staggered arrivals, bounded fresh sockets and an experimental reuse protocol.
- [Planning search dispatch](planning-search-dispatch.md) covers resource selection and the measured effects of moving search out of the queue.
