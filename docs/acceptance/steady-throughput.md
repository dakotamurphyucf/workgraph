# Sustained local request rates

These measurements used the earlier file-per-transaction planning store. For the
current one-sync format and its measurements, see the [planning journal qualification](planning-journal.md).

We measured the rate a populated Workgraph daemon could complete when clients offered requests at evenly spaced times. The producer scheduled arrivals independently of previous replies. This captures backlog growth that a client waiting for each reply would hide.

For the format-7 candidate, including measured sync counts and three-minute tests with 500 active transcript sessions, see [integrated segment journal and planning writes](buffered-transcripts.md#integrated-segment-journal-and-planning-sync-counts).

## Workload and interpretation

The reviewed Linux ARM64 binary at commit `868e71f` (SHA-256 `d42496ed082486847e178cb3623b3e3a48bb3173c48cc732472b908f73561323`) ran on Debian 12 in a Docker Desktop Linux VM on an Apple M1 Max. The daemon and Python client shared the three-CPU quota, 4 GiB RAM limit and overlay filesystem. Each test started a new daemon with grouped planning writes, seeded one workspace with 1,000 tickets and 2,000 comments, then opened a fresh local Unix connection per RPC. There was no SSH, browser or HTTP proxy. The client made no retries.

* **80/20** sends two ticket-context reads, one five-ticket list, one workspace text search and one durable comment write per five arrivals. Each position in the cycle visits all 1,000 tickets over time. One in five requests adds a comment to the searchable corpus.
* **Mixed (75/25)** cycles through ticket context, a five-ticket list, a workspace text search and a durable comment write. The search corpus grows over time because each fourth request adds a comment.
* **Writes** adds durable comments to tickets across the workspace. Every acknowledged revision must appear exactly once in the contiguous range between the initial and final workspace heads.
* **Ticket context** retrieves a ticket and up to five items of context. **Search** asks for up to five hits for a ticket-title phrase. Both verify the result. The read-only fixtures remain fixed in size.
* **Daemon load** reads small in-memory ingress counters. It exercises the same socket, framing and response parsing with little application work. This is a reference for the cost of a lightweight request.

We report completed requests divided by the arrival window plus any time needed to drain. Latency starts at the intended arrival, including time waiting in the client. If the configured number of requests is already outstanding, that scheduled request is counted as skipped. The initial runs allowed 128 outstanding requests and the latency-tolerant 80/20 comparison allowed 1,024. A skipped arrival is client-side load shedding. It is counted against the offered rate, and the reported latency only describes completed requests. An RPC error is counted separately.

For this experiment a rate passes if at least 99% of the target throughput is achieved, every scheduled request succeeds without skips or retries, and p95 latency stays at or below 100 ms. This threshold is an interpretation choice. It is not a Workgraph guarantee. Short steps find the approximate operating range. Longer holds check whether the rate persists as the workspace and queues grow. Production sizing should use the actual request mix, durability configuration, data size and latency requirements.

## Measured 80/20 capacity

Across three-minute trials, the highest tested rate meeting the low-latency criterion was 200.0 completed requests/s. The highest three-minute rate completing every scheduled arrival was 397.1/s. The highest three-minute completion rate allowing skipped arrivals was 479.3/s. The highest shorter-window rate was 734.5/s over 30 seconds. Each number describes this particular client, host, fresh starting workspace and request mix.

| Duration | Outstanding limit | Offered/s | Completed/s, including drain | p95 / p99 (ms) | Successful / scheduled | Skipped | Drain (s) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 15 s | 128 | 100 | 100.0 | 9.7 / 12.5 | 1,500 / 1,500 | 0 | 0.000 |
| 15 s | 128 | 200 | 199.6 | 12.8 / 40.8 | 3,000 / 3,000 | 0 | 0.029 |
| 15 s | 128 | 300 | 215.6 | 1,427.5 / 1,585.1 | 3,313 / 4,500 | 1,187 | 0.370 |
| 30 s | 1,024 | 125 | 125.0 | 9.1 / 11.0 | 3,750 / 3,750 | 0 | 0.000 |
| 30 s | 1,024 | 200 | 200.0 | 7.8 / 8.8 | 6,000 / 6,000 | 0 | 0.002 |
| 30 s | 1,024 | 300 | 300.0 | 6.9 / 8.3 | 9,000 / 9,000 | 0 | 0.001 |
| 30 s | 1,024 | 500 | 500.0 | 6.7 / 9.0 | 15,000 / 15,000 | 0 | 0.002 |
| 30 s | 1,024 | 750 | 673.9 | 2,556.4 / 3,274.8 | 22,500 / 22,500 | 0 | 3.389 |
| 30 s | 1,024 | 1,000 | 731.2 | 3,827.0 / 3,899.5 | 24,752 / 30,000 | 5,248 | 3.852 |
| 30 s | 1,024 | 1,500 | 734.5 | 3,735.9 / 3,890.8 | 24,735 / 45,000 | 20,265 | 3.674 |
| 180 s | 128 | 75 | 75.0 | 11.7 / 13.7 | 13,500 / 13,500 | 0 | 0.000 |
| 180 s | 128 | 100 | 98.7 | 11.9 / 2,373.1 | 17,769 / 18,000 | 231 | 0.000 |
| 180 s | 1,024 | 200 | 200.0 | 8.3 / 10.0 | 36,000 / 36,000 | 0 | 0.002 |
| 180 s | 1,024 | 300 | 291.5 | 4,113.9 / 10,336.4 | 52,743 / 54,000 | 1,257 | 0.921 |
| 180 s | 1,024 | 412 | 397.1 | 1,774.9 / 5,765.4 | 74,160 / 74,160 | 0 | 6.739 |
| 180 s | 1,024 | 750 | 479.3 | 7,202.8 / 7,891.1 | 89,962 / 135,000 | 45,038 | 7.698 |
| 180 s | 1,024 | 1,500 | 478.4 | 7,081.7 / 7,698.0 | 89,659 / 270,000 | 180,341 | 7.432 |

Every issued RPC in these trials succeeded. For each trial the final workspace head matched the contiguous span of acknowledged writes. The overload rows include all client-side skips in the denominator. The client can accumulate more than a second of backlog and still complete all requests after the arrival window ends. A passing short run does not establish that the same rate will continue as the searchable dataset grows. A larger outstanding limit was not the only difference across runs; the shared host also varied.

At 200/s, the client had at most six requests outstanding. At 412/s, p95 went from 9.8 ms in the first half to 4.15 s in the second. Up to 922 requests were outstanding and the run took 6.74 s to drain. At 300/s a separate run skipped 1,257 arrivals. The trials establish operating points rather than a precise or repeatable threshold. At saturation the issued mix can also differ slightly from the scheduled 80/20 mix because the client skips individual arrivals.

A fleet of 1,000 active agents issuing one RPC each every ten seconds generates 100 requests/s on average. Issuing one every second generates 1,000/s. Background monitoring and retries add to those figures. Size against the busiest shard and the measured mix, then reserve headroom for bursts and recovery.

## Other operations and workloads

On this host, a three-minute 75/25 mix sustained 100 requests/s at 9.93 ms p95. It completed all 18,000 operations. At 200/s the first 45-second trial passed at 8.96 ms p95, but a fresh three-minute run completed 34,874 of 36,000 scheduled requests at 193.74/s and 1,256 ms p95. Growing data and variable host service time make short saturation runs unreliable guides to a longer operating rate.

| Workload | Offered rate | Duration | Completed/s | p95 | Scheduled arrivals skipped |
| --- | ---: | ---: | ---: | ---: | ---: |
| Durable comment writes | 100/s | 90 s | 100 | 11 ms | 0 |
| Durable comment writes | 250/s | 45 s | 233 | 739 ms | 751 |
| Ticket context | 225/s | 45 s | 225 | 4.4 ms | 0 |
| Ticket context | 450/s | 45 s | 346 | 990 ms | 4,700 |
| Workspace searches | 250/s | 45 s | 250 | 5.0 ms | 0 |
| Workspace searches | 500/s | 45 s | 448 | 357 ms | 2,352 |
| Daemon load counters | 4,000/s | 12 s | 4,000 | 2.8 ms | 0 |
| Daemon load counters | 4,000/s | 45 s | 3,869 | 43 ms | 5,885 |
| Daemon load counters | 8,000/s | 12 s | 7,918 | 16 ms | 982 |

All issued requests succeeded in these rows. The daemon-load trial includes transport, incoming connection setup and JSON processing. At 8,000/s, the client's own p95 dispatch delay was 10 ms, so this setup cannot identify a server-only protocol ceiling. Cheap counter reads can run at a much higher rate than operations that assemble ticket context, search the corpus or publish data to disk.

## Where another optimization could help

Planning already keeps the current state in memory and persists the changes. Recovery verifies and replays the committed transaction chain. Each transaction has its own immutable file and receipt. With grouped publication enabled, up to 16 already queued eligible writes in one workspace share the transaction-directory syncs and the durable replacement of `HEAD.json`. Each new transaction file still gets its own file sync. Readers eligible for a published capture can use the last committed revision while the next one is being made durable. [Planning durability contract](../extension-contracts.md) · [On-disk layout](../operator-guide.md#runtime-layout) · [Grouping and fault tests](grouped-planning-writes.md)

Two experiments address different costs.

1. Profile the steady mix on successive fixed-size corpora. Collect per-method queue time, execution time, CPU, allocations, and time encoding the reply. Compare scoped with workspace-wide searches. An unscoped search currently visits all searchable sources. If profiling confirms that scan dominates, test a revision-consistent incremental candidate index for substring search, retaining the existing exact match, ordering, visibility and coverage semantics. Measure write-side maintenance and memory as well as reads. For ticket context, measure lookup, assembly and encoding separately before choosing a cache or index. [Current search behavior](search-scale.md)
2. Measure actual group sizes and the time in file sync, directory sync and publication under the same steady load. If per-member syncs dominate, prototype packing a queued group into a single immutable segment with one data sync and a durable head. This preserves a commit boundary and could reduce file operations without introducing an intentional wait at light load. Measure group sizes of one as well as full groups. Preserve exact receipts, crash recovery, blob ordering, fencing and portability. A longer-lived append file would additionally need explicit record framing and recovery of a partial final write. Periodic verified state checkpoints would target restart time and should be measured separately.

An earlier Linux burst trace found that one 5.44-second search spent 4.67 seconds queued and 3 ms executing. In the steady mix every fifth arrival adds searchable data. Both queueing and corpus size merit measurement; the aggregate saturation curve alone cannot assign a percentage to either. [Queue and service attribution](request-tail-attribution.md) · [Writer-stall experiments](observer-latency.md#investigating-the-slow-progress-writes)

## Scaling across daemons

A workspace is a natural unit of ownership. Keep a tenant, project family or job with tightly coupled tickets in one workspace and route that workspace to one writable daemon. Use globally qualified references such as (shard, workspace, ticket) for links outside it. Two independently writable copies of a restored workspace would diverge.

A small integration check started two daemons with separate roots and sockets. A client read a committed planning change on A, applied a deterministic comment mutation on B, reread A's change from the old position and retried the exact B request. Both deliveries returned the same comment ID, and the destination workspace advanced by one revision. This verifies a building block for asynchronous coordination. An application must persist its per-source cursor and retry envelope, and advance the cursor only after the destination acknowledgement. The cursor identifies a workspace, source and lineage. Reconcile if a restored or replaced shard invalidates it. Feed metadata can identify what changed; retrieve bodies through the relevant APIs.

Workgraph supplies local transactions, durable receipts, cursor-based observation, verified export and restore, and conditions for modelling a dependency that an outside service satisfies. An external system must supply shard placement and routing, ownership transfer and fencing during failover, cross-shard retry and reconciliation, global search or aggregates, and observability. Atomic multi-daemon commits, global ordering, replica consensus and automatic rebalancing are outside the daemon interface. A hot workspace still has one planning writer. Copying projects across daemons also changes which dependencies and claims Workgraph can enforce locally.

Horizontal scaling is a reasonable design for many independent workspaces. Aggregate usable capacity depends on the busiest shard, independent CPU and durable storage, and the extra writes and reads spent on cross-shard coordination. A shared disk, a central dispatcher receiving all queries or frequent cross-shard dependencies can dominate the fleet. Single-daemon rates do not predict linear cluster throughput or validate high availability. [Transaction and observation contracts](../extension-contracts.md) · [Remote access](../remote-cli.md)

## Sustained traffic with agent transcripts

The transcript fixture starts with 1,000 tickets and 2,000 comments. Its planning reads are 40% ticket context, 20% ticket lists and 20% workspace text search in the two 80%-read mixes. A transcript write appends one unique 2 KiB event to one of 64 sessions. The payload and searchable text have identical bytes, as when a harness records a message verbatim. The additive mix retains the original planning traffic and adds an append every ten planning calls.

Throughput includes the durable response for each append. After the timed interval the harness restarts the daemon, reopens each session, verifies contiguous sequence numbers, and reads back the exact payload of every acknowledged event. Restart and verification are outside the reported latency. The benchmark exercises planning search during history ingestion. Finding words inside the growing transcript requires a separate history-search workload.

Linux ARM64, three-CPU quota, 4 GiB RAM, local VM disk, 128 outstanding calls. Control was `877957a`. The candidate reuses verified blob identities within each history append and serves eligible planning reads while the storage owner publishes history. Each row is one independent trial. Every submitted request succeeded. Skips count scheduled arrivals the client could not issue at its concurrency bound.

| Build | Mix | Offered/s | Seconds | Completed/s | Skips | p95 / p99, ms | Verified events after restart |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Control | 80-20 | 500 | 180 | 500.00 | 0 | 5.84 / 8.18 | 0 |
| Control | 80-10-10 | 500 | 60 | 499.97 | 0 | 7.95 / 70.85 | 3,000 |
| Control | 80-20-history | 500 | 60 | 499.97 | 0 | 8.41 / 14.52 | 6,000 |
| Candidate | 80-10-10 | 550 | 180 | 500.97 | 8,823 | 259.53 / 1625.72 | 9,082 |
| Candidate | 80-20-history | 550 | 180 | 427.90 | 21,976 | 147.89 / 2957.15 | 15,773 |
| Candidate | planning-plus-history | 550 | 60 | 549.94 | 0 | 7.64 / 10.47 | 3,000 |
| Candidate | 80-10-10 | 500 | 180 | 466.13 | 6,096 | 6.76 / 2087.86 | 8,477 |
| Control | 80-10-10 | 500 | 180 | 486.88 | 2,360 | 7.90 / 65.23 | 8,772 |

At 500/s with 10% planning writes and 10% transcript writes for three minutes, ticket-context p95 fell from 6.57 to 3.72 ms, while workspace-search p95 rose from 3.91 ms to 2,084.93 ms. The candidate completed fewer scheduled arrivals. These runs establish a throughput and tail-latency concern. They cannot attribute it to either candidate change or establish a long-run ceiling. Keep the combined candidate under local review. Measure the two changes independently, including time waiting for the search slot, waiting for the dispatcher to capture a revision, and executing the actual search.

## Reproduce

Build the daemon and run the benchmark with Python 3.11 or later. It prints offered and completed rates, p95 and p99 latency, p95 in each half, peak outstanding requests, scheduler lag, skipped arrivals, failures and drain time. Each run cleans up its own disposable workspace.

```sh
python3 bench/steady_rate.py /absolute/path/to/workgraph 80-20 200 180
python3 bench/steady_rate.py /absolute/path/to/workgraph 80-20 300 180 --max-in-flight 1024
python3 bench/steady_rate.py /absolute/path/to/workgraph 80-10-10 500 180
python3 bench/steady_rate.py /absolute/path/to/workgraph 80-20-history 550 180
python3 bench/steady_rate.py /absolute/path/to/workgraph planning-plus-history 550 60
```

## Where workspace searches spent their time

One instrumented repeat per build used the same three-minute, 500 RPC/s
80-10-10 fixture above (100 workspace searches and 50 history appends/s).
The candidate ran first. Both builds completed all 90,000 arrivals and recovered
9,000 transcript payloads after restart. Client search p95 was 3.65 ms for the
control and 3.55 ms for the candidate. The repeat did not reproduce the earlier
two-second p95. Use these measurements to identify a queueing mechanism. More
paired runs would be needed to attribute the earlier regression.

| Mean elapsed time per workspace search | Control | Candidate |
| --- | ---: | ---: |
| Waiting before acquiring the search slot | 351 µs | 1,031 µs |
| Holding the slot, including capture and worker time | 1,033 µs | 1,096 µs |
| Waiting for the dispatcher to begin capture | 92 µs | 120 µs |
| Of that dispatcher wait, time overlapping history publication | 38 µs | 84 µs |
| Building candidate documents on the worker | 574 µs | 610 µs |
| Matching, counting and producing matched snippets on the worker | 231 µs | 234 µs |
| Entire worker query, including the preceding two stages | 850 µs | 889 µs |

Monotonic timestamps covered all 18,000 searches in each process. Hold time
extends from acquisition to immediately before the buffered trace record and
release. Worker timings include scheduling pauses. History overlap measures
the dispatcher waiting for the history command on the storage worker, including
its durable publication. It does not isolate individual filesystem syncs.
The worker searched planning data; this workload did not call history.search.

Mean slot utilization was 10.3% on the control and 11.0% on the candidate.
The longest candidate hold was 219.8 ms, including 219.0 ms waiting to begin
capture during history publication and 0.67 ms on the search worker. The next
search waited 210.6 ms just to acquire the slot. In the slowest 5% by measured
server search time, queueing before acquisition accounted for 68% of elapsed
time on the control and 84% on the candidate. The measured rate establishes
operation at 100 searches/s for these runs; extrapolating peak throughput from
mean hold time would miss changes in contention and corpus size.
