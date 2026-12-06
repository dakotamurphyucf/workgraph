# Transcript ingestion alongside planning traffic

This qualification measures three distinct outcomes. How fast can a harness submit
an event? When can a reader see it? Does planning work stay responsive while the
journal catches up? The receipt for a buffered append describes admission to
memory. Only a committed receipt supplies event references. Planning writes still
require durable acknowledgement. The [integration guide](../history-integration.md)
describes how to choose between the two append modes.

## Mixed traffic on Linux

The local client and daemon shared a Debian ARM64 VM with a three-CPU quota,
4 GiB of memory and overlay storage. Each trial created 1,000 tickets, 2,000
comments and 64 initially empty sessions. Each append RPC supplied a unique
2 KiB event and the same bytes as searchable text. Reads were 50% ticket
context, 25% ticket list and 25% planning search. Each planning write added a
durable comment. The driver opened a fresh Unix socket per RPC, scheduled
arrivals evenly and limited outstanding calls to 128. One independent
reader sampled every 32nd append, rotating across sessions. Its observed
visibility delay includes polling and any time the reader waited for service.

| Offered per second (reads / appends / planning writes) | Append mode | Seconds | Successful / offered | Successful RPC/s including drain | Ticket context p95 | Planning search p95 | Append reply p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 400 / 100 / 0 | Durable | 30 | 12,057 / 15,000 | 379 | 4.14 ms | 4.15 ms | 2,587 ms |
| 400 / 100 / 0 | Buffered | 30 | 15,000 / 15,000 | 500 | 3.19 ms | 3.56 ms | 8.13 ms |
| 400 / 200 / 0 | Buffered | 45 | 21,698 / 27,000 | 482 | 698 ms | 5.99 ms | 835 ms |
| 0 / 400 / 0 | Buffered | 20 | 5,054 / 8,000 | 229 | — | — | 2,026 ms |
| 400 / 1,200 / 50 | Buffered | 15 | 5,261 / 24,750 | 344 | 1,007 ms | 7.07 ms | 1,015 ms |

The buffered 500 RPC/s run included 3,000 appends. For 94 sampled appends
across all 64 sessions, acceptance to first observed visibility was 28 ms at
p95. The client drained within 2 ms of the arrival window ending. Every
accepted event was visible before restart and every payload and sequence
was verified after restart. The 600 RPC/s run observed visibility delay of
18.7 s at p95. A late reader observation cannot identify when the underlying
disk sync completed.

At overload most missing arrivals were skipped by the load generator as
its 128 outstanding slots filled. The 400-appends/s trial also received 69
explicit capacity refusals. The highest-offer trial acknowledged and replayed
3,797 buffered events plus 161 durable planning comments. These results
demonstrate bounded admission and pressure on shared storage and dispatch.
They do not establish an all-load throughput floor. Strict-append performance
varied widely on the same VM. In earlier controls it also completed all
15,000 calls at 500/s. [Joined read traces](read-timing.md)

To reproduce the 500 RPC/s buffered trial, build the daemon, then run the
following with Python 3.11 or later. Add `--durability durable` to compare
the synchronous acknowledgement. Each run uses a new temporary workspace.

```sh
./dev build bin/main.exe
python3 bench/buffered_history.py _build/default/bin/main.exe 100 30 \
  --read-rate 400 --sessions 64 --sample-every 32 --group-planning-writes
```

## Workspace query execution

On macOS ARM64, `bench/query_bench.exe 2` compared the previous executable
and candidate in control, candidate, candidate, control order. Each trial
measured 100 queries per shape on the same synthetic data in memory. The
complete response hashes matched. Times below are ranges of trial medians.
They include query construction and typed result sizing, and exclude socket
and client scheduling time.

| Query | Before | Candidate |
| --- | ---: | ---: |
| Ticket context | 311–318 µs | 269–283 µs |
| Workspace search, dense term | 1,222–1,329 µs | 425–458 µs |
| Workspace search, absent phrase | 505–518 µs | 137–138 µs |
| Workspace search, single byte | 809–817 µs | 634–657 µs |

## Transcript search cost

A separate macOS ARM64 real-daemon trial stored 16,384 events with 32 MiB
of searchable text. Half belonged to one large session. A first exhaustive
global search took 5.73 s, including building the derived index from disk.
On that fixed head the following are median client round trips across ten
calls. A fresh absent literal was used for each novel-miss query. The
specific-hit queries each matched one numbered event. Dense-hit queries
requested five results for the common word `observation`.

| Query on warm index | All 65 sessions | One 8,192-event session |
| --- | ---: | ---: |
| Novel missing literal | 5.49 ms | 3.32 ms |
| Repeated missing literal | 1.52 ms | 1.65 ms |
| Specific event text | 6.10 ms | 3.71 ms |
| First five dense hits | 1.88 ms | 2.23 ms |

These measurements distinguish actual query variety from acceleration of a
repeated miss. A changing head also incurs incremental indexing work. In an
earlier Linux candidate trial with 400 planning reads/s and 100 strict
appends/s, one extra transcript search per second took 2.92 s at p95 in an
actively growing session. A global run completed only eight transcript
queries in thirty seconds, with a 12.96 s p95. The VM simultaneously showed
multi-second append tails. These were end-to-end timings. Neither the
matcher's CPU time nor the journal's sync time was isolated in those trials.

Two additional 30-second Linux trials enabled both buffered appends and
`history.search` with `freshness: "published"`. They used that same populated
fixture and offered 400 planning reads, 100 appends and one exhaustive
transcript search per second. The daemon reported the captured head, and the
driver verified every acknowledged event and its payload after restart.

| Transcript search scope | Transcript queries completed / offered | Transcript p95 | Planning search p95 | Ticket context p95 | Buffered appends accepted / offered |
| --- | ---: | ---: | ---: | ---: | ---: |
| Whole workspace | 29 / 30 | 1,356 ms | 4.97 ms | 6.15 ms | 2,941 / 3,000 |
| Session receiving all new events | 30 / 30 | 626 ms | 9.86 ms | 8.64 ms | 2,282 / 3,000 |

The global run skipped 302 scheduled arrivals at the client. In the single
active-session run the daemon returned 718 explicit append capacity refusals.
The first exhaustive index build took 4.89 s and 25.93 s respectively. Changing
both append and search modes and the wide variation in host timings prevent
attributing the difference from the earlier trials to either change alone.
Consumers can now read a verified preceding head during a write. A cold
index or a growing set of committed searchable files still has a real cost.

## Three-minute trials with 500 active sessions

For sustained-load qualification, offer traffic for at least **180 seconds**.
Report successful completions in each minute, outstanding work at the cutoff,
daemon refusals, and scheduled requests skipped by the load generator. The
generator opens a local socket per RPC. Its default ceiling of 128 outstanding
requests is shared by all workload streams, and a full client skips arrivals
before sending them. Visibility probes use a separate client. A run with
skips measures that client policy and leaves the daemon's maximum unresolved.
Only count an offered rate as fully served when the run has zero skips,
refusals and transport errors and verifies the accepted writes.

The 500 sessions each append a distinct 2 KiB event, including searchable
text, in round-robin order. At 100, 125 and 167 events/s a session emits
one event every 5, 4 and approximately 3 seconds. Real tool calls and tool
results each count as events when appended separately. The workspace starts
with 1,000 tickets and 2,000 comments. Planning search uses a title substring
and requests five results. The busiest mix adds durable ticket comments and
one novel, workspace-wide transcript miss per second. Traffic is staggered.
Each trial restarts the daemon and verifies the bytes and sequence of every
acknowledged event. This exercises minutes of operation with growing history.
Retained journal metadata and commit counts still have cumulative limits.

For each of the following trials the total offered rate was 500/s.
At 100 appends/s the other 400/s were planning reads. At 125 appends/s
the other 375/s were planning reads. At 167 appends/s the mix included
325 planning reads/s, seven durable comments/s and one transcript search/s.
Previous and detached refer to buffered writes on the shared persistence
worker and on the dedicated history writer, respectively. Rows use 128
shared client slots and complete search coverage unless labeled otherwise.
Timing starts when the client begins working on the RPC and ends on reply,
excluding pre-start scheduling. Percentiles include successful replies only.
All reported refusals were explicit buffered append capacity refusals.

| Trial | Completed/s inside window | Skipped by client | Refused by daemon | Workspace search mean (ms) | Ticket context p99 (ms) | Append p95 (ms) | Verified events |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Previous, 100 appends/s | 497.4 | 470 | 0 | 1.76 | 899 | 703 | 17,902 |
| Detached, 100 appends/s | 480.2 | 324 | 3,236 | 7.05 | 224 | 18 | 14,701 |
| Previous, 125 appends/s | 472.4 | 4,973 | 0 | 1.67 | 975 | 854 | 21,279 |
| Detached, 125 appends/s | 472.9 | 1,645 | 3,226 | 8.17 | 458 | 31 | 18,879 |
| Previous, 167 appends/s | 438.5 | 11,066 | 0 | 2.41 | 989 | 907 | 26,366 |
| Detached, 167 appends/s | 463.9 | 1,776 | 4,714 | 2.87 | 584 | 17 | 24,779 |
| Detached, 512 client slots | 447.3 | 1,885 | 7,606 | 3.37 | 2211 | 22 | 21,883 |
| Detached, 64 planning + 64 history slots | 445.0 | 3,810 | 6,080 | 6.99 | 744 | 448 | 22,298 |
| Detached, partial search allowed | 446.0 | 4,311 | 5,410 | 6.78 | 749 | 439 | 23,314 |

Individual trials on this host varied. The 128-slot / 167-appends/s trial
completed 479, 463 and 450 operations/s in successive minutes after rounding.
The higher shared ceiling did not improve goodput in this pair. The same daemon
with separate 64-slot client pools still refused appends. The new writer often
shortened successful append latency, while the successful planning-search mean
regressed on the matched 100- and 125-appends/s trials. Indexed mode answered
167 of 168 successful transcript queries with explicitly partial coverage.
Only one of those replies established that the term was absent.

To repeat the mixed trial with exact global transcript search, use the same
binary, duration, sessions, and arrival rates for each client policy.

```sh
python3 bench/buffered_history.py "$WG" 167 180 --sessions 500 --read-rate 325 \
  --write-rate 7 --history-search-rate 1 --group-planning-writes --max-in-flight 128
```

Use `--max-in-flight 512` for a larger shared client pool, or add
`--planning-slots 64` to the 128-slot run to reserve 64 slots each for
planning and history. Both ceilings apply solely to the driver. A distinct
daemon guard counts up to 128 buffered append requests per workspace across
queued and flushing groups. Reaching that guard returns `Blocked` to an
issued append. Count that reply separately from an arrival skipped at the client.

### Transcript text beyond the memory cache

A separate macOS ARM64 check created 256 distinct 257 KiB searchable
documents (64.25 MiB total), restarted the daemon, and exercised the exact
disk-backed path. Every document exceeded the 32 KiB text caching cutoff.
The first absent query took 1.20 s, a different absent query took 1.20 s,
and repeating that exact miss took 1.08 ms. A unique hit in the final
document, crossing its 256 KiB read boundary, took 1.20 s and returned
the correct byte offset. These are individual round trips. Restarting the
daemon clears its index and leaves the operating system's file cache intact.
The experiment tests overflow from the application cache, rather than a
machine running out of physical RAM.

Large searchable texts are scanned in bounded chunks and checked against the
stored digest. The daemon retains enough overlap to match across chunk
boundaries. A small text or filter cache and remembered query prefixes speed
up other workloads. A new global miss can still require reading every
eligible large blob. Session and event-kind filters reduce that work. An event
with no supplied searchable text contributes to the unsearchable count.

### Why the physical commit matters

In the loose-file baseline, five single-event append requests with unique
inline payloads in one buffered group create five content files, five journal files and one replacement
HEAD. Each new file is synced. Each of the three installation steps also
syncs its directory before and after renaming. That is **17 sync calls** when
the directories already exist. The shared HEAD makes all five events visible
together, but file creation and persistence still scale with group size.
An existing, pre-synced append-only log could store the payloads, metadata and
retry receipts for the five events in one framed write group and sync that
file once. Segment creation and rotation need their own directory durability
steps. The per-workspace 128-member limit bounds outstanding volatile work,
including tiny requests whose buffers would fit under the byte guard. At 167
appends/s it holds about 0.77 seconds of input during a complete writer stall.
That count is a policy choice, independent of the disk's service rate.

The scratch storage comparison used the same 320 distinct 2 KiB payloads
and logical journal records for every layout. On macOS ARM64, with groups
of five already formed, the median time across three trials to persist the
320 events was 143.5 ms with the current files, 89.4 ms packing journal
entries alone, 31.3 ms packing both journal entries and payloads before an
atomic HEAD update, and 8.3 ms appending complete groups to a pre-created
log. Each group in the last layout cost one file sync. The prototype
replayed the journal chain and checked exact retry receipts and payloads,
repaired a short terminal frame and rejected a checksum mismatch in a
complete frame. Materializing its logical files allowed the daemon to
verify 321 original receipts and payloads, including a later strict append.

On the Linux ARM64 VM, the same 320-event storage test with preformed groups
of five took **666.3 ms** using the current layout and **55.3 ms** with the
append-only log (12.0×). Packing metadata alone took 463.2 ms; packing
metadata and payloads followed by HEAD publication took 176.8 ms. With only
one event per group the current layout took 1,271.9 ms and the log took
227.4 ms (5.6×). Linux also passed the torn-suffix, corrupt-frame and
321-receipt checks. These medians exclude the cost of waiting for a group
to fill.

In a separate 180-second paced macOS trial, a single writer with a 5 ms
batching window persisted all 30,060 synthetic events from 500 sessions at
167/s. There were 18,822 syncs, averaging 1.60 events per sync. The highest
unpersisted count was 11 events. Queue wait was 6.50 ms at p95 and admission
to durable storage was 7.05 ms at p95 and 10.36 ms at p99. The group write
and sync took 0.59 ms at p95. The limited number of events per sync reflects
the actual spacing of arrivals and timer wakes. As a storage-only test this
excludes API validation, socket handling and concurrent planning work.

The prototype identified integration requirements around activation, rotation, offset lookup for
content and pinned heads, verified durable handling of pre-existing referenced
blobs, export, restore, migration and crash tests through the full daemon.
An earlier daemon must reject a workspace containing committed log data it
cannot understand. These timings qualify an experiment with local storage.

At the same offered rate a 1 ms dwell on macOS also recovered all 30,060
events. Queue wait fell to 1.78 ms at p95. Admission-to-durable fell to
2.40 ms at p95 and 4.79 ms at p99. The writer used 29,877 syncs instead
of 18,822. Almost every group contained one event with the shorter window.
A busy writer can drain queued records together without making a solitary
arrival wait for a target group size.

A separate native timing probe found a second limit in short stalled runs.
The slowest five percent of workspace searches averaged about 305 ms before
the server read their request frame and 1.6 ms executing the search. Ticket
context also waited in the dispatcher queue. A guarded direct ticket-read
experiment reduced that wait, with slower durable comment p95s in both
comparisons. The shared pre-handler delay remains unattributed. Across 120
sampled seconds of the 512-client-slot Linux trial, cgroup counters recorded
0.83 CPU cores of average usage and zero quota-throttled periods.

### Server queue sensitivity

Changing only the pending-member guard in a disposable Linux build from 128
to 1,024, with 512 shared client slots and the same exact-search 167-appends/s
mix, increased completions from 447.3 to 468.8/s and reduced explicit append
refusals from 7,606 to 3,402. Verified events increased from 21,883 to 25,956.
However, the sampled acceptance-to-observed p95 grew from 2.28 s to 10.58 s,
and append RPC p95 grew from 22 ms to 657 ms. The independently observed
acknowledged-minus-durable gaps near the ends of the three minutes were
1,024, 1,011 and 4 events. Actual shared-device service times vary. Neither
configuration served every request at the offered rate. The experiment
keeps the source default at 128 and targets storage drain rate first.

### Other search and persistence options examined

In a scratch search experiment on the same 64.25 MiB overflow fixture, an
8 MiB index of folded five-byte sequences plus 64 KiB of page hashes could
rule out most documents for long terms. A 24-byte novel miss needed no blob
reads and took 0.67 ms. A 16-byte miss needed one blob read and took 5.34 ms.
Two eight-byte misses still needed 38 and 50 blob reads. Removing or corrupting
the derived index caused a verified full scan, which returned the same
cross-boundary hit. This index is experimental. It needs construction cost,
trusted manifests, incremental publication, cold-device and capture-lifetime
qualification on real corpora before adoption.

A format-preserving experiment issued up to four immutable-file writes and
syncs concurrently before the existing serial directory and HEAD steps. On
macOS, group p95 fell from 70.2 to 31.9 ms for 64 new payloads and 64 journal
entries per group; using eight workers produced 61.4 ms. This overlaps disk
calls during bursts but retains all the original sync calls and files.
On Linux ARM64, the matched group p95 was 312.9 ms at width 1, 73.2 ms at width 4, 46.3 ms at width 8. Each setting ran 48 groups.

The Linux paced log trial also persisted and replayed all 30,060 events at
167/s for 180 seconds across 500 sessions with a 5 ms dwell. Exactly 16,489
file syncs were issued. The three one-minute completion counts were 10,019,
10,020 and 10,021 events. The maximum unpersisted backlog was 15 events.
Admission to durable storage took 7.15 ms at p50, 10.85 ms at p95 and
14.50 ms at p99. The group write and sync alone took 4.16 ms at p95.

## Integrated segment journal and planning sync counts

We measured the previous loose-file daemon and the segment daemon via identical
public RPCs on Linux ARM64. A libc tracer counted successful file **and**
directory `fsync` calls on the POSIX Eio backend. We created the workspace,
ticket and session before counting. Each row is a single successful request.
Each resource contained new bytes. History used a 2 KiB inline payload also
supplied as searchable text, with durable acknowledgement.

| Write | Previous syncs | Candidate syncs |
| --- | ---: | ---: |
| Ticket edit | 6 | 4 |
| Comment | 6 | 4 |
| Fact | 6 | 4 |
| New text resource | 9 | 6 |
| Five new resources via one planning transaction | 21 | 10 |
| Inline session append after journal activation | 7 | 1 |

In the format-7 comparison above, the four syncs for a ticket edit had distinct jobs. The transaction-file sync
persists the change and retry receipt. The transactions-directory sync persists
the filename that recovery uses to find them. The HEAD-file sync persists the
new committed revision and transaction digest. The workspace-directory sync
persists the rename that makes this HEAD authoritative. Crashing before HEAD
publication can leave an unreferenced transaction. Recovery applies only the
chain named by HEAD, so that transaction cannot accidentally change the ticket.
A single directory sync after installing multiple names covers the whole group.
A failed HEAD publication still fences further writes until recovery. Planning
continues to sync each new transaction and distinct resource file. Concurrent
eligible planning mutations can also share a HEAD with the existing opt-in
`--group-planning-writes` setting, which adds no deliberate batch delay.

The transaction and temporary HEAD contents could be prepared and synced
concurrently. The HEAD rename must still wait for the transaction name and data
to be durable. An alternative for future measurement is an authoritative
append-only planning journal. A complete frame would carry revision order,
the changes and the exact retry receipts. One sync could commit the whole
frame before publishing any member or replying. A resource with new bytes
would need those bytes in the frame or already durable in separate blob storage.
The subsequent [planning journal qualification](planning-journal.md) tests that design against this format-7 baseline.

For history, one frame contains all new inline bytes and the logical batches.
The ordinary append syncs that file once. Activating a new journal or adopting an
external loose blob requires additional syncs. The measured build opted into buffered acceptance. In the current daemon, buffered
acceptance is the default and precedes persistence. Set `--history-durability durable`
to wait for persistence. Planning acknowledgements always follow persistence.

### Durability and recovery

The first segment is created and authorized before accepting a durable write to
it. When the active segment reaches 256 MiB, the next group starts a new one.
The marker records the exact length and logical head of each sealed segment.
Recovery checks every frame and object digest during replay. It reuses verified
in-frame bytes to validate searchable UTF-8. An older opaque object first used as
searchable text later is checked separately. These checks keep pinned reads and
portable exports valid across rotation.

The Linux POSIX matrix interrupts writes, file syncs, renames and final directory
syncs on the planning blob, transaction and HEAD paths. There are 12 boundaries,
each tested before and after the syscall with both an error and a process exit.
Exact retries must recover the right receipt and revision. The separate recovery
probe exercises adoption of orphaned files, promotion of a history-only blob to
a planning resource, partial and corrupt frames, and interruption during segment
rotation. All 48 planning boundary cases and 18 separate recovery cases passed
on Linux ARM64. These tests use a live kernel and do not simulate device power loss.

### Three-minute integrated workload

The client and daemon shared a three-CPU Linux ARM64 VM with 4 GiB RAM and
overlay storage. Every trial started from a new workspace with 1,000 tickets
and 2,000 comments. Both binaries used grouped planning writes. The transcript trials spread events
across 500 sessions. Each buffered
append supplied a distinct 2 KiB payload, reused as searchable text. The client
used a new local Unix connection per request and never retried. All admitted
events were drained before restart and checked against the original payload.
Payload verification time also includes reads after reopening the daemon.

At 600 offered RPC/s with 475 planning reads, 5 durable comments and 120
buffered appends per second, the client issued all 108,000 requests. Of those,
107,897 succeeded, including all 900 durable comments; the history admission
guard explicitly refused 103 appends. Throughput during the arrival window was
599.4 successful replies/s. Workspace-search p95 was 14.6 ms, ticket-context
p95 was 38.8 ms, and buffered-append p95 was 79.3 ms. Sampled acceptance to
observed visibility was 21.4 ms at the median and 216.4 ms at p95. All 21,497
accepted events were verified after restart. This mix used 512 shared client
slots and did not issue full-transcript search requests.

The planning-only comparison used 400 reads and 100 durable comments/s,
512 client slots and no transcript traffic. Each binary ran twice. The first
pair ran baseline then candidate. The repeat used the reverse order. The
planning path was identical between candidate runs. The shared host also ran
other work during parts of this qualification.

| Trial | Successful RPC/s including drain | Client skips / 90,000 | Ticket context p95 | Workspace search p95 | Durable comment p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Loose-file baseline, first | 485.68 | 2,572 | 10.43 ms | 15.68 ms | 6.50 s |
| Reduced-sync planning, first | 455.63 | 7,846 | 11.47 ms | 18.54 ms | 7.72 s |
| Reduced-sync planning, repeat | 499.99 | 0 | 6.49 ms | 8.10 ms | 0.55 s |
| Loose-file baseline, repeat | 493.16 | 1,231 | 7.81 ms | 10.91 ms | 5.53 s |

In the best candidate trial the daemon returned every one of the 18,000 durable
comment receipts and every read, with 69 ms p95 over all methods. Even in that
trial the slowest 5% of durable comments took at least half a second. The two
pairs changed direction, so the reduction in sync count is reproducible but
the speedup and maximum sustainable planning rate are unresolved.

The history-heavy comparison offered 500 RPC/s across 500 sessions with 128
shared client slots. Each second supplied 325 planning reads, 7 durable
comments, 167 buffered transcript appends and 1 exhaustive workspace-wide
transcript search for a known miss. The search had to cover the published
capture. Client skips happen before sending an RPC. Daemon refusals were
explicit responses to buffered appends at capacity.

| Build and trial | Successful RPC/s in window | Client skips | Daemon refusals | Events verified after restart | Append RPC p95 | Transcript search RPC p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Loose-file baseline, first | 493.31 | 405 | 748 | 29,186 | 2.29 ms | 67.66 ms |
| Segment candidate, first | 492.14 | 1,197 | 216 | 29,461 | 89.36 ms | 638.72 ms |
| Loose-file baseline, repeat | 440.66 | 4,754 | 5,928 | 22,602 | 131.05 ms | 796.93 ms |
| Segment candidate with rotation and replay checks, repeat | 493.06 | 1,162 | 86 | 29,601 | 24.55 ms | 309.89 ms |

The journal admitted and recovered more history events in both comparisons.
The final candidate completed 52.4 more requests/s than its adjacent control,
but the first comparison was essentially flat and had slower latency on the
candidate. Across both baseline trials the same executable varied by 52.7/s.
The smaller number of filesystem syncs is measured directly. These shared-VM
trials cannot isolate how much wall-clock time those saved syncs account for.

The repeat candidate sampled transcript visibility at 102.5 ms p95 versus
1,820.5 ms in the adjacent loose-file run. Ticket context was 11.90 versus
59.64 ms p95 and planning search was 6.46 versus 14.93 ms. Every admitted
request had a known outcome. All accepted history bytes survived the controlled
drain and restart. A crash before drain has the weaker buffered guarantee
described above.

To reproduce, build each daemon separately and pass its executable to the same
commands with Python 3.11 or newer. The throughput driver verifies planning
revision continuity. The transcript driver also verifies the recovered payloads.

```sh
python3 bench/steady_rate.py "$DAEMON" 80-20 500 180 --max-in-flight 512
python3 bench/buffered_history.py "$DAEMON" 167 180 --sessions 500 \
  --read-rate 325 --write-rate 7 --history-search-rate 1 --sample-every 64 \
  --max-in-flight 128 --group-planning-writes --drain-timeout 180
python3 bench/buffered_history.py "$DAEMON" 120 180 --sessions 500 \
  --read-rate 475 --write-rate 5 --sample-every 64 --max-in-flight 512 \
  --group-planning-writes --drain-timeout 180
```

The final candidate also completed every one of 90,000 requests at a 500/s
operating point with 395 planning reads, 5 durable comments and 100 buffered
appends/s (512 client slots, no full-transcript search). In-window throughput
was 499.99/s with zero skips and refusals. Ticket context, planning search,
durable comments and buffered appends had RPC p95 of 7.75, 5.69, 43.88 and
16.25 ms respectively. All 18,000 payloads were verified after restart.

For the held-sync regression test and three-minute trials that separate a
buffered append receipt from planning journal latency, see
[Buffered append admission during planning sync](workspace-retention.md#buffered-append-admission-during-planning-sync-wg-70).
