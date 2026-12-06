# Queued arrivals at 1,000 requests per second

The driver schedules 180,000 planning RPCs over 180 seconds. Up to 512 may be outstanding. With `--queue-arrivals`, a call that cannot start keeps its original due time and is sent in order when a slot opens. This models a producer that retains work through backpressure. The default mode continues to skip arrivals at the client limit. Neither mode retries an issued RPC. The test checks every returned ticket, list and search, every durable write receipt, and the contiguous range of acknowledged revisions.

Trials used fresh Linux ARM64 workspaces with 1,000 tickets and 12,000 comments. The mix was 40% ticket context, 20% list, 20% search and 20% durable comment adds with repeated progress text. The daemon and Python generator shared a Docker Desktop VM with a three-CPU container quota and 4 GiB memory limit. Each RPC used a fresh Unix connection. Every trial below offered the same rate and duration.

| Condition | Finished by 180 s | Total finished | Completed/s including drain | Scheduled latency p95 / p99 | Peak in flight | Final drain |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Disk | 179,999 | 180,000 | 1,000.00 | 4.70 / 5.88 ms | 78 | 0.90 ms |
| Disk with timing probes | 179,999 | 180,000 | 1,000.00 | 4.73 / 5.67 ms | 70 | 0.74 ms |
| Workspace on Linux tmpfs | 179,999 | 180,000 | 1,000.00 | 4.58 / 5.59 ms | 74 | 0.16 ms |
| Disk repeat | 179,999 | 180,000 | 999.99 | 4.40 / 5.22 ms | 65 | 2.59 ms |

The last arrival is scheduled 1 ms before the deadline. A final drain of a few milliseconds can represent just its reply. These disk runs demonstrate the target workload on this fixture. Neither reached the cap, so their higher throughput compared with the earlier skip-mode run cannot be attributed to queuing. The tmpfs run removes physical workspace durability for diagnosis only.

## A naturally slow journal publication

The diagnostic binary timestamped journal pwrite/sync, service FIFO dequeue, result production, response writes, search-slot acquisition, worker start/finish and index building. Numeric request IDs joined client and service timings. A separate runtime-events reader recorded GC intervals on the dispatcher domain without event loss. The timers surrounding Eio sync measure wall time until the storage fiber resumes, including operating-system and runtime scheduling.

At second 119.648 one journal sync took 299.95 ms. Its median was 0.645 ms and its p99 was 2.188 ms. Of the requests entering their server handlers during that sync:

| Type | Arrivals | Replied before sync finished |
| --- | ---: | ---: |
| Search | 60 | 60 |
| Ticket context | 119 | 118 |
| Ticket list | 59 | 59 |
| Durable comment | 60 | 0 |

All sixty writes waited in the service queue. Their median FIFO wait was 152 ms and their RPC p95 was 295 ms. New reads could use already published state while the writer was waiting. Over this trial, search worker execution p95 was 0.428 ms (maximum 1.35 ms), search-slot wait p95 was 0.014 ms, and index build CPU p95 was 0.068 ms. The longest recorded dispatcher minor GC was 0.924 ms and major slice 3.77 ms. None explains a 300 ms pause in this interval. Aggregate I/O pressure alone cannot identify the blocked request.

The older 980/s run retained aggregate latency and skip counts without per-request server spans. The queueing mechanism can be tested, but no measurement can recover the missing timeline or prove what caused that particular episode.

## Reproducing a backlog and observing catch-up

A diagnostic executable injected two separate four-second sleeps. The first held the search worker and its execution slot. The second held the storage worker immediately before a journal sync. The C probes released their OCaml domain lock during sleep. These interventions model wall-clock stalls on specific paths. Neither models a CPU-intensive matcher, nor does the induced storage pause measure a four-second filesystem operation.

| Path paused | Start | Waiting at client when released | In flight | Time until at most five calls waited to start | Completions in first second starting at stall onset + 4 s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Search | 45.0 s | 1,451 | 512 | 0.69 s | 2,915 |
| Journal | 89.2 s | 1,465 | 512 | 2.52 s | 1,868 |

At 200 arrivals/s of each affected method, it takes about 2.56 s for one stalled class alone to fill a 512-call client. The other three methods kept completing until the generator ran out of free slots. In each interval, the fourth full second recorded zero completions. On recovery, the generator kept the original order and timestamps and continued accepting 1,000 scheduled arrivals/s.

During the search hold, all 1,022 incoming contexts, 511 lists and 510 writes that entered their handlers got a response before release. During the journal hold, all 1,018 incoming contexts, 509 lists and 509 searches did. All 510 writes that entered their handlers during that pause waited. The daemon could serve unrelated methods in both cases; the shared client cap stopped offering them once enough blocked calls had accumulated.

All 180,000 requests completed with zero skips or errors, including all 36,000 durable writes. Exactly one reply arrived after the window. Including 1.21 ms of final drain gives 999.99/s. Scheduled latency p95 was 23.12 ms, p99 was 1.36 s and p99.9 was 3.64 s. Catch-up recovered volume while preserving the user-visible delay in the measurements.

## CPU scheduling control

One additional three-minute run pinned every daemon thread to the same virtual CPU, leaving the load generator and runtime-events consumer on other eligible CPUs within the same container quota. All 180,000 calls succeeded, with a peak of 207 in flight and a 0.14 ms drain. Overall scheduled p95 increased from 4.73 ms in the normal traced run to 30.20 ms, and p99 reached 109.30 ms.

For the slowest 5% of searches, the RPC averaged 68.39 ms. The time from the client finishing its send to the service reaching the decoded-request handler averaged 61.04 ms. That interval includes socket buffering, accept/service scheduling, frame read and validation. Search worker execution across all searches had a 0.49 ms p95. The single-core trial also increased journal sync/resumption p95 from 0.94 to 4.63 ms and dispatcher minor GC p95 from 0.132 to 0.354 ms. CPU sharing can slow unrelated requests before search admission; the observed search RPC latency alone cannot identify a matcher bottleneck.

## Reproduce the queued client

```sh
python3 bench/steady_rate.py /absolute/path/to/workgraph 80-20 1000 180 \
  --fixture-comments 12 --max-in-flight 512 --queue-arrivals \
  --timeline /tmp/workgraph-queued-seconds.jsonl
```

Each timeline row reports the client calls due but still waiting to begin, calls in flight at the second boundary, completions in that second, and p95 wait and RPC times. Subsecond spikes may be invisible at the boundaries. Overall p95 and p99 include time spent waiting at the client. Per-method RPC p95 starts at dispatch. The 30-second client timeout continues to apply once a request starts.
