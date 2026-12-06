# Planning search dispatch under write load

Searches with no eligible resource text now skip the storage worker. The serial
dispatcher captures the planning revision and evaluates the scope and revision
guards. The storage worker reads prefixes from the current resource versions
when the query selects their text. Search reports coverage and omissions for the
captured revision.

## Matched workloads

We compared `ae5a27c` with the empty-worker skip and two dispatch prototypes on a
10-core M1 Max running macOS 14.5. The prototypes let metadata-only searches
that arrived during a durable commit use the last published revision. One had
unrestricted admission within that window. The other admitted at most one such
search per commit. Searches with eligible blobs remained serialized in both.

Each trial used a fresh durable workspace with 1,000 tickets and 2,000 comments.
Each mixed trial issued four sequential requests per client, with the workload
split evenly across ticket context, ticket list, search and durable comment
addition. Single-client trials issued 800 read requests. Each request opened a
Unix socket. The resource fixture added four distinct searchable blobs of
approximately 16 KiB each. One set of queries included the blobs and another
set selected only tickets on the same fixture. The client checked search
coverage and revision consistency and verified the contiguous set of
acknowledged write revisions.
The source checkout includes the harness at `bench/production_scale.py`.

The 46 trials completed 102,400 measured requests with 24,000 durable write
acknowledgements. Variant order alternated, and the host ran other work. The
one-minute load average at trial start ranged from about 20 to 77. The ranges
below show the spread of per-trial percentiles for this synchronized workload,
including variation from host load and socket retries.

## Empty extraction

With a single client, removing the empty worker call moved the median search
time by about 0.1 ms in both trials. Search p99 was 6.9 and 8.0
ms, compared with 7.6 and 9.4 ms in the controls. Ticket reads in those trials
also varied, so these timings measure the round trip amid broader host
variation.

At 500 clients on the empty-resource fixture, search p99 was 915–928 ms with
the skip and 938–2,679 ms in the control. The slower control also had longer
ticket reads and writes. In the blob-backed fixture, search p99 was 767–920 ms
with the skip and 767–1,005 ms in the control. The variation among controls
limits the latency conclusions to these individual trials.

## Search during a commit

All times are milliseconds. Retries count connect attempts after a transient
pre-send failure across all four methods in one trial. The capped variant used
the empty-worker skip for its control, with three trials per variant. The
unrestricted variant used `ae5a27c`, with two trials per variant.

| Clients and variant | Search p50 | Search p99 | Write p99 | Connect retries |
| --- | ---: | ---: | ---: | ---: |
| 500, control | 433–464 | 886–924 | 878–896 | 484–531 |
| 500, unrestricted | 200–220 | 1,229–1,274 | 1,248–1,391 | 836–971 |
| 1,000, control | 883–912 | 2,603–4,884 | 2,552–4,888 | 2,399–5,138 |
| 1,000, unrestricted | 289–302 | 3,537–7,293 | 4,965–8,072 | 4,113–6,860 |
| 500, skip control | 424–511 | 888–1,804 | 657–1,804 | 321–469 |
| 500, one per commit | 302–374 | 891–2,394 | 1,227–2,753 | 603–817 |
| 1,000, skip control | 812–2,941 | 2,529–6,375 | 2,475–6,234 | 3,096–5,120 |
| 1,000, one per commit | 485–2,422 | 2,537–7,014 | 2,645–7,099 | 3,684–4,867 |

The unrestricted variant raised ticket-list p99 from 851–879 to 1,217–1,308 ms
at 500 clients. When the workspace contained blobs and the query selected only
tickets, the same variant raised write p99 from 953–1,043 to 1,258–1,274 ms.
The one-search cap still increased 500-client write p99 and connection retries
in every pair. At 1,000 clients, it lowered write p99 in one of three pairs.
These results support keeping planning search in the serial dispatcher.

## Correctness checks

The ARM64 Linux test of the unrestricted prototype held a write after the HEAD
rename and before the workspace directory sync. Metadata-only searches returned
pages from the previous published revision while a blob-backed search waited in
the queue. After the sync, that queued search returned the newly committed blob
revision. A metadata search behind a pending close observed the closed
workspace. After reopening, a fresh search saw the committed revision and the
old page guard returned `Conflict`.

The production regression checks that a metadata-only continuation and a
default search scoped away from the blob still succeed if the fixture blob is
missing. A search that needs that blob returns `Corrupt_store`. Existing socket
tests cover revision changes between pages, omission reporting and the resource
text scan budget. The source checkout includes these tests in `test/integration.py`.
