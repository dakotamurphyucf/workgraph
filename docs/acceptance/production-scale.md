# Production scale qualification

Workgraph 0.9.0 serves one authoritative workspace to agents on the same host
or over an authenticated SSH connection. Issue [#5](https://github.com/dakotamurphyucf/workgraph/issues/5)
sets two workload budgets. Every agent must receive its first assignment within
five minutes of a common start signal. Mean ordinary request latency under
sustained load should be within about 30 seconds. The measurements below include
client queueing and connection time. Intentional waits are measured separately.

A later Linux ARM64 test held the workspace at 1,000 tickets and 2,000 comments.
All 500 agents finished in one run and all 1,000 finished in the other, with
zero connection retries. Mean ordinary request time rose from 1.32 to 4.11 s,
and p95 rose from 1.93 to 15.44 s. The oldest sampled request waited 28.18 s
in the daemon queue. See the [planning performance profile](performance-profile.md)
for the CPU changes, measured queue and service times, and workload variation.

An earlier local profiling pass reduced mean ordinary request time to 2.16–2.19
seconds in two matched 1,000-agent trials. Both finished all 1,000 tickets in
under 26 seconds. The table below records the earlier qualification, including
the remote measurements. A later mixed planning test on a busy host measured 4.13–5.44 seconds across two candidate runs at 1,000 clients. The final history tests cover both one long transcript and reads across multiple sessions. [Planning profile](performance-profile.md) · [History and concurrency results](history-scale.md)

| Shared workspace on one daemon | Assigned and finished | Slowest assignment | Mean ordinary RPC |
| --- | ---: | ---: | ---: |
| 500 agents, local | 500 / 500 | 26.05 s | 9.37 s |
| 1,000 agents, local | 1,000 / 1,000 | 14.79 s | 14.79 s |
| 500 agents, Linux guest via OpenSSH | 500 / 500 | 22.07 s | 4.35 s |
| 1,000 agents, Linux guest via OpenSSH | 1,000 / 1,000 | 74.97 s | 25.94 s |

Each row is a separate observed run on a 32 GiB Apple M1 Max Mac. The guest
uses a real network connection, OpenSSH authentication and one restricted key
per actor. Its 1,000-agent workflow peaked at 69 simultaneous SSH channels as
agents worked or queued on the client. The local 1,000-agent run sampled 1,002
simultaneous connections, including monitoring traffic. Client populations,
connections, throughput and latency describe different parts of the workload.

A follow-up run on the reviewed macOS executable also passed all 9,000 RPCs
with 1,000 agents in one workspace. Its slowest assignment took 15.03 seconds,
ordinary requests averaged 4.77 seconds, and all work finished in 49.87 seconds.
The executable included the final workspace-scoped actor cap and CLI connection
retry timing. CPU and disk contention varied between runs. The four rows above
use one frozen server binary for comparison.

## What changed under load

On the 0.8.3 release, 64 parked observers delayed a writer by 3.84 seconds on a
workspace with 500 tickets and 1,000 comments. Only 54 observers received the
writer's change in that trial. The first admission and feed-index changes cut
that writer time to 8.55 milliseconds and all 64 received the revision. In the
final measured 1,000-observer run, every observer received the exact committed
revision and the writer took 121 milliseconds. Claiming work and validating
active attempts now reuse information from the same immutable state. The ordered
writer, durable receipts and separate planning and history heads are preserved.

The local tests also spread the same traffic across eight workspaces. The
remote tests include an earlier 500-agent cold-channel run with two definite
connection failures and a slower early 1,000-agent implementation. The linked
reports include tails, throughput, connection attempts, refusals, unfinished
work, resource use and commands for reproducing each measurement.

- [Local workflow, parked observers, dependency fanout and recovered state](scale-workload.md)
- [Remote workflow, network failures and authenticated client recovery](remote-scale.md)
- [Larger workspace limits, restore verification, disk and peak memory](durable-capacity.md)
- [History read latency, concurrent readers and journal startup](history-scale.md)
- [Planning search latency, memory allocation and scope](search-scale.md)
- [Claim races, atomicity, exact receipts and Linux syscall failures](scale-correctness.md)

## Operating implications

Use the local CLI on the daemon host or configure restricted keys for remote
actors. Set the host and daemon file-descriptor limits for the number of
simultaneous connections. Monitor admission and the oldest queued operation
with `workgraph daemon load ABS_SOCKET`. The daemon admits up to 1,280 live
connections and 1,024 parked feed, inbox or attention observers. The operating
system can temporarily refuse a connection before Workgraph receives a frame.
The CLI retries transient local connect failures within its deadline. A client
that loses a write reply must recover the exact original request.

On the optimized executable the completed 1,000-ticket workspace reopened in
4.02 seconds at the median across three local starts. Across the expanded planning-capacity fixtures, the highest sampled daemon RSS during the fill, restart, export, verification and restore sequence was 3,454 MiB. Plan startup time,
memory and backup disk space around the workload you intend to run.
[Remote setup and recovery](../remote-cli.md) · [Release and upgrade notes](../releases/v0.9.0.md)
