# Batching related planning writes

Use [`transaction.apply`](../../skills/workgraph/references/api/transaction.apply.md)
when one caller has a set of supported planning changes ready and wants them
to succeed or fail together. The caller supplies one workspace, actor, optional
run and mutation identity. The daemon checks the operations in order, publishes
one planning revision and returns the ordered operation results in one durable
receipt. Save the full request to retry it exactly after an uncertain outcome.
For steps that depend on an intervening read or separate acknowledgement, use
the individual methods.

## Matched workload

Each trial starts with 1,000 tickets and 2,000 comments. Each caller has four
comments ready for a distinct ticket, with the same IDs, target, text, actor and
operation order in both modes. The callers start together. In separate mode,
each caller waits for each comment acknowledgement before sending the next.
In batched mode, each caller sends one four-operation transaction. Concurrent
callers still submit independent requests in both modes. Every RPC opens a
fresh connection. The harness retries transient connection failures before
sending any bytes.

Caller completion runs from the common start until that caller receives its last
durable acknowledgement. Throughput counts comments, with elapsed time ending
at the last caller acknowledgement. The time difference includes both storage
and transport work. Setup, verification and restart are outside the timed span.
After recording timings, the harness checks contiguous acknowledged revisions,
restarts the daemon, compares every original result with an exact retry and
checks all the comment IDs and text. The replays must leave the head unchanged.

Run with Python 3.11 or later and a fresh absolute output directory per trial.
The output includes individual RPC samples.

```sh
python3 bench/transaction_batching.py "$WORKGRAPH_BINARY" "$OUTPUT_DIR/separate" \
  --mode separate --clients 1000
python3 bench/transaction_batching.py "$WORKGRAPH_BINARY" "$OUTPUT_DIR/batched" \
  --mode batched --clients 1000
```

## Results

The commit-window daemon at `964c8b8` ran two pairs at each caller count.
The order of the modes was reversed in the second pair. Timings are in
milliseconds and each cell shows separate → batched.

### macOS 14.5, Apple M1 Max, APFS

| Callers, trial | Caller p95 | Caller p99 | RPC p95 | Comments per second | Connect retries |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 A | 5.12 → 2.42 | 5.12 → 2.42 | 1.32 → 2.33 | 781 → 1,652 | 0 → 0 |
| 1 B | 5.02 → 1.19 | 5.02 → 1.19 | 1.44 → 1.14 | 798 → 3,359 | 0 → 0 |
| 500 A | 3,495 → 898 | 3,516 → 920 | 1,711 → 879 | 568 → 2,156 | 81 → 304 |
| 500 B | 7,660 → 4,620 | 7,689 → 4,879 | 3,211 → 4,605 | 260 → 407 | 339 → 539 |
| 1,000 A | 58,481 → 6,245 | 58,535 → 6,628 | 23,866 → 6,222 | 68 → 591 | 2,211 → 812 |
| 1,000 B | 5,453 → 2,011 | 5,508 → 2,210 | 1,532 → 1,987 | 724 → 1,795 | 813 → 811 |

Batching reduced caller completion times in both pairs at every concurrency
level. Some individual batched RPCs took longer than the separate requests at
the corresponding percentile. In the first 1,000-caller separate run, the
after-send p95 was 23.9 seconds and the connection p95 was 196 ms. The two
repetitions show how widely burst timing can vary on this host.

### Debian 12 ARM64, 10-vCPU VM, overlayfs

| Callers, trial | Caller p95 | Caller p99 | RPC p95 | Comments per second |
| --- | ---: | ---: | ---: | ---: |
| 1 A | 14.60 → 42.63 | 14.60 → 42.63 | 4.56 → 42.01 | 274 → 94 |
| 1 B | 20.49 → 3.57 | 20.49 → 3.57 | 6.38 → 3.49 | 195 → 1,121 |
| 500 A | 10,854 → 2,116 | 10,993 → 2,217 | 3,590 → 2,107 | 181 → 894 |
| 500 B | 18,493 → 2,530 | 18,681 → 2,680 | 6,461 → 2,521 | 107 → 738 |
| 1,000 A | 33,110 → 4,411 | 33,318 → 4,599 | 11,586 → 4,388 | 120 → 861 |
| 1,000 B | 30,332 → 4,021 | 30,487 → 4,169 | 10,269 → 3,997 | 131 → 951 |

Debian needed zero connect retries. Both pairs at 500 and 1,000 callers saw
lower caller p95 with batching. The one-caller trials varied in direction.
Across both platforms, all 30,020 timed RPCs acknowledged 48,032 comments,
and all replies and comments matched after restart. Each batched trial
used one fourth as many planning revisions and write RPCs for the same
number of comments. These are write-only bursts using four small same-ticket
operations. The measurements do not estimate savings for a full agent workflow.

## Independent requests

The service currently prepares each real write against the last published
state, commits it and then publishes the new in-memory state. Each successful
request has its own sequence, chained file, mutation key, request hash and
stored response. The store syncs the transaction payload and its directory
entries before it can replace and sync the workspace's HEAD. Recovery walks
from HEAD and reconstructs each receipt from its transaction.

A daemon group could preserve this format. It would prepare a bounded,
contiguous prefix of eligible writes to one workspace in dispatcher order,
using each preceding candidate as the next request's input. The store would
keep every transaction file and its exact receipt, sync the member payloads,
sync the transaction directory entries and publish one HEAD pointing at the
end of the chain. It would then publish the last in-memory state and resolve
the corresponding replies. A busy workspace could share the two transaction
directory syncs and one HEAD replacement across the group. Every transaction
payload still requires a file sync, including verified orphan files adopted
after an interrupted attempt. A group can take only already-admitted work,
with a bound on member count and encoded bytes. This avoids adding a wait to
an uncontended write.

The scheduling and failure policy requires its own qualification. Group
formation must respect queued reads, workspace lifecycle operations and
capture barriers. Operations that touch history or manage uploads need their
existing ordering and cleanup guarantees. Domain rejections and no-write
observations evaluated on a tentative prefix can only be returned once
their dependencies are published. Exact duplicates within a group need
to share the original result, and mutation key reuse with different input
must still conflict. A known failure before HEAD publication leaves the
previous revision in place. Once HEAD publication is attempted, the service
must fence uncertain outcomes until recovery establishes which receipts exist.
The fault matrix needs multi-receipt coverage across individual file syncs,
transaction directory sync, HEAD replacement and final directory sync, plus
replay, conflicts and lifecycle barriers.

### Storage-only probe

An offline Debian probe installed 256 existing, independently keyed comment
transactions from a matched run into fresh workspaces. It synced every payload
and used the existing transaction and HEAD formats. Installing with one HEAD
replacement per transaction took 848 and 867 ms. Installing the same files in
groups of 16 took 301 and 278 ms, with two repetitions in reversed order.
The daemon reopened each workspace, returned every original receipt and
comment, and rejected a changed payload under an existing receipt key.

In two additional staged-interruption cases, only the first transaction file
had been renamed or the full group had been installed before HEAD publication.
The daemon reopened at the original revision with all 16 receipts absent.
After a third interruption with HEAD renamed and no final directory sync,
the daemon reopened with all 16 receipts present and exact retries succeeded.
These probes used an intact filesystem to check replay and ordering.

The prototype establishes storage-format feasibility and measures storage
installation time. Live grouping requires a dispatcher and store change with
multi-request fault injection, uncertainty fencing, exact receipt handling and
read and lifecycle barrier tests. Keep serving independent requests through
the current commit path until that behavior is qualified.
