# Local performance at 1,000 agents

The optimized candidate completed the same 1,000-agent workflow in 24–25 seconds
in two consecutive trials. The previous candidate took 60–69 seconds in the
trials immediately before and after them. Each trial verified all 9,000 RPCs,
including all 1,000 assignments and completions. Median time to reopen a completed
workspace with 6,094 planning transactions fell from 18.41 to 4.02 seconds.

## What an agent experiences

All active clients shared a single daemon on a 32 GiB Apple M1 Max. Each client
connected over a Unix socket, registered a run, claimed a ticket, did three
rounds of context reads and progress updates, and finished. The benchmark
included a second of simulated work per agent. Ordinary request time includes
connection retries and time waiting for the daemon. Intentional waits have their
own measurements. The four trials used fresh identically seeded workspaces in
baseline, optimized, optimized, baseline order.

| Measure | Previous candidate, two trials | Optimized candidate, two trials |
| --- | ---: | ---: |
| Mean ordinary request | 5.96–7.02 s | 2.16–2.19 s |
| 95th percentile ordinary request | 9.24–12.49 s | 3.27–3.31 s |
| Last agent received an assignment | 17.27–18.68 s | 5.73–6.51 s |
| Time until all agents finished | 59.57–69.28 s | 24.04–25.13 s |

Across those trials the average ordinary request fell about 66%. These
observations include host load and scheduling. A separate optimized run took
20.63 s on one workspace and 13.70 s spread over eight workspaces. The
corresponding mean ordinary requests were 1.74 s and 0.98 s. SSH was qualified
separately on the earlier candidate. [Remote measurements](remote-scale.md)

## Where time goes under different workloads

Each workload began with 1,000 tickets and 2,000 comments. Reads were half
ticket context, one quarter ticket list and one quarter search. The write
workload appended comments. The mixed workload used all four methods equally.
One client issued 100 requests, 100 clients issued 400, and 1,000 clients
issued 4,000 per workload. Every request succeeded. The harness checked the
results and compared the committed head with the acknowledged write revisions.

| Concurrent clients | Mean reads, before → after | Mean writes, before → after | Mean mixed, before → after |
| ---: | ---: | ---: | ---: |
| 1 | 2.82 → 2.38 ms | 5.39 → 2.18 ms | 3.77 → 2.75 ms |
| 100 | 211 → 178 ms | 470 → 161 ms | 290 → 210 ms |
| 1,000 | 1.60 → 1.24 s | 4.54 → 1.66 s | 2.85 → 2.08 s |

| Workload at 1,000 | p95 request time | Throughput, requests/s | Optimized mean time connecting |
| --- | ---: | ---: | ---: |
| Reads | 7.15 → 6.09 s | 410 → 488 | 963 ms |
| Writes | 5.68 → 2.07 s | 195 → 530 | 9 ms |
| Mixed | 3.36 → 2.47 s | 305 → 416 | 21 ms |

The busiest read burst spent 963 ms connecting and 277 ms after sending the
request, on average. At the same concurrency the write workload spent almost
all its time after sending. Changing SSH settings cannot explain either
measurement. These benchmarks open a fresh connection per operation and send
synchronized bursts. Client arrival patterns matter when applying these numbers.

## Changes behind the measurements

- Planning commits and replay validate changed records against the last
  validated immutable state. Changes that can invalidate other tickets, rules
  or relationships take the full validation path. Replay still checks every
  transaction, digest and receipt in order.
- The scheduler indexes attempts by ticket, skips calculating occupancy for an
  empty set of pools, and can stop once it finds the winning eligible ticket.
  Staged transactions retain their full validation. In an instrumented pool
  comparison these changes reduced claim p95 service time from 15.32 to
  10.71 ms and claim p95 queue time from 8.48 to 5.39 s. Milliseconds saved
  while serving each request add up for hundreds of agents waiting behind it.
- Search compiles the case-insensitive match once per query. Unfiltered ticket
  lists skip preparing searchable text, and only the selected page is converted
  into wire objects. UTF-8 checking uses the library's validating routine.
  Byte-budgeted pages serialize an envelope once to calculate its exact size,
  accounting for the decimal length of the byte count itself.
- The separate constrained-pool workflow checked every winning ticket against
  durable claim order. All 1,000 agents finished, peak occupancy was exactly
  25, and 975 selections bypassed the full pool. With 1,000 parked observers,
  a write took 10.72 ms and all observers saw its revision. Completing a gate
  released exactly 256 dependent tickets in 2.82 ms, and reading the full ready
  set took 17.90 ms.

## Startup and recovery

Each binary read copies of the same durable data. Startup ends when the daemon
can serve the initialized workspace. The filesystem cache was available. These
are process restarts and do not estimate a cold disk after a machine reboot.

| Workspace shape | Before | Optimized |
| --- | ---: | ---: |
| 1,000 done tickets, 6,094 transactions, median of three | 18.41 s | 4.02 s |
| One 128 MiB resource | 1.31 s | 1.19 s |
| Comment-heavy planning data near 128 MiB | 8.91 s | 5.18 s |
| History batch metadata near 128 MiB | 15.10 s | 11.85 s |

The final three completed-workspace starts took 4.45, 3.89 and 4.02 seconds.
All returned the same durable head, tickets and boundary receipts, including
after a forced kill. Median time through full ticket and receipt readback was
4.29 s. The three capacity-boundary rows are single paired observations.
History startup still sampled roughly 1 GiB peak memory. Workspace shape is
a better sizing guide than bytes alone. [Replay and recovery evidence](scale-workload.md)
and [capacity boundaries](durable-capacity.md)

## Where further work would pay off

1. Measure socket admission with paced arrivals and connection reuse against
   the identical read mix. Connection establishment accounts for roughly 78%
   of mean latency in the optimized read-only burst. Profile before changing
   OS backlog or daemon limits. More waiting room alone cannot increase
   dispatch throughput.
2. Profile the remaining serialized work in mixed and write-heavy workloads.
   In the initial hot workflow, claim, progress and finish each consumed
   around 8 ms of median service, with seconds of queueing at peak. Experiments
   with immutable read captures or grouped durable writes should separately
   check fairness, published heads, exact retries and uncertain-write fencing.
3. If recovery time matters most, target the history-heavy workspace first.
   A restart checkpoint could periodically store validated state with its
   schema and journal head, atomically publish it, then replay the suffix.
   It would need integrity checks and recovery from a missing, stale or corrupt
   checkpoint. Saving only during graceful shutdown would miss forced stops.
   The measured improvements above require no checkpoint or storage migration.

## Reproduce

Build the two executables separately and give each invocation a fresh output
directory. Use the same machine, residual workload and concurrency for both.
The local executables used for the interleaved workflow and request matrix had
SHA-256 prefixes `35f65976b2a6` (before) and `ff6e9e307ed7` (optimized).

```sh
python3 bench/production_scale.py /absolute/workgraph /tmp/wg-hot-1 \
  --scenario hot --clients 1000 --tickets 1000 --rounds 3 --work-ms 1000 \
  --connect-retries 20 --rpc-timeout 120
python3 bench/production_scale.py /absolute/workgraph /tmp/wg-reads-1 \
  --scenario reads --clients 1000 --tickets 1000 --rounds 4 \
  --connect-retries 20 --rpc-timeout 120
```

Use `writes` or `mixed` with the second command for other request shapes.
Use `spread` with the first command for eight workspaces, or `pooled` with
1,050 tickets for constrained selection. Each output includes the individual
requests and aggregate measurements. Instrumentation timings and end-to-end
timings came from separate runs.

## Why a burst of 1,000 agents can take much longer than 500

On the installed macOS ARM64 build at `9c094ec`, 500 agents averaged 0.32 s
per ordinary request (p95 0.59 s). At 1,000 the mean was 2.47 s (p95 9.90 s).
The oldest sampled queued request rose from 0.95 s to 20.89 s. This comparison
also doubled workspace size. It describes the experience of these two runs,
and does not establish a fixed slowdown per additional agent.

We then held the workspace at 1,000 tickets and 2,000 comments. A diagnostic
build timed the wait from enqueue to dispatch and the time inside dispatch
for each individual RPC. In the 1,000-agent run we matched all 9,000 records
to their corresponding browser-independent Unix socket requests.

| Operation | Requests | Median queue wait | Median service |
| --- | ---: | ---: | ---: |
| Register a run | 1,000 | 11.34 s | 2.51 ms |
| Claim work | 1,000 | 2.71 s | 2.67 ms |
| Read ticket context | 3,000 | 1.43 s | 0.97 ms |
| Record progress | 3,000 | 1.51 s | 2.09 ms |
| Finish a ticket | 1,000 | 2.43 s | 3.54 ms |

The dispatcher handles one planning operation at a time. A read arriving
behind writes waits for their work, including durable publication. The time
inside the commit worker accounted for a median 1.89 ms on progress writes.
This timing includes validation, I/O and scheduling. It does not isolate fsync.
A second instrumented run at 500 agents actually took longer overall under
competing host load. The queue/service split is much more useful here than a
ratio between the two total durations.

### Which changes helped

The runtime now checks changed run and attempt references, newly referenced
discussion targets and affected ticket owners against the previous validated
state when its existing references provably remain valid. It tracks referenced
sessions as an immutable set and uses the history capture's session map to
verify those references. Full validation still runs when the proof does not
hold. This optimization applies to preparation and replay.

We compared `9c094ec` with `0a2beed` in control, candidate, candidate,
control order. The native CPU fixture contained 1,000 tickets, 2,000 comments,
1,000 registered runs and a mixture of claimed and completed work. Each
entry is the range of two median preparation times, with 401 samples per run.
All 12 operations across both fixture sizes and phases produced identical
result, event and replayed-state digests.

| Operation on loaded fixture | Previous | Candidate |
| --- | ---: | ---: |
| Claim work | 628–659 µs | 254–257 µs |
| Register a run | 571–587 µs | 202–203 µs |
| Record progress | 572–596 µs | 17–18 µs |
| Finish a ticket | 743–758 µs | 360–363 µs |

The socket benchmark used fresh workspaces and the same ordering. Each run
completed 1,000 distinct assignments, 1,000 finishes and 9,000 successful RPCs.

| Measure | Previous, trials A and D | Candidate, trials B and C |
| --- | ---: | ---: |
| Mean ordinary request | 2.26 / 1.79 s | 1.75 / 3.17 s |
| p95 ordinary request | 4.55 / 2.67 s | 3.52 / 4.93 s |
| Whole workflow | 37.68 / 20.12 s | 19.57 / 29.10 s |
| Restart the same 6,094-transaction workspace | 7.46 / 3.78 s | 4.81 / 4.02 s |

The restart check compared two ticket contexts, two exact registration retries
and the on-disk head. The stable CPU gain did not translate into a repeatable
end-to-end gain on this shared machine. A separate ranked-ticket-index
prototype also failed to show a consistent claim-time benefit.

Two other pairs on the installed build compared simultaneous arrivals with a
five-second ramp. Pacing eliminated all connection retries in both paced runs
(3,625 and 3,940 in the burst runs). Mean ordinary latency still overlapped.
Use `--arrival-window-ms 5000` with the hot workflow above to reproduce the
arrival pattern. Keep the default zero to measure a simultaneous burst.

The follow-up [concurrent planning reads experiment](concurrent-planning-reads.md)
measures how long unrelated reads wait behind durable writes and how the change
affects throughput and tail latency. Grouped writes need independent crash
and exact-retry qualification before changing publication or acknowledgement.

### Further reduction in claim and finish work

A second change at `cc43cc1` narrows the active-owner check when a run changes.
It validates tickets whose claims or active attempts changed. Removing a run,
changing its actor, or making a run terminal triggers the full check. A replay
test strips a live claim from a transaction that also registers an unrelated
run. Replay still rejects it, and a run with an active attempt still cannot
become terminal.

| Loaded operation at 1,000 tickets | After reference checks | After owner checks |
| --- | ---: | ---: |
| Claim work | 254–255 µs | 76–77 µs |
| Register a run | 203–207 µs | 26 µs |
| Record progress | About 17 µs | About 17 µs |
| Finish a ticket | 354–364 µs | 181–182 µs |

Each timing is a median of 701 preparations in each of two paired trials.
The same 12 output and replay digests matched. Registration on the ready-only
fixture cost up to 2 µs more. On the loaded fixture claim allocation fell by
another 23%.

Holding the fixture at 1,000 tickets and 2,000 comments, we ran the final
owner checks at three client counts on the shared host. Each client finished
a distinct ticket. These single observations include competing builds and
should not be used to set a production latency target.

| Agents | Successful RPCs | Mean ordinary | p95 ordinary | Last assignment | Whole workflow |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 500 | 4,500 | 0.28 s | 0.69 s | 5.99 s | 11.78 s |
| 750 | 6,750 | 1.30 s | 2.14 s | 5.12 s | 17.43 s |
| 1,000 | 9,000 | 4.20 s | 23.59 s | 7.09 s | 64.41 s |

Across the earlier instrumented 1,000-client run, the commit worker accounted
for 23.4 s of 31.0 s of total service, or 84% of service time for writes.
202 commits took at least 25 ms and accounted for 8.3 s. Cutting CPU work in
the planner helps, but users can still wait seconds behind durable writes.

### Linux storage and queue behavior

A three-vCPU, 4 GiB Linux ARM64 guest ran the same fixed-size workflow.
Every trial assigned and finished one distinct ticket per agent, verified
the journal chain, and recorded zero connection retries or refusals.

| Agents and storage | Successful RPCs | Mean ordinary | p95 ordinary | Last assignment | Whole workflow |
| --- | ---: | ---: | ---: | ---: | ---: |
| 500, overlay | 4,500 | 1.32 s | 1.93 s | 11.30 s | 22.84 s |
| 1,000, overlay | 9,000 | 4.11 s | 15.44 s | 41.39 s | 64.50 s |
| 1,000, tmpfs | 9,000 | 1.00 s | 1.45 s | 3.58 s | 13.63 s |
| 1,000, tmpfs, reverse order | 9,000 | 3.16 s | 13.94 s | 6.76 s | 47.63 s |
| 1,000, overlay, reverse order | 9,000 | 8.02 s | 20.37 s | 25.36 s | 86.34 s |

The first comparison placed the workspace and measurement logs together.
The reverse-order pair kept both runs' logs on overlay and moved only the
workspace. Both reverse-order runs reached a queue depth of 999. The oldest
sampled wait reached 24.64 s on tmpfs and 21.74 s on overlay. In both pairs,
memory-backed storage shortened assignment and total elapsed time. Host
contention and variable finish times preclude assigning a fixed cost to an
individual sync. Tmpfs loses its contents on shutdown and served only as an
experimental control.
