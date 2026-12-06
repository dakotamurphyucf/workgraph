# Workgraph performance since 0.8.3

Issue #5 started from released v0.8.3 (`3098a0c`). Its scale and recovery work merged in PR #6 (`7c173a4`). The subsequent concurrent planning reads, grouped durable writes and planning feed scheduling were measured through local commit `868e71f`.

## Direct release comparison

We ran the same synchronized workload with released v0.8.3 and the local candidate on the same M1 Max Mac. Each of 1,000 agents registered, claimed a ticket, read context and wrote progress three times, and finished. The fixture, workload generator, retry policy, simulation time and system socket backlog of 128 were the same. The candidate enabled grouped planning writes. These are single runs in original-then-candidate order. Earlier trials on the original also recorded incomplete launches. [Original qualification](scale-workload.md)

| Same workload on macOS | Released v0.8.3 | Candidate with grouped writes |
| --- | ---: | ---: |
| Agents that finished out of 1,000 | 223 | 1,000 |
| Successful RPCs / failed RPCs | 2,283 / 777 | 9,000 / 0 |
| Successful RPCs per second over the whole workflow | 44.6 | 1,488.8 |
| Successful ordinary RPCs per second after assignment | 31.6 | 1,340.9 |
| Elapsed time for all agents to finish or stop | 51.15 s | 6.05 s |

An agent that fails early never offers its later requests. A successful-workflow speedup cannot be computed for a run that only finished 223 tickets. These rates include the agents' simulated work and time connecting. The release executable SHA-256 was `9970832f42b6ca6d05dbff6ea698d99d9bd98f4914477143cc45213d96250612`. The Mac candidate was `ce7762f0743e9f759b7ea0293bfee6f5d4c46fe4fe4ced5ffe9a883ac18d1af3`.

## Which changes helped

Each row compares two stages on the same workload. Improvements in different rows cannot be multiplied.

| Change | Matched measurement | Evidence |
| --- | --- | --- |
| Isolate parked observers and index the change feed | At 64 observers, writer latency fell from 3.84 s to 8.55 ms. Exact change delivery rose from 54 to all 64. | [Production scale](production-scale.md) |
| Validate changes against existing planning state, reduce claim scans and encode only the page needed | In the 1,000-client macOS matrix, reads went from 410 to 488 requests/s, durable writes from 195 to 530, and mixed traffic from 305 to 416. The 9,000-call workflow went from 60–69 s to 24–25 s in an interleaved comparison. | [Planning profile](performance-profile.md) |
| Reduce repeated validation of ownership and references | On a populated 1,000-ticket fixture, median preparation fell from 628–659 to 76–77 µs for claims, 571–587 to 26 µs for registration, and 572–596 to about 17 µs for progress. These are CPU timings before the durable write. | [Reference and owner checks](performance-profile.md#further-reduction-in-claim-and-finish-work) |
| Verify and replay planning and history more efficiently | Restarting the same 6,094 planning transactions fell from 18.41 to 4.02 s. A 1,600-event transcript reopened in 0.94 s, down from 8.04 s. At 128 MiB of history, peak restart memory fell from 1,020 to 383 MiB. The OS file cache was available. | [Planning startup](performance-profile.md#startup-and-recovery) and [history](history-scale.md) |
| Index transcript ranges and reuse verified history captures and searchable text | A first read pinned one commit behind fell from 3,118 to 15 ms. Reading 60 bodies fell from 592 to 47 ms. A warm no-hit search over 8,192 messages fell from 3,052 to 88 ms. | [History scale](history-scale.md) |
| Narrow and accelerate planning text searches | On 12,000 comments, a workspace ticket-text lookup fell from 18.96 to 10.73 ms median. A ticket-scoped no-hit search fell from 8.44 to 1.71 ms. | [Planning search](search-scale.md) |
| Increase and qualify durable capacity | Limits include 10,000 tickets, 512 MiB encoded planning transactions, 256 MiB encoded history batches and 512 MiB per resource version. A 512 MiB history experiment was qualified separately from the supported history limit. | [Capacity](durable-capacity.md) |
| Serve planning reads from the latest durable state during a commit | Median ticket context under the macOS agent workload fell from 606–992 to 2.4–2.7 ms. Linux mixed throughput at 500 clients rose from 528 to 625 requests/s and at 1,000 from 548 to 592. | [Concurrent planning reads](concurrent-planning-reads.md) |
| Group already queued independent writes into a durable publication | In the reviewed 1,000-agent Linux comparison, 9,000 requests took 39.69–42.49 s individually and 8.57–9.04 s grouped. That is 212–227 versus 996–1,051 successful requests/s including think time. Common launch bursts benefited more consistently than arbitrary mixed traffic. | [Grouped writes](grouped-planning-writes.md#reviewed-build-with-grouping-on-and-off) |
| Reserve service for planning feed reads while writers are busy | At grouped Linux finish bursts, p95 time from an acknowledgement to a monitor's refreshed ticket fell from 1.20–2.23 s to 31–32 ms. Launch behavior and the cost for individual writers varied. | [Monitoring and writer latency](observer-latency.md) |

The optional queued-ticket read policy improved some Linux read tails and had mixed results on macOS. Remote SSH qualified for 1,000 agents, but the client-side channel queue dominated its measured latency. A higher host socket backlog removed pre-send refusals in the separate macOS tuning experiment. Wider search promotion and native connection reuse were evaluated as experiments. These measurements refer to different deployment choices. [Queued reads](queued-ticket-reads.md) · [SSH](remote-scale.md) · [macOS backlog](observer-latency.md#native-macos-connection-backlog) · [Connection reuse](native-connection-churn.md) · [Search scheduling](planning-search-dispatch.md)

For steady traffic, use the [constant-arrival-rate comparison](steady-throughput.md). It distinguishes cheap counter reads, ticket content, search, durable writes and the mixed workload, and counts scheduled work that the load generator could not send.
