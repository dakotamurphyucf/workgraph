# History performance at larger workspace sizes

The comparison uses the same retained journal in both executables. It covers
paging, event metadata, payload bodies, selective search and restart. It also
checks the full public result on every timed request, including the capture
head, exact bytes, item order and pagination.

## Transcript reads

A local Unix-socket client read a 1,600-event transcript on an Apple M1 Max
with 32 GiB of RAM. Each of 32 appends added 50 distinct messages with about
2 KiB of searchable text apiece. The baseline was the runtime from
`bbbc7110`. The candidate included the history, planning search and capacity
changes through `b1c03da`. The baseline, candidate, candidate and baseline
each opened the same workspace in turn. Each series ran five calls per query.
The warm figures below average the two within-series medians after the first
call. The machine also ran local builds, so use these as comparative measurements.

| Operation | Baseline | Candidate |
| --- | ---: | ---: |
| First read pinned one commit behind | 3,118 ms | 15 ms |
| First read pinned nine commits behind | 1,920 ms | 660 ms |
| Read 100 event records after an anchor | 60 ms | 14 ms |
| Read 100 records before an anchor | 65 ms | 11 ms |
| Read around an anchor | 79 ms | 13 ms |
| Read 60 payloads with a 1 MiB budget | 592 ms | 47 ms |
| Read the same payloads with a 16 KiB budget | 262 ms | 20 ms |
| Search with a single late match | 366 ms | 88 ms |
| Search with zero matches | 418 ms | 118 ms |
| Search with many matches | 50 ms | 8 ms |
| Reopen the transcript | 8.04 s | 0.94 s |

All 260 calls matched the baseline's result digest for their query. This
includes small pages, exact single-event reads, and both directions. A fresh
daemon process and a cold OS disk cache are different conditions. The OS cache
was available in these tests. Derived index files created by earlier runs can
also be reused.

The store now looks up sequences, blob identities and batch membership in
immutable maps. Pages traverse the requested range and calculate the encoded
budget incrementally. Payload reads hash the whole source and take the requested
slice from those same verified bytes. A read pinned to the current or eight
preceding commits can share the already verified in-memory state. An older
uncached head still replays and verifies its durable prefix. Large texts are
streamed and searched across chunk boundaries.

## Repeated searches across 16 sessions

A later comparison changed only the verified search-text cache limits, from
2 MiB and 2,048 digests to 16 MiB and 16,384 digests per workspace index.
The same retained workspace contained 8,192 distinct searchable messages
and 8.12 MiB of text. The smaller cache held 2,017 messages. The larger cache
held all 8,192. Each policy opened the same files twice, in smaller, larger,
larger, smaller order. Each trial warmed all five queries, then timed seven
calls per query over the local Unix socket. The table pools the two trials
for each policy. All 160 replies matched byte for byte, including warmups.

| Warm search | 2 MiB median | 16 MiB median |
| --- | ---: | ---: |
| Global, zero matches | 3,052 ms | 88 ms |
| Global, 32 matches | 2,881 ms | 97 ms |
| Scoped to a session cached under both limits, two matches | 8.2 ms | 11.6 ms |
| Scoped to a session admitted only under the larger limit, two matches | 332 ms | 9.1 ms |
| Scoped to the same session, zero matches | 221 ms | 7.6 ms |

The larger cache kept these repeated exhaustive searches from reopening
thousands of individual index files. The fully cached session had overlapping
trial medians. With one active workspace index, sampled peak daemon RSS after
warmup was 71.1–99.6 MiB under the smaller limits and 81.3–82.7 MiB under the
larger limits. These are process measurements on a shared development host.

Each cache admits only verified text of at most 32 KiB per document. Documents
outside the limits still stream from disk. The serialized slow search lane can
retain eight workspace indexes, so their combined text payload can reach
128 MiB and 131,072 digest entries, plus index metadata and runtime overhead.
The measurements above cover one active index.

A separate boundary check compared complete replies on a 16-event fixture
and a fixture with 512 distinct 32 KiB documents, one additional 32 KiB
text and one long text. The document at the 16 MiB boundary was served from
memory. The next document still used its derived index file. A fresh daemon
repaired a damaged derived file and rejected a damaged authoritative blob.
The long text still produced an exact match across a stream chunk boundary,
and the requested payload slice matched the original bytes.

## Large binary payloads

A separate test read eight offsets in a single 16 MiB binary event with both
a 4 KiB and a 1 MiB response budget. Each returned slice matched the original
bytes. With the smaller budget the two baseline medians were 245–352 ms and
the two candidate medians were 272–314 ms. With the larger budget they were
327–607 ms and 321–445 ms respectively. Both versions verify the entire
immutable blob on each request. These overlapping measurements give much less
evidence of a speedup for repeated slices of a large file than for a page of
small transcript messages.

## Startup and memory

On identical retained workspace files, reopening 128 MiB of history batch
metadata took 11.56 s on the baseline and 6.47 s on the candidate. Sampled peak
daemon RSS fell from 1,020 MiB to 383 MiB. Recovery retains decoded events
rather than their full JSON envelopes, and verifies each distinct referenced
blob once. The hash chain, durable receipts, event identity, searchable UTF-8 and
workspace ownership checks still run. Recovery follows the published journal
after either a clean shutdown or a crash.

The combined runtime also reopened a full **256 MiB history** in 15.74 s at
678 MiB sampled peak RSS. Both heads, two planning receipts and the admission
counters were checked on the retained fixture. The capacity experiment includes
full export, verification and restore, plus separate resource and planning cases.
[Durable capacity evidence](durable-capacity.md)

## Concurrent readers

A separate client mixed 50-event pages, 12-body reads and single-match searches
on the 1,600-event fixture. It compared successful responses against a serial
oracle and counted overload refusals separately. Timings include socket and
client decoding. These are individual diagnostic runs under competing host load.

| Simultaneous clients | Successful / offered, before → after | Throughput, before → after | Successful p95, before → after |
| ---: | ---: | ---: | ---: |
| 1 | 24/24 → 24/24 | 3.0 → 4.4/s | 1.11 → 0.73 s |
| 8 | 64/64 → 64/64 | 3.5 → 8.2/s | 7.27 → 3.28 s |
| 32 | 89/128 → 97/128 | 8.0 → 33.3/s | 8.90 → 2.02 s |

The fast-read and search lanes still have bounded queues. At 32 clients the
candidate returned 31 explicit busy responses without retry. At eight clients
the candidate's median increased from 71 to 103 ms even as the slowest requests
and total completion time improved. These figures distinguish throughput from
the latency a particular request experiences.

## Mixed planning traffic

On the same host, 1,000 concurrent clients completed 40,000 mixed planning
requests in 177.4 seconds, including 10,000 durable writes. Mean request latency
was 4.39 s and p95 was 11.17 s. An earlier run of the preceding implementation
completed 272 requests/s versus 225 requests/s in this run. Both workload and
host contention matter. In another trial, the full claim-to-finish workflow
for 500 clients took 38.5 s before and 33.7 s after. With 1,000 clients it took
81.8 s before and 103.9 s after. All clients finished. These runs overlapped
local compilation and emulation. There is no demonstrated general speedup for
a thousand workers contending on the same planning writer.

An additional four-run comparison interleaved the previous and growth
executables in baseline, candidate, candidate, baseline order. Each trial used
a freshly seeded workspace, 1,000 clients and 16 rounds. All 64,000 RPCs
succeeded across the four trials. The checks counted unique durable revisions
and verified the resulting head. Mean times per trial were 7.36 and 10.28 s
on the baseline, and 5.44 and 4.13 s on the candidate. The p95 ranges
(14.37–18.62 s and 6.55–15.40 s) overlapped. These results cover ticket
context, list, search and durable comments. The table above for concurrent
history readers uses a different workload.

## Reproduce

Build the two executable versions separately. Give the script a new directory
with room for the retained workspace. It generates the fixture with the baseline,
checks complete responses, and prints each series as JSON Lines.

```sh
python3 bench/history_scale.py /absolute/baseline/workgraph /absolute/candidate/workgraph \
  /tmp/workgraph-history-comparison --batches 32 --samples 5
```

For planning search, see the [retained-workspace comparisons](search-scale.md).

## Real-time transcript capture and search

On local build `c8838bb`, an open-loop Unix-socket client and daemon shared a Linux ARM64 VM with a three-CPU quota, 4 GiB limit and local overlay storage. Each request used a fresh connection without retries. The client scheduled arrivals independently, with at most 128 outstanding requests. Every event had a unique 2 KiB body, also supplied as its searchable text. After each trial the client restarted the daemon and checked the sequence and original bytes of every acknowledged event, including those used to seed the workspace.

### Append-only traffic

Each trial used a fresh workspace, 64 sessions, 1,000 tickets and 2,000 comments. The four-event batch contained four distinct messages from one session. RPC latency includes scheduling and waiting for the durable reply; a harness that buffers events before submitting a batch adds its own delay.

| Offered append RPC/s | Events per RPC | Duration (s) | Completed events/s | Append p95 | Scheduled RPCs skipped by client |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 200 | 1 | 30 | 199.6 | 342.6 ms | 0 |
| 400 | 1 | 30 | 216.4 | 656.2 ms | 5,388 |
| 600 | 1 | 30 | 228.2 | 592.8 ms | 11,026 |
| 100 | 4 | 30 | 400.0 | 11.6 ms | 0 |
| 100 | 1 | 60 | 100.0 | 9.3 ms | 0 |
| 200 | 1 | 60 | 200.0 | 273.1 ms | 0 |

### Planning traffic and transcript searches

Each row started with a freshly created workspace containing 16,384 searchable events totaling 32 MiB. One session contained 8,192 events. The other 64 sessions shared the rest. Each fixture ran a first global search to build the index and then five warm searches of each scope. All transcript queries looked for an absent literal, which forces an exhaustive search. The per-workspace text cache is 16 MiB. The OS page cache was available.

The first row offered 400 planning reads/s for 30 seconds: 200 ticket-context reads, 100 ticket lists and 100 workspace text searches per second. The other rows added 100 single-event append RPC/s to those same reads. The last three also scheduled one transcript search/s. New events were distributed across 64 sessions, except in the final row where all new events went to the session being searched. All offered calls completed. Elapsed includes draining outstanding requests after 30 seconds of arrivals.

| Traffic | Ticket context p95 | Planning search p95 | Append p95 | Transcript search p95 | Elapsed |
| --- | ---: | ---: | ---: | ---: | ---: |
| Planning reads alone | 3.90 ms | 3.69 ms | — | — | 30.00 s |
| Add 100 appends/s | 3.82 ms | 4.49 ms | 8.32 ms | — | 30.00 s |
| Also search one large session once/s | 3.53 ms | 4.30 ms | 9.47 ms | 958.93 ms | 31.15 s |
| Also search workspace history once/s | 3.48 ms | 4.13 ms | 9.24 ms | 5801.02 ms | 36.46 s |
| Search and append to the same large session | 3.49 ms | 4.24 ms | 9.28 ms | 2525.57 ms | 33.07 s |

The reader and writer contend for host resources but execute different work. A new event with a distinct body needs a durable blob; each append publishes a history batch and replaces the durable history head. Batching amortizes publication across same-session events. A search at a changed head visits the workspace event list, prepares newly seen text, and then scans the selected scope. Searching outside the verified text cache can open and stream many per-event files. These trials characterize one machine, page-cache state, payload shape and query selectivity. They do not establish a production ceiling or multi-week retention capacity.

Long-lived workloads also need a retention budget. Current per-workspace admission limits are 1,000,000 history commits and 256 MiB of retained history batch JSON, separate from payload blob bytes. At 100 single-event appends/s, the commit-count limit alone represents at most 2.8 hours from empty. The metadata byte limit can bind earlier. The short ingest trials did not exercise either limit.

The [buffered transcript qualification](buffered-transcripts.md) measures
the subsequent implementation, including acceptance, visibility, restart
verification, and searches at a stable head with different query shapes.
