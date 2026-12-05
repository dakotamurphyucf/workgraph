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
uncached head still replays and verifies its durable prefix. Each search worker
can retain up to 2 MiB of verified small text per workspace index. Large texts
are streamed and searched across chunk boundaries.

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

## Reproduce

Build the two executable versions separately. Give the script a new directory
with room for the retained workspace. It generates the fixture with the baseline,
checks complete responses, and prints each series as JSON Lines.

```sh
python3 bench/history_scale.py /absolute/baseline/workgraph /absolute/candidate/workgraph \
  /tmp/workgraph-history-comparison --batches 32 --samples 5
```

For planning search, see the [retained-workspace comparisons](search-scale.md).
