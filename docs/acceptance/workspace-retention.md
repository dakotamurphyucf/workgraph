# Workspace retention acceptance

The process/socket tests cover configurable workspace capacity, retention at a
configured watermark, manual archival and restart with a queued job. They run a
native daemon against new private roots with no external dependencies.

```sh
./dev build @test/capacity/runtest
```

The capacity scenario lowers quotas below current use, reopens the workspace,
checks the exact receipt for a committed request, and verifies that both daemon
history acknowledgement policies reject new growth beyond the limits. It
exports and restores the workspace with the reduced profile, raises the limits
and appends at the next history position.

The manual retention scenario checks the free-space reserve and the candidate
preview, including pinned sessions, pinned tickets and the protection given to a
ticket linked to an active session. It kills the daemon after a durable queue
receipt and checks the same job and retry identity after restart. It verifies a
historical payload at an earlier capture, default and cold-inclusive History
search, and a shared payload that remains available in hot storage. It then
verifies a complete portable export and restores it with the external archive
directory unavailable. Restored history occupies hot capacity, preserving the
old head, event references and exact append receipt.

The automatic scenario configures a five-commit capacity and a 60% high
watermark. A create, append and close consume three history commits. The daemon
archives the eligible session and reports zero hot commits. The lifetime count
stays at three and increases to four on the next create.

The storage tests in `@test/history/runtest` also exercise tampering between copy
and publication, eligibility changes before publication, restart with a published
catalog and unreclaimed source segment, offline archive access and hot payload
rehydration. The publication recovery fixture recreates the source segment left
by an interruption after catalog sync and then restarts from that recorded state.

## Mixed traffic on macOS

One 180-second trial ran the native daemon and load driver on macOS 14.5
(23F79), Apple M1 Max. The development executable had SHA-256
`54db19a57d6ef9a56ff286e35863194776c077007d627046fe83bfaedf7c0c20`.
The load driver used the [buffered History workload](buffered-transcripts.md)
with 500 active sessions, 1,000 tickets and two seed comments per ticket. It
offered 125 buffered 2 KiB appends, 375 planning reads and 25 grouped durable
comments per second. At most 256 calls were in flight, split evenly between
History and planning. Retention had a distinct fixture of 16 closed sessions
with 16 distinct 64 KiB payloads each on the same local filesystem.

The manual job queued at 15.00 seconds and reported completion at 23.73 seconds
while both streams were active. It archived all 16 eligible sessions and 48
commits, covering 159,352 encoded batch bytes, and reported 16,786,688 bytes
reclaimed from hot storage with no cleanup error. The driver fetched and verified
an exact 64 KiB cold payload. This job exercised History archival alongside
planning traffic. The socket test exercises ticket archival.

| Scheduled call | Offered | Successful | p95 from scheduled arrival |
| --- | ---: | ---: | ---: |
| Buffered session append | 22,500 | 20,670 | 710 ms |
| Ticket context | 33,750 | 32,512 | 444 ms |
| Ticket list | 16,875 | 16,287 | 453 ms |
| Planning search | 16,875 | 16,262 | 187 ms |
| Durable comment | 4,500 | 4,334 | 960 ms |

The first minute, which included archival, completed all 31,500 scheduled calls.
Across the full window, 90,065 of 94,500 succeeded, about 500 successful calls
per second. The client skipped 2,106 calls when its outstanding slots filled,
received 1,111 connection refusals and received 1,218 `Blocked` append responses.
An independent reader observed accepted events across 324 sampled sessions, at
30 ms median and 2.39 seconds p95 after reply. The last accepted events were
observed by a durable capture 17 ms after the offered window ended. After
restart, the driver verified the positions and all 42,332,160 payload bytes of
the 20,670 accepted live events and confirmed 4,334 planning revisions. There
were no unknown mutation outcomes.

The trial establishes that archival and workload recovery completed together at
this offered load. The full run missed some offered calls, and the latency and
throughput observations apply to this single run with no matched control.

## Archive trigger and control

The 525/s workload used an explicitly enabled policy with a 0-day minimum age,
99% high and 90% low watermarks, a 32-item limit, a 128 MiB copy budget and a
zero-byte free-space reserve. These are fixture settings. The manual request
at second 15 bypassed the watermarks. The same-device destination was a sibling
of the workspace. Each eligible session was already closed. The running sessions
were ineligible.

For a matched comparison, seed the same 500 live sessions, closed sessions and
policy in each private workspace. Change only the manual trigger and its status
and payload verification requests. Run sequentially in control, trigger, trigger,
control order. The extra verification requests are outside the 525/s traffic
count. Each run drains accepted work and verifies it after restart.

```sh
for trial in control trigger trigger control; do
  python3 bench/buffered_history.py "$WG" 125 180 \
    --sessions 500 --read-rate 375 --write-rate 25 --group-planning-writes \
    --max-in-flight 256 --planning-slots 128 --archive-trial "$trial"
done
```

Four consecutive 180-second runs used the same native macOS executable
(`195c719683c753a11d72a26c42c6ab68ec6be5194631095a33aeefe0d1086b9a`).
The Mac was shared with other processes, and its listen backlog setting was 128.
The controls kept retention configured. Neither requested a job. A successful
RPC is counted once. The append p95 below measures the client socket exchange
for successful calls scheduled in that minute. It excludes rejected, skipped
and failed calls and excludes the client's wait to dispatch.

| Run order | Successful RPC/s | Successes / 94,500 | Append p95 by minute (ms) | Client skips | Connection refusals | Blocked appends | Observed durable drain after arrivals ended |
| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: |
| Control 1 | 438.92 | 79,006 | 1273 / 1103 / 1801 | 12,343 | 35 | 3,116 | 490.5 ms |
| Trigger 1 | 483.89 | 87,100 | 558 / 551 / 1354 | 5,531 | 486 | 1,383 | 29.9 ms |
| Trigger 2 | 483.83 | 87,090 | 6 / 7 / 1602 | 5,672 | 0 | 1,738 | 15.7 ms |
| Control 2 | 514.13 | 92,544 | 631 / 6 / 59 | 1,677 | 24 | 255 | 2.2 ms |

The archive requests submitted at 15 seconds completed by 22.59 and 19.07
seconds. Both reported 16,786,688 hot bytes reclaimed. In the second trigger
run, every offered call completed during the first two minutes, with append RPC
p95 of 5.7 and 6.9 ms. Its third-minute append p95 reached 1.60 s. Conversely,
the first control had an append p95 of 839 ms for requests due in second 39,
before the first buffer-full rejection among requests due in second 40.
Both controls experienced slow successful appends. Both trigger runs completed
all 5,250 calls due in seconds 25–35. This separates an immediate recovery of
the offered rate from the distinct late-window stalls. It does not identify
the cause of each stall or establish a precise archive overhead on this host.

All recorded append rejections in these four runs named the buffered history
admission limit. A rejected or skipped request was never automatically replayed
by the benchmark. The drain times refer only to accepted events. In all four
runs every accepted event was verified after restart.

The earlier [1,000 requests/s planning benchmark](planning-journal.md#sustained-mixed-traffic)
issued four planning reads per durable comment, with 512 outstanding client
slots and no transcript appends. This 525/s benchmark includes 125 buffered
appends per second and reserves 128 slots for each traffic class. The two
benchmarks cannot measure a before-and-after archive regression.

### Where the archive spent its time

A separate instrumented 180-second trigger run measured these wall times
inside the daemon. Instrumented runs are excluded from the throughput table.

| Phase | Elapsed |
| --- | ---: |
| Manual request to scheduler reservation | 3.940 s |
| Reservation to dispatch of the copy | 7.2 ms |
| Copy dispatch to return, including scheduling | 3.755 s |
| Return to start of finalization, including reader drain and dispatch | 27.2 ms |
| Finalization through release | 18.7 ms |

A separate fault-injection test paused the copy and completed a ticket creation
and an exact history read in the same workspace while it remained paused.
It then held an existing history reader before publication and observed a
retryable conflict for a new history search. Finally it paused the catalog
sync for 400 ms. Ticket creations in the affected workspace and a second
workspace, and a ticket context read in the affected workspace, remained
outstanding during that pause and succeeded after release. The 400 ms pause
was imposed by the test. It measures which requests can be held up, not a
typical filesystem latency.

### Why a full buffer can follow a slow flush

A separately instrumented control timestamped dispatch of each flush, entry
and return on the persistence worker, dispatcher pickup and publication.
For example, flush 245 took 1,120.1 ms. Its decomposition was 1.9 ms to
start on the writer, 21.7 ms in persistence, 1,096.2 ms from writer return
to dispatcher pickup, and 0.4 ms to finish. The same control recorded 956.4 ms
between writer return and pickup on the preceding flush. Both ran without an
archive job.

In the measured build, the worker handed its result back through the daemon request stream. Until
publication, the group still occupies its buffered capacity and the flush loop
waits to start the next group. A long completion handoff can therefore hold
capacity even when disk work has finished. This timing includes worker-to-event-loop
scheduling and time in the request stream; it does not separate those two
intervals. Diagnostic timings illustrate individual stalls and are excluded
from the capacity comparison above.

### Separating append admission from flush publication

These 180-second runs supplied 125 buffered appends/s across 500 sessions,
375 planning reads/s and 25 durable comments/s. The archive control fixture
registered its policy and verified that no archive job ran. The probe followed
each append's mutation ID from enqueue through the dispatcher's validation,
storage-worker pickup, in-memory staging and return. It timed flushes separately.
A pending acknowledgement does not wait for that append's own disk sync.

| Linux ARM64 VM, unchanged daemon | Successful appends | Append RPC p95 | Dispatch queue p95 | In-memory staging p95 |
| --- | ---: | ---: | ---: | ---: |
| Ordinary filesystem | 22,500 / 22,500 | 3.78 ms | 2.32 ms | 0.20 ms |
| Intermittently delayed planning sync | 20,757 / 22,500 | 345.40 ms | 344.24 ms | 0.28 ms |

The Linux experiment interposed an 80 ms delay **only** on syncs to
`planning.journal.v1.wgs` for four seconds per thirty-second period after
warmup. Both journals used the same VM and disk. The delayed run had 884
explicit buffered-capacity refusals and 859 arrivals skipped by the client.
The benchmark recovered all acknowledged events on restart in both runs.
Separately, a native macOS run with ordinary storage saw a 456.48 ms queue
p99 and 0.48 ms staging p99. Across its slowest 5% of successful appends,
99% of aggregate server elapsed time was spent before dispatch. Method
percentiles are independent and cannot be added to estimate a request tail.

A second change makes flush completion visible to the dispatcher between
foreground turns, even with a full request queue. In a Linux trial with the
same planning-sync injection, the maximum measured wait between disk completion
and dispatcher pickup fell from 1,771 ms to 155 ms. With prioritization of
both flush starts and completions, there were zero capacity refusals, 1,503
client skips and a **higher** append RPC p95 of 1,626 ms. All 20,997 accepted
events survived the controlled restart. Giving the flush a turn solves a
specific source of buffer starvation. It does not isolate admission of a new
append from a planning commit or earlier requests. These VM and native results
are latency diagnostics on shared hardware, not a maximum throughput rating.

A gate on the planning file isolated the dependency without using another RPC's
latency as a proxy. Once the daemon reached the planning sync, a single fresh
inline append entered the dispatcher queue. Its socket stayed unanswered for
the entire 300 ms observation. Releasing the gate let the same append return
its buffered receipt. No archive job, full history buffer or history disk
failure was involved. The injected pause establishes a dependency, rather than
the frequency of such pauses on a production disk.

For a separate isolation control, two daemon processes on the same VM served
the same offered traffic. One received all history requests and one received
all planning requests with the planning-file delays. The uninstrumented
control accepted 22,447 of 22,500 appends, with 53 capacity refusals and zero
client skips. Its append RPC p95 was 172 ms and p99 was 313 ms. All accepted
events were verified on restart. An earlier instrumented isolation run timed
out during trace emission at shutdown and is excluded from restart-qualified
results. Process isolation also changes CPU and memory scheduling. Treat the
explicit gate as the direct causal test.

The preceding implementation changed only the treatment of **completed**
flushes. Starts stayed in FIFO order. Under an injected planning slowdown the
instrumented completion-only build recorded an 85 ms maximum delay from writer
return to pickup, while the append queue itself still reached seconds. This
trace also exceeded the harness shutdown timeout and only supplies phase
timings. A separate 180-second run with the ordinary binary and the same injected delay verified all 21,520 accepted events after restart. Append RPC p95 was 1,140 ms, with 931 client skips and 49 daemon capacity refusals. The
next experiment isolated buffered admission during the planning sync.

### Buffered append admission during planning sync (WG-70)

The storage owner now offers the service domain an immutable snapshot of the
committed, flushing and pending history groups while it writes the same
workspace's planning journal. An inline append stages against that snapshot
and atomically publishes its pending group if the window is still open.
Closing the window gives the storage owner the complete accepted prefix,
including on an I/O error. The byte and request limits include detached
flushes. The normal dispatcher still publishes durable history and exact
durable receipts.

The Linux socket test holds an actual planning journal sync open. The
preceding binary timed out on the first fresh inline append. The candidate
returned pending receipts for two appends and an exact retry before release.
An append referencing the new planning blob and the inline append behind it
waited, then appeared at consecutive positions. A second gate held a grouped
planning commit: an already-queued inline append received its receipt while
a resource-version reference waited until its new revision was published.
The Linux suite passed all 14 cases. Other cases cover session
archive, workspace close, durable retry, an injected planning sync failure,
reopen and exact replay. The storage tests also exercise a closed window, retained byte accounting,
exceptional cleanup and a fenced history owner.

Run the focused suites on Linux with
`./dev build @test/planning_context/runtest @test/history/runtest`.
For sustained qualification the load driver uses the following arguments.

```sh
python3 bench/buffered_history.py _build/default/bin/main.exe 125 180 \
  --sessions 500 --read-rate 375 --write-rate 25 --group-planning-writes \
  --max-in-flight 256 --planning-slots 128 --archive-trial control
```

Each trial offered 94,500 requests to one daemon over three minutes. Of the
525 requests/s, 125 appended a 2 KiB history event, 375 read planning data
and 25 committed a durable comment. The Linux ARM64 VM had three vCPUs and
4 GiB of RAM and shared a physical Mac with other processes. No archive job ran.
The slow-disk trials added 80 ms to individual planning journal syncs during
four-second windows every 30 seconds. History syncs received no injected delay.
Append latency below measures the successful socket calls. The visibility
probe measures the time from acceptance until a reader observes the event,
which includes probe scheduling and read latency.

| Planning disk | Build | Successful RPCs | Accepted appends | Appends skipped by client | Appends refused by daemon | Append p95 (ms) | Append p99 (ms) | Visible p95 (ms) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Normal | Before, first | 93,362 | 22,094 | 383 | 23 | 95.10 | 1,619.52 | 150.00 |
| Normal | Initial change | 94,500 | 22,500 | 0 | 0 | 2.58 | 3.37 | 24.49 |
| Normal | Final | 94,500 | 22,500 | 0 | 0 | 33.19 | 72.54 | 197.67 |
| Normal | Before, repeat | 94,500 | 22,500 | 0 | 0 | 3.97 | 13.20 | 27.38 |
| Delayed | Before, first | 93,516 | 21,516 | 932 | 52 | 1,141.91 | 2,029.16 | 780.22 |
| Delayed | Initial change | 93,110 | 21,153 | 384 | 963 | 573.27 | 1,259.79 | 9,884.79 |
| Delayed | Final | 94,500 | 22,500 | 0 | 0 | 2.76 | 4.09 | 186.68 |
| Delayed | Before, repeat | 93,603 | 21,603 | 849 | 48 | 1,091.88 | 1,952.38 | 783.33 |

Each trial drained the daemon and restarted it. Every accepted event and its
payload were recovered, and the recovered planning revision accounted for
every acknowledged comment. There were no connection refusals or unknown
write outcomes. The final build completed 525.00 requests/s during the
ordinary offer window and 524.96/s during the delayed window. The remaining
requests in the delayed trial completed during drain.

The first pair used the unchanged binary followed by the initial change. The
second pair used the final build followed by the same unchanged binary. Final
review included handling absent lifecycle parameters, scoping retention
barriers to their workspace and avoiding repeated decoding of the same
deferred append in a single window. The individual effects of these changes
and of host variability were not isolated between pairs.

The held-sync test establishes that inline acceptance can proceed while the
planning file is stalled. In both delayed baseline trials, the append p95
exceeded one second. In the final delayed trial, comment p95 was 185.75 ms
while append p95 was 2.76 ms. The two unchanged ordinary trials ranged from
3.97 to 95.10 ms append p95. Ordinary latency and the maximum daemon rate
cannot be inferred from this comparison.

The initial candidate's delayed run hit the history buffer limit (128 pending requests
and separate byte limits) 963 times and the per-actor planning admission limit 43 times. All
append skips and capacity refusals occurred in minute two. Minutes one and
three each accepted all 7,500 appends. Those numbers establish that early
acceptance alone cannot guarantee prompt visibility or eliminate overload.
The benchmark does not establish the cause of that particular slow minute.
