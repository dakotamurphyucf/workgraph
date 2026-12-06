# Durable planning writes with one journal sync

A format-8 workspace appends planning changes, exact retry receipts and new inline
resource bytes to the same checksummed frame. After one successful file sync the
daemon publishes the revisions in memory and acknowledges the callers. A workspace
reopens by replaying the portable base plus complete journal frames. An incomplete
last frame is discarded. A complete frame with a bad checksum causes recovery to
fail. A portable export materializes individual transaction records and resources
as of the captured revision. There is no background checkpoint or automatic
reclamation of the planning journal in this implementation.

A lone write follows this path immediately. With default grouping,
consecutive eligible requests already queued for the same workspace can share a
frame. Each request has an independent mutation ID, revision and receipt. The
default limit is 64. Operators can tune the count and byte budgets.
[Configuration and supported ranges](../../skills/workgraph/references/administration.md#group-queued-planning-writes)

A write queued behind one already syncing may enter the next group. First activation and adopting
a previously external file can require additional syncs. Buffered acceptance is
available separately for transcript appends. Planning acknowledgements are durable.

## Measured disk operations

The comparison used a local Linux ARM64 VM with a three-CPU quota, the same
workload driver, an activated workspace and grouping enabled in both daemons.
A Linux interposer counted successful `fsync` calls during each request. It also
timed those calls. Both Linux executables requested a listen backlog of 1,280
under a kernel ceiling of 4,096. The Mac used for correctness checks reported
a kernel ceiling of 128. A listen backlog counts connections awaiting accept.
It is independent of accepted connections and the number of writes per group.
The throughput figures below compare Linux builds on the same host. The driver verified the exact
revision sequence and decoded the new frames to count how many callers shared each sync.

| Operation | Previous planning files and HEAD | Planning journal |
| --- | ---: | ---: |
| Edit a ticket | 4 | 1 |
| Add a comment | 4 | 1 |
| Put a fact | 4 | 1 |
| Put a new text resource | 6 | 1 |
| Create five distinct resources in one atomic transaction | 10 | 1 |
| Five separate bursts of 50 simultaneous comments, total | 313 | 7 |

The five journal bursts formed groups of 1+49, 50, 1+49, 50 and 50. Every caller
received a durable revision. Across these bursts, per-burst client p95 ranged
from 13.4 to 40.9 ms, compared with 79.6 to 112.9 ms previously. The longest
journal fsync in these bursts took 1.23 ms. These measurements illustrate why
one sync can serve many writes and why one millisecond is not a latency bound.
Serialization, scheduling, admission and encoding the response also take time.
The syscall trace is separate from the sustained throughput tests.

## Three-minute workloads

The planning fixture starts with 1,000 tickets and 2,000 comments. Each run uses
a fresh copy and up to 512 outstanding requests. In the isolated 50-comments/s
test, both daemons completed all 9,000 writes. Scheduled-arrival-to-reply p95
fell from 13.95 to 12.68 ms, and p99 fell from 25.50 to 16.80 ms. Peak
outstanding requests fell from 12 to 5. These times include the client's own
scheduling delay (p95 of 4.98 and 5.73 ms, respectively).

With 400 planning reads and 100 durable comments offered per second, the first
paired run gave the following results. The rates include final drain. The
benchmark checks the exact revision span of every acknowledged write.

| Three-minute 80/20 test | Previous | Journal |
| --- | ---: | ---: |
| Completed of 90,000 offered | 85,655 | 90,000 |
| Completed requests/s | 475.72 | 499.94 |
| Scheduled arrivals skipped by the client | 4,345 | 0 |
| Request errors | 0 | 0 |
| Overall p95 / p99 (ms) | 787 / 5,705 | 49 / 395 |
| Ticket context p95 (ms) | 280 | 15 |
| Ticket list p95 (ms) | 284 | 16 |
| Workspace search p95 (ms) | 375 | 26 |
| Durable comment p95 (ms) | 5,253 | 120 |

For the journal run, overall p95 rose from 23 ms in the first half to 86 ms
in the second. Work per request and host conditions still matter as the
workspace accumulates comments.

The reversed pair completed all 90,000 requests on both builds. Journal versus
previous overall p95 was 24 vs 49 ms, comment p95 was 44 vs 131 ms, and overall
p99 was 195 vs 132 ms. In this pair the older build also had slightly faster
read p95. Disk sync counts improved consistently. The end-to-end results vary
by operation and run, especially in the tail. At an offered 500/s these tests
measure a workload point rather than a maximum.

### Planning reads with transcript ingestion

A second workload offered 395 planning reads, 5 durable comments and 100
buffered transcript appends per second across 500 sessions. In the immediate
three-minute baseline/journal pair, the baseline completed 498.75 successful
requests/s and refused 224 appends. The journal completed 499.99/s with zero
refusals. All 18,000 accepted journal events were verified after restart.
Socket p95 went from 112 to 11 ms for ticket context, 26 to 6 ms for planning
search, 283 to 38 ms for comments and 194 to 18 ms for buffered appends.

Host contention matters. An earlier candidate run overlapping other host work
completed 487.67/s, skipped 1,661 arrivals at the client and refused 557
appends. All 17,139 accepted events recovered. An earlier baseline run also
completed the full offered load. The journal reduced the cost of planning
publication. These runs do not establish a higher ceiling for transcript ingestion.

### Finding the durable writer ceiling

The saturation probe keeps one write outstanding per client over a real Unix
socket. It sends 64-byte comments to 32 tickets and reads a separate ticket
and the planning change feed twice per second each. Each matrix cell gets a
fresh daemon, five seconds of warmup and a 180-second measurement window.
The reported rate counts durable acknowledgements received inside the window.
Final drain is reported separately. The harness switches to a fresh workspace
after 40,000 writes, includes that time, then verifies every receipt against
the checksummed journal. This measures hot planning writes across a succession
of workspaces. A single indefinitely growing workspace, an open-loop 80/20
mix and an agent pausing between calls are different workloads.

With 512 clients continuously issuing writes, the cap changed both throughput
and latency. Every scheduled observer read succeeded in these four runs, and
no writes received admission refusals.

| Max writes/group | Durable writes/s | Actual writes/frame, mean / max | Write p95 | Independent ticket p95 | Change-feed p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 16 | 3,775 | 16 / 16 | 330 ms | 4.2 ms | 3.8 ms |
| 64 | 6,802 | 64 / 64 | 167 ms | 13.0 ms | 14.0 ms |
| 256 | 8,109 | 129 / 256 | 121 ms | 51.7 ms | 52.8 ms |
| 1,024 | 8,120 | 139 / 511 | 123 ms | 45.4 ms | 45.0 ms |

The last two rates differ by 0.13%, below what one run per setting can
resolve. These caps give similar throughput on this fixture. A higher cap
permits a larger group when the queue contains one. It never waits for enough
writers to fill a group. The read latencies include scheduling, assembling
ticket context, and returning the reply on an already connected socket. The
benchmark sends only two reads per second per observer, so their p95 measures
responsiveness during saturation, not read capacity.

At the 1,024 cap with 64-byte comments, increasing simultaneous clients from
64 to 128, 512 and 1,024 gave 4,614, 5,934, 8,120 and 7,620 durable writes/s.
Write p95 was 30, 45, 123 and 250 ms. Ticket read p95 for successful reads
was 6.1, 12.8, 45.4 and 143.8 ms. At 1,024 clients, each observer had 16 of
360 attempts refused at admission. No writes were refused. This is the
1,024-outstanding-operation workspace limit, separate from grouping and socket
backlog. The largest observed group in that run held 953 writes. Flooding
the daemon with more clients reduced throughput and left fewer opportunities
for monitoring.

With 128 clients, increasing each comment from 64 bytes to 2 KiB reduced
throughput from 5,934 to 3,463 durable writes/s. Write p95 rose from 45 to
66 ms and independent ticket read p95 from 12.8 to 23.7 ms. All writes
succeeded at both sizes. Retained workspace data, transaction mix and storage
hardware matter when applying these measurements elsewhere.

In separate 12-second Linux POSIX diagnostics the time inside successful
planning-journal fsync calls was 21.4%, 10.8%, 9.5% and 8.9% of elapsed
time at caps of 16, 64, 256 and 1,024 respectively. There is one planning
writer, so those intervals do not overlap one another. They can overlap
client or reader work. The balance includes write preparation, framing,
other filesystem operations, scheduling and transport. It is not a direct
measurement of preparation CPU time. This is why dividing batch size by
one assumed sync duration overestimates daemon capacity.

### Where an independent ticket read waits

A separate diagnostic repeated the 16-cap, 512-writer workload for three
minutes, sampling ticket context five times per second. It joined client
send/receive timestamps to the daemon's envelope, query, projection and
socket timestamps using the request ID and a shared Linux monotonic clock.
It completed 895 of 900 scheduled reads, and five sampling opportunities
were missed. Of the reads, 886 used the last published revision directly
and nine took the ordinary queue. The traced run sustained 3,339 writes/s.
Its read median/p95/p99 was 1.12/9.32/88.79 ms. Instrumentation, sample
frequency and host conditions differ from the uninstrumented 4.18 ms p95 run.

The actual in-memory query, including result sizing, took 260 µs at median
and 1.71 ms at p95. On the 18 reads around the round-trip p95 (94th–96th
percentiles) every read used the direct path. They averaged 9.48 ms, with
2.53 ms from client send to validated envelope, 0.03 ms from envelope to
query, 3.76 ms in the query, 0.48 ms in projection/validation and 2.67 ms
from projection to client receipt, including wire encoding. The slowest 5%
showed a different pattern: an average of 67.91 of 79.73 ms elapsed between
the envelope and query start. In this build, group preparation ran on the service domain,
and a read missing the concurrent-publication path can queue behind writes.
These clocks measure elapsed time, including scheduling, rather than pure
CPU cycles. A high p95 round trip cannot be inverted into a read/s limit.

Keep the 64-member grouping default for general use. For sustained streams
of small writes where throughput has priority, 256 is a reasonable starting
point on comparable hardware. Measure the reader tail before raising it.
### Historical persistence-domain preparation experiment

The workspace-search candidate uses dispatcher preparation and grouped durable
commit on the persistence domain. The experiment described here moved both
preparation and commit to the persistence domain.
The dispatcher hands it an immutable starting revision and consecutive requests
in queue order. Each member is validated against the candidate revision from
the preceding member. A duplicate, refusal or a request exceeding the remaining
byte budget ends the prefix. After the sync, the dispatcher publishes that
prefix, answers its callers, then handles the boundary request and queued suffix
in order. A reader racing preparation can use the last durable revision. A
reader following an acknowledgement observes that revision or a later one.
Quiet singleton writes continue through the existing path.

A controlled socket test stopped the persistence domain at its wall-clock read
before it prepared the first grouped member. A concurrent planning read returned
revision 2 and saw only the prior committed comment. Releasing the worker
produced two distinct generated IDs at revisions 3 and 4 in one sync. Repeating
the first mutation returned the exact same receipt. Other fixtures verified
cross-workspace barriers, replayed suffixes after conflicts and byte-budget
cuts, and uncertain-write recovery.

### Reader responsiveness with preparation on the writer

The following tests compare the preceding journal build (`0967d11f`) with
worker preparation (`4a497892`). They used the same Linux VM, three-CPU
quota, 4 GiB memory limit and 180-second measurement windows, one workload
at a time. The host also ran other builds. This limits precision on absolute
capacity and on small differences between runs.

| 512 continuous writers | Durable writes/s | Write p95 | Ticket context p95 / p99 | Change feed p95 / p99 |
| --- | ---: | ---: | ---: | ---: |
| Dispatcher preparation, 64/group | 4,127 | 277 ms | 17.6 / 44.4 ms | 16.2 / 28.6 ms |
| Worker preparation, 64/group | 7,780 | 100 ms | 7.1 / 9.1 ms | 7.2 / 9.8 ms |
| Dispatcher preparation, 256/group | 8,831 | 84 ms | 44.1 / 61.7 ms | 43.4 / 59.1 ms |
| Worker preparation, 256/group | 8,628 | 79 ms | 22.1 / 28.1 ms | 22.1 / 28.0 ms |

Every scheduled observer read completed, no writes were refused, and all
durable revisions matched the journal. Both pairs improved reader tails.
At 256/group the new build traded 2.3% write throughput in this comparison.
The 64/group baseline had previously measured 6,802/s, so the larger gain
in its row is sensitive to host conditions. Keep 64 as the default cap when
grouping is enabled.

### Sustained mixed traffic

For this comparison, each daemon started with a fresh workspace containing
1,000 tickets and 2,000 comments. Every five scheduled requests included two
ticket context reads, one ticket list, one workspace search and one durable
comment. At 1,000 requests/s that mix schedules 200 durable writes/s. It
measures planning traffic only. The driver checked every reply and verified
that the successful writes produced contiguous workspace revisions.

The driver schedules arrivals for 180 seconds even when earlier requests
are slow. Once 512 requests are outstanding it counts a scheduled arrival
as skipped. A skip reduces achieved throughput without sending that request
to the daemon. The overall p95 and p99 run from scheduled arrival to reply
and include any time the load generator fell behind. Per-method RPC timings
start when the client begins the request.

At 500/s, the first old/new trials skipped 0 and 392 of 90,000 arrivals,
respectively. In the reverse-order repeat, each build completed all 90,000.
The old build recorded 5.07 ms p95 and 24.40 ms p99. The new build recorded
4.98 ms p95 and 10.31 ms p99.

In the first two trials per build at 1,000/s, the old build completed all
180,000 arrivals both times (p95 of 4.33 and 19.21 ms). The new build
completed all arrivals once (18.86 ms p95) and skipped 5,793 the other
time (588.36 ms p95). To check whether this problem was specific to the
change, four more trials used the same executables in old/new/new/old order.
The container ran one benchmark at a time and shared the physical host
with unrelated processes.

| Trial, in execution order | Completed requests/s including drain | Skipped arrivals | Overall p95 | Overall p99 | Workspace search RPC p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1. Dispatcher preparation | 980.98 | 3,424 | 220 ms | 825 ms | 216 ms |
| 2. Worker preparation | 946.19 | 9,684 | 760 ms | 2,926 ms | 2,926 ms |
| 3. Worker preparation | 873.07 | 21,872 | 794 ms | 3,819 ms | 3,818 ms |
| 4. Dispatcher preparation | 976.05 | 4,308 | 86 ms | 1,054 ms | 73 ms |

All issued requests succeeded. The old build served 97.85% of its scheduled
arrivals and the new build served 91.23%. The old build also reproduced the
backlog, but recovered to a second-half p95 of 5–6 ms in both trials. The
new build's second-half p95 reached 1.81 and 2.40 seconds. Across all four
trials the client's dispatch lag p95 was at most 2.52 ms. Workspace search
showed the widest latency difference after the client started the request.
These RPC timings include queueing. They do not isolate matching time.

The VM recorded less than 6 ms of cgroup CPU throttling in the entire
four-trial comparison. Sampled host CPU use outside the VM averaged 3.2 and
3.6 cores during the old trials and 3.9 and 4.9 during the new ones. All
four showed significant I/O pressure. The comparison reproduced a mixed-load
regression on this setup, while leaving its cause open. Retain dispatcher
preparation as the preferred candidate pending a controlled queue-time
profile of workspace search and grouped writes on a quiet Linux host.

### Where mixed-load searches wait

Diagnostic copies of each build recorded monotonic timings for search admission,
state capture, worker scheduling, query execution, and return to the dispatcher.
The storage probe timed journal writes and the wait for file sync, including
resumption of the Eio fiber. OCaml runtime events recorded minor collections,
major slices and stop-the-world handlers. These runs used the same three-minute
1,000/s planning mix. All timings in this section include the probes.

With the normal three-CPU quota, each build completed all 180,000 arrivals.
Old/new overall p95 was 4.62/4.43 ms. Search-slot wait p95 was 4/1 µs.
Journal sync p95 was 1.10/1.06 ms. Just 385/112 of 36,000 writes entered group
preparation. The dispatcher waits for each durable publication before starting
another planning group on either build. Moving preparation changes which
domain is free to serve reads during that work. Two planning groups cannot
overlap each other's sync in this fixture.

The broad search does more work as timed comments accumulate. For example,
on the new build mean worker execution rose from 0.58 ms in the first
30 seconds to 2.08 ms in the last 30 seconds. The fixture's new comments
all say “Progress update”. A check of the actual signature filter over its
1,000 distinct queries found that an average of 164.5 of the 1,000 ticket
comment groups pass the group filter. The search then visits entries in
each qualifying group to test them individually. None of the new comments
matched the individual signature for these queries.

To reproduce contention, the next pair pinned only the daemon to one virtual
CPU. The client and runtime-event reader used other CPUs within the same
container quota. This is a sensitivity test, distinct from the earlier
shared-host runs.

| 1,000 arrivals/s, three minutes | Completed/s | Search slot wait p95 | Search worker wall time p95 | Group preparation per member p95 | Journal sync wait p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Old, normal affinity | 999.99 | 0.004 ms | 3.67 ms | 0.30 ms | 1.10 ms |
| New, normal affinity | 1,000.00 | 0.001 ms | 3.51 ms | 0.25 ms | 1.06 ms |
| Old, one daemon CPU | 926.89 | 630 ms | 6.80 ms | 0.16 ms | 3.96 ms |
| New, one daemon CPU | 903.12 | 402 ms | 8.84 ms | 0.16 ms | 4.92 ms |

At 200 searches/s the single search slot has a 5 ms service-time budget on
average. In the final 30 seconds its measured occupancy averaged at least
5.88 ms old and 6.42 ms new (acquire to dispatcher resumption, before
release). For the slowest 5% of searches on each build, slot wait accounted
for 99.4% and 98.8% of measured time from entry into the search handler to
dispatcher resumption. This excludes connection, ingress and response
delivery. Per-request order differs between builds, so the slot-wait p95
alone does not predict overall throughput.

Minor collections on the dispatcher spanned 13.23 s old and 13.31 s new
across the three-minute contention trials. Those wall times include waiting
for other domains. No runtime events were lost in those trials. GC and
runtime scheduling consume some headroom, but the measurements do not show
a long GC pause specific to worker preparation. This experiment identifies
where latency accumulates. It does not identify the exact cause of the
old/new difference in the earlier uninstrumented trials.

A control repeated the new one-CPU run with only the search request scoped
to tickets, keeping comment writes and all other requests in the mix.
Completed throughput rose from 903.12 to 997.03/s. Search-slot wait p95
fell from 402 to 1.89 ms. Mean query execution in the last 30 seconds
fell from 4.01 to 0.49 ms. The control still skipped 534 arrivals and its
overall p95 was 185 ms. For broad searches, the next optimization target
is avoiding visits to nonmatching comment entries as the workspace grows.

## Recovery and isolation

The macOS and Linux builds passed the format, test and install targets. On Linux,
a real-daemon fixture parked the writer at disk barriers, queued 50 ordered
comments, and verified exactly one successful sync, individual revisions and
exact retries. Eligible reads during the pending publication saw the previous
revision. More than 64 queued writes continued in order across groups. Other
tests exercised mixed resource/comment groups, pinned exports during publication,
external blob adoption, payload verification and the format boundary.
A real-socket test queued 160 writes from three actors behind a paused sync.
All 160 went into the next frame under a higher configured limit, and exact
retries survived a restart with grouping disabled. Independent limits split
groups by encoded transaction bytes and by combined transaction and inline
object bytes. An independent Linux check queued the full 1,024 writes in one workspace
behind a paused write in another. One physical frame contained all 1,024
members. Every returned revision matched its journal record, and retries of
the first, middle and last identities matched after restart at defaults.
A planning frame with more than 32 MiB of inline data reopened
under defaults. History retained its separate frame ceilings.

The Linux POSIX fault matrix exercised errors and forced process exits before
and after write and sync. Complete frames recovered all their receipts. Torn
tails recovered the preceding revision. Reusing the same mutation ID produced
one durable effect. Separate recovery checks covered activation, corruption,
external blob adoption and history rotation. These tests inject process and
syscall faults. Physical power loss was outside the qualification.

## Reproduce

Use separate executables and fresh workspaces. The steady-rate driver enables
grouped planning writes, reports offered and completed rates separately, and
counts opportunities skipped at the configured client concurrency ceiling.

```sh
cc -O2 -Wall -shared -fPIC bench/planning_sync_trace.c -ldl -o /tmp/wg-planning-sync.so
python3 bench/planning_sync.py "$DAEMON" /tmp/wg-planning-sync.so
python3 bench/steady_rate.py "$DAEMON" writes 50 180 --max-in-flight 512
python3 bench/steady_rate.py "$DAEMON" 80-20 500 180 --max-in-flight 512
python3 bench/steady_rate.py "$DAEMON" 80-20 1000 180 --max-in-flight 512
python3 bench/buffered_history.py "$DAEMON" 100 180 --sessions 500 \
  --read-rate 395 --write-rate 5 --sample-every 64 --max-in-flight 512 \
  --group-planning-writes --drain-timeout 180
```

For the saturation sweep, give the driver a new output directory. It removes
its workspace data after verification and retains the summaries and daemon
logs. The optional Linux syscall trace selects the POSIX Eio backend and
adds instrumentation, so compare those diagnostic runs separately.

```sh
python3 bench/planning_group_capacity.py --exe "$DAEMON" --root "$NEW_DIR" \
  --group-limits 16,64,256,1024 --clients 512 --seconds 180 --epoch-writes 40000
```
