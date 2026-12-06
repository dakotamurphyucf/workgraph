# Monitoring through agent launch and recovery

A reader followed every planning revision while 1,000 agents registered and claimed tickets in one workspace. We measured how long a client waited after a writer received its durable acknowledgement until the client received the change and completed a ticket-context read at that revision or later. The observer used the daemon API directly. Browser rendering, UI refresh scheduling, HTTP and SSH are outside these timings.

## Linux workload

The control daemon was the same executable used in the [grouped write qualification](grouped-planning-writes.md), SHA-256 `3239b418169870d5c45df789e94cb6b27ee609f219560773941ef908f5d97190`. It ran in a Debian ARM64 container in a Linux VM on the M1 Max, with a three-CPU quota and 4 GiB memory limit shared by the daemon and test clients. Each trial created fresh on-disk workspaces with 1,000 and 1,800 tickets respectively and two comments on each ticket. Requests used individual Unix socket connections. Queued ticket-read promotion was off.

* The agent process released 1,000 registrations together. Each agent claimed one unique ticket. After all assignments, each agent completed two work intervals of 6–18 seconds, reading its ticket and writing progress after each. Finally, all agents offered a finish together to model a second synchronized burst.
* A separate client process followed the planning feed with `changes.wait` and the returned cursor, checking every revision exactly once. It read one ticket per nonempty page and checked the returned workspace revision. A separate ordinary ticket probe ran every 200 ms, including during feed delays. Its time includes delays in launching the probe. Runs reported any skipped probes at the 16-outstanding safety cap.
* In half the trials the same client also searched the second workspace for a common phrase, verified 20 matches, and waited 250 ms after each response before searching again. Both workspaces existed in every trial. This is one broad planning search client, without history or resource blobs.
* The writer and reader timestamped receipts on the same monotonic clock. Observations arriving before the writer received its acknowledgement count as zero additional wait. Phase percentiles assign a write to the phase when offered. Time to catch up measures the interval from the last finish acknowledgement until every finish had been observed and reread. Five seconds of subsequent marker writes verified continued progress.
* For the original control measurements, we ran all four combinations of grouped publication and background search twice, reversing the order for the second repetition. Each range in the first table spans per-trial percentiles. The later scheduling experiment used the same workload.

## Linux results before feed scheduling

All 8,000 agents obtained distinct tickets within their respective trial and finished. All 40,248 measured write revisions, including the before and after marker writes, reached the observer. Every associated ticket reread returned the expected ticket at a sufficient workspace revision. No scheduled ticket probes were skipped. In the table, observer delay runs from acknowledgement through the ticket reread. Read p95 during paced work uses the 2,000 agent reads in each trial.

| Publication | Other workspace | Last assignment (s) | Launch observer p95 (ms) | Paced ticket read p95 (ms) | Paced observer p95 (ms) | Finish observer p95 (ms) | Recovery probe p95 (ms) | Feed caught up after final finish (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Individual | Idle | 7.42–10.65 | 6,353–9,459 | 15–121 | 34–5,464 | 3,494–3,593 | 15–18 | 37–40 |
| Individual | Searching | 7.78–7.88 | 6,599–6,726 | 15 | 34–36 | 3,271–3,469 | 15–18 | 36–39 |
| Grouped | Idle | 2.46–2.75 | 2,005–2,247 | 16–17 | 14 | 1,405–1,571 | 11–19 | 58–100 |
| Grouped | Searching | 2.63–4.49 | 2,145–3,662 | 18–19 | 14–15 | 1,080–1,398 | 19–23 | 37–39 |

Grouped publication improved launch and finish visibility in every comparison. Even then, early acknowledged changes could spend seconds waiting for the feed during a burst. Comparing the feed receipt and ticket reread timestamps puts nearly all of the launch p95 delay before receipt of the change page. Once the last finish was acknowledged, the observer caught up in at most 100 ms across the eight runs. Both statements can hold when a feed is delayed behind a wave of writes and drains quickly afterward.

During paced work with grouping, running the second-workspace search moved agent read p95 from 16–17 ms to 18–19 ms. Interference was also apparent in the opposite direction. The slowest second-workspace search during paced work took 35–75 ms in the grouped runs. During launch, searches took as long as 1.22–2.06 seconds with grouping and 3.81–3.91 seconds with individual publication. During finish the corresponding maxima were 1.25–1.54 seconds and 3.70–4.07 seconds. These observations establish interference under this load without attributing all of the delay to one code path.

The final individual-publication control with the second workspace idle also slowed during the middle of the paced phase. Its progress-write p95 reached 2.78 seconds and its observer p95 reached 5.46 seconds. Both recovered within that run. The cause of the slowdown was not independently profiled. This sample is included in the ranges.

## Native macOS connection backlog

We used the same macOS ARM64 executable as the reviewed grouped-write comparison, SHA-256 `6e08c81472c69fd53039f9548134e7a15203c9692553032bfda3e6b6a3bb5a2b`. The Mac ran four hot workflow trials at a system backlog ceiling of 1,280, then four at the restored ceiling of 128. The publication order at each ceiling was individual, grouped, grouped, individual. Each trial started its own daemon and served 9,000 timed requests, using one new Unix connection per request. The Linux load generator was idle during Mac trials. Host background load varied; the last individual-publication control at 128 was especially slow.

| Mac backlog ceiling | Publication | Refused pre-send connection attempts per trial | Workflow duration (s) | Ticket read p99 (ms) |
| ---: | --- | ---: | ---: | ---: |
| 128 | Individual | 587 and 1,153 | 10.58–26.44 | 2,106–5,736 |
| 1,280 | Individual | 0 and 0 | 9.04–9.30 | 923–1,063 |
| 128 | Grouped | 7,585 and 3,708 | 6.17–8.77 | 891–1,783 |
| 1,280 | Grouped | 0 and 0 | 5.18–5.23 | 267–332 |

Every timed operation succeeded at both ceilings. The 13,033 retries at 128 were all `ECONNREFUSED` before the request was sent. The separate load sampler also recorded occasional refused connections at 128. Both sources recorded zero at 1,280. The runtime macOS setting was verified back at 128. This native comparison used the earlier hot workload with 0.5–1.5 seconds of simulated work between agent calls. Its absolute timings are independent of the Linux observer experiment.

## Operational conclusions

Use grouped publication for a Linux deployment expecting coordinated write bursts. A single observer can follow published revisions during a burst, and slower searches, fresh connections and the client's subsequent ticket reads still contribute to end-to-end delay. For unusual Mac deployments experiencing pre-send refusals under heavy bursts, a listener backlog of 1,280 is a measured operator tuning point.

## Scheduling the planning feed during a burst

The dispatcher reserves one opportunity for a planning feed read. With other requests queued, it normally spaces reserved reads at least 25 ms apart. A waiting monitor can receive several revisions in one page and perform one ticket refresh for the page. Direct `changes.read` requests and internal reads from `changes.wait` share the reservation. Other feed readers can still use the ordinary queue. The controlled socket tests cover both entry points, a paused disk commit, abandoned waits, excess readers, failure fencing and workspace close ordering.

The table pairs the control executable above with the final Linux executable, SHA-256 `d42496ed082486847e178cb3623b3e3a48bb3173c48cc732472b908f73561323`. Each cell shows control → candidate. Each row is one 1,000-agent trial per executable on the same VM, run serially. The two timings for writers cover the whole phase, including all acknowledgements. The observer columns are per-write percentiles from durable acknowledgement through the follow-up ticket read.

| Publication | Second workspace | Time to assign all tickets (s) | Launch observer p95 (ms) | Time to finish all tickets (s) | Finish observer p95 (ms) |
| --- | --- | ---: | ---: | ---: | ---: |
| Individual | Idle | 13.52 → 17.96 | 7,332 → 26 | 4.68 → 4.70 | 4,157 → 25 |
| Individual | Searching | 8.06 → 12.79 | 6,843 → 25 | 4.19 → 4.54 | 3,512 → 25 |
| Grouped | Idle | 4.40 → 3.92 | 3,669 → 26 | 1.48 → 1.57 | 1,199 → 32 |
| Grouped | Searching | 5.44 → 5.87 | 4,551 → 2,289 | 1.52 → 1.52 | 1,227 → 31 |

We repeated both grouped comparisons, running the candidate first in each pair.

| Second workspace | Time to assign all tickets (s) | Launch observer p95 (ms) | Time to finish all tickets (s) | Finish observer p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Idle | 2.54 → 2.54 | 2,049 → 25 | 1.59 → 1.48 | 1,302 → 31 |
| Searching | 4.74 → 2.72 | 4,058 → 26 | 2.58 → 1.68 | 2,227 → 31 |

Ordinary agent ticket reads during paced work had p95s of 14–20 ms in five of the six control trials, with one individual control reaching 1.24 seconds. The candidate ranged from 15–97 ms across its six trials. For grouped publication specifically, the candidate's three lower p95s were 16, 18 and 20 ms. The fourth was 97 ms. Grouping and feed scheduling improved the burst monitoring results more consistently than they improved ordinary reads.

The 2,289 ms result illustrates a limit of serial monitoring. The client received the first launch change 150 ms into the phase, then spent 2.37 seconds waiting for its ordinary ticket read. During that time it issued no further feed request. Once it resumed, it received pages of up to 100 outstanding changes each. A fast feed alone cannot guarantee a fast refresh.

We also tried serving the observer on every available dispatcher turn. With individual publication the client received 1,995–1,997 nonempty pages during 2,000 launch writes. The final policy reduced that to 354–589 pages. Across six candidate trials, all 6,000 agents claimed a unique ticket within their trial and finished. The observer verified all 30,185 measured revisions, skipped zero scheduled probes and finished catching up within 3 ms of the last finish acknowledgement in every trial.

The additional monitoring work has a cost. The individual-publication launches took 33–59% longer in these comparisons. During the individual launch with a second workspace searching, the slowest search took 8.44 seconds versus 3.88 seconds for the control. These are host measurements with one observer. They do not establish a throughput limit or isolation between workspaces.

## Investigating the slow progress writes

During paced work in the first grouped candidate trial with the second workspace idle, progress-write p95 reached 2.73 seconds. The raw timestamps narrow this to a short burst of unacknowledged writes. All 279 writes that took a second or more were offered between 11.43 and 14.86 seconds into the paced phase. Between seconds 11 and 15, clients offered 317 writes and received 74 acknowledgements. Outstanding progress writes peaked at 297, then 498 acknowledgements arrived between seconds 15 and 17. Ticket probes continued to return during the slowdown. The original run recorded client start and receipt times but did not time individual sync calls.

We repeated the same 1,000-agent workload four times on the same Linux VM, alternating builds in candidate, control, control, candidate order. Both binaries used grouped publication. The diagnostic harness recorded per-request connection and send times and timed libc `fsync` and `fdatasync` with the monotonic clock, logging calls that took at least 10 ms. This measured syscall elapsed time includes scheduling. The binaries, storage settings and durability contract were unchanged.

| Trial | Progress writes | Progress p95 | Slowest progress write | Peak outstanding progress writes | Pre-send retries on progress |
| --- | ---: | ---: | ---: | ---: | ---: |
| Candidate 1 | 2,000 | 26.3 ms | 41.4 ms | 16 | 0 |
| Control 1 | 2,000 | 27.6 ms | 45.9 ms | 19 | 0 |
| Control 2 | 2,000 | 25.2 ms | 32.5 ms | 16 | 0 |
| Candidate 2 | 2,000 | 25.8 ms | 44.9 ms | 19 | 0 |

Across these runs, the slowest 5% of progress writes averaged 0.3–0.4 ms through sending the request. Only one traced sync crossed 10 ms in the paced phases, taking 13.2 ms on the control. These runs did not reproduce the original stall.

For a causal cross-check, a test-only shim paused exactly one sync by 2.5 seconds, starting 11.4 seconds into paced work. On both binaries, exactly 149 writes took over one second. The control reached 215 outstanding writes and a 1.45-second p95, while the candidate reached 216 and a 1.46-second p95. Both completed all 2,000 progress writes without retries. On each build all of the slowest 100 writes overlapped the injected sync and averaged about 0.4 ms through sending. One delayed durable publication is sufficient to produce this pattern on either build. The cause of the original pause remains unverified. Timing queue wait and durable sync on a naturally occurring slow run would distinguish storage latency from a delayed worker or another serialized operation.

## Reproduce

Run the following on Linux with Python 3.11 or newer. Each run needs a fresh output directory. The command writes the raw timestamps and the derived summary to that directory and removes its two disposable workspaces at shutdown.

```sh
python3 bench/observer_latency.py trial ./grouped-search /absolute/path/to/workgraph --group --search
```

Run all four combinations of the two flags, then repeat in reverse order. For a quick smoke trial, add `--clients 30 --other 40 --think 0.5`. For the Mac comparison use the [hot workflow reproduction command](grouped-planning-writes.md#reproduce) with the same executable and fixture across both backlog ceilings. Record the starting value with `sysctl -n kern.ipc.somaxconn`. Changing the ceiling is a host-wide administrator action and requires a fresh daemon listener to test. Restore the original value after the comparison.
