# Reading tickets during durable writes

A ticket or comment read can complete while the persistence worker is syncing
a planning transaction. The service evaluates the read on its owning domain
against the last published immutable planning state. A transaction that changes
a ticket, its prerequisites and its comments becomes visible as one revision.

## What changed

The service can dispatch 25 workspace, project, ticket, comment, activity,
handoff and resource metadata queries this way. It uses the existing request
admission limits, query validation, response format and revision checks. The
capture lives only for the query. There is no queue of retained workspace
snapshots. Writes, receipts, storage-backed search, history joins and observer
polls followed their existing paths in this comparison. For subsequent planning
feed scheduling, see [observer latency](observer-latency.md).

A workspace lifecycle operation reserves its place before enqueueing. While a
close, reopen, registration change, restore or shutdown is pending, reads go
through the dispatcher. Otherwise, reads arriving during planning publication
may run immediately. A reader arriving after acknowledgement sees the committed
revision or a successor within the same open workspace generation.

## Controlled correctness test

The Linux socket test pauses the second root directory sync, after the new
HEAD has been renamed and before it has been acknowledged. While the writer
and an exact retry are still waiting, other clients read the old ticket, list,
comments and revision-bound continuation. After acknowledgement fresh reads
see all four changes and the old continuation reports a conflict.

A second trial returns an I/O error at the same boundary. The old planning
view remains readable, the write outcome is uncertain, and receipt lookups and
new writes remain fenced. After restart, the original identity retrieves the
committed result. A third trial queues a workspace close at the barrier,
then admits another read. That read observes the closed workspace and the
reopened workspace contains the new revision.

## macOS mixed workload

An Apple M1 Max with 32 GiB RAM ran two paired trials per concurrency level
against main commit `7c173a4`. Each began with 1,000 tickets and 2,000
comments. Each client made four requests, one connection per request. One
quarter of clients used each of ticket context, ticket list, planning search
and durable comment addition. The harness checked acknowledgements against
the final workspace head. All 24,000 requests across the eight trials succeeded.

| Concurrent clients and measure | Baseline range | Commit-window range |
| --- | ---: | ---: |
| 500, ticket read median | 534–548 ms | 84–88 ms |
| 500, ticket read mean | 494–499 ms | 224–227 ms |
| 500, ticket read p95 | 603–635 ms | 557 ms |
| 500, ticket read p99 | 605–638 ms | 696–709 ms |
| 500, mixed throughput | 880–886 RPC/s | 1,005–1,027 RPC/s |
| 1,000, ticket read median | 1,068–1,098 ms | 147–156 ms |
| 1,000, ticket read mean | 951–983 ms | 429–450 ms |
| 1,000, ticket read p95 | 1,115–1,146 ms | 1,142–1,269 ms |
| 1,000, ticket read p99 | 1,119–1,153 ms | 1,766–1,928 ms |
| 1,000, search p95 | 1,114–1,147 ms | 1,648–1,667 ms |
| 1,000, durable comment p95 | 1,116–1,146 ms | 1,671–1,696 ms |
| 1,000, mixed throughput | 882–909 RPC/s | 999–1,023 RPC/s |

Ticket latency pools ticket context and list. End-to-end time includes connecting,
any retry sleep, execution and response transfer. At 1,000 clients one matched
pair recorded 777 transient connect retries on baseline and 2,387 on the
candidate. The host had a listen backlog limit of 128. This helps explain why
faster typical reads can coexist with slower burst tails. It does not isolate
the full cost of socket admission or establish an operating system tuning rule.

We also measured a version that let reads bypass the queue at all times. It
reduced ticket latency after sending but amplified connection retries and tail
latency under bursts. Adding a cooperative yield before every fast read also
performed poorly. The selected implementation limits bypass to an actual
planning commit.

Reproduce a mixed trial with a fresh absolute output directory for each binary
and client count. The output includes per-request timing records.

```sh
python3 bench/production_scale.py "$WORKGRAPH_BINARY" "$OUTPUT_DIR" \
  --scenario mixed --clients 1000 --tickets 1000 --rounds 4 \
  --connect-retries 20 --rpc-timeout 120
```

The final source passed `./dev fmt` and `./dev build @fmt @runtest @install` on
macOS ARM64 and Debian 12 ARM64. The Linux POSIX storage qualification passed
all 60 publication-fault and 14 recovery cases. Its generated API schema
matched the baseline byte for byte. Running the new tests against the baseline
produced the two expected timeouts at the parked sync. The queued-close case
also passed on the baseline.

## Full 1,000-agent workflow on macOS

Four trials ran in baseline, candidate, candidate, baseline order. Each client
registered, claimed a distinct ticket, read its context and recorded progress
three times, and finished the ticket. All four trials completed 9,000 out of
9,000 RPCs with 1,000 distinct claims and finishes. The candidate here is the
final formatted implementation. To reproduce, use the command above with
`--scenario hot --rounds 3 --work-ms 1000` in place of the mixed scenario and
its round count.

| Measure | Baseline trials A / B | Candidate trials A / B |
| --- | ---: | ---: |
| Ticket context median | 606 / 992 ms | 2.4 / 2.7 ms |
| Ticket context mean | 612 / 1,522 ms | 79 / 142 ms |
| Ticket context p95 | 993 / 3,628 ms | 625 / 583 ms |
| Ordinary request mean | 693 / 1,403 ms | 452 / 825 ms |
| Ordinary request p95 | 1,211 / 3,817 ms | 1,064 / 2,918 ms |
| Finish ticket p95 | 1,222 / 1,009 ms | 1,096 / 3,032 ms |
| Elapsed until last assignment | 2.66 / 9.79 s | 2.54 / 2.49 s |
| Elapsed until all agents finished | 11.01 / 20.56 s | 9.00 / 13.41 s |
| Transient connection retries | 1,454 / 3,028 | 531 / 567 |

Each candidate trial improved context p95 relative to both baseline trials.
Elapsed workflow time varied with host load and the ranges overlap. These two
trials per build establish neither a fixed workflow speedup nor a guaranteed
write latency under load.

## Linux mixed workload

The same request mix ran on a 10-vCPU Debian 12 ARM64 virtual machine with
overlayfs, a socket backlog limit of 4,096 and one matched pair per concurrency
level. The 500-client baseline ran first and the 1,000-client baseline ran
last. All 12,000 requests succeeded, including 3,000 acknowledged writes with
contiguous revisions. Neither binary needed a connection retry.

| Measure | 500, baseline → candidate | 1,000, baseline → candidate |
| --- | ---: | ---: |
| Pooled ticket read median | 914 → 219 ms | 1,769 → 421 ms |
| Pooled ticket read mean | 834 → 233 ms | 1,586 → 458 ms |
| Pooled ticket read p95 | 963 → 860 ms | 1,852 → 1,808 ms |
| Ticket context p95 | 963 → 268 ms | 1,852 → 505 ms |
| Ticket list p95 | 963 → 861 ms | 1,852 → 1,810 ms |
| Search p95 | 963 → 899 ms | 1,853 → 1,839 ms |
| Durable comment p95 | 963 → 897 ms | 1,853 → 1,836 ms |
| Mixed throughput | 528 → 625 RPC/s | 548 → 592 RPC/s |

Ticket context had the clearest tail improvement. A client that lists tickets,
searches or writes can still wait behind substantial work under contention.
