# Remote workflow qualification

On December 4, 2026, the 500- and 1,000-actor runs met the production scale
budgets through one authoritative daemon. Workgraph 0.9.0 on macOS served both
sizes using binary SHA-256 `f2aaf40b00798b9eb27fbdd11e248808defea188e48ff3beec8e5d769a817088`.
All 1,500 actors received a unique first assignment inside 300 seconds and
durably finished. The mean latency of ordinary RPCs, including client queueing,
was 4.351 seconds at 500 actors and 25.943 seconds at 1,000.
[Production scale qualification](production-scale.md)

## Hosts and workload

- Server was macOS 14.5 (23F79) on an Apple Silicon MacBookPro18,2 with 10 CPU
  cores and 32 GiB RAM. OpenSSH 9.6p1 listened on the host's loopback address.
  Every SSH channel ran one forced-command Workgraph bridge. Each bridge sent
  one request to the same Unix socket in that run.
- Client was an Ubuntu 24.04 aarch64 container in Docker Desktop's Linux VM on
  the same physical Mac. The image was `mcr.microsoft.com/playwright:v1.61.1-noble`
  with digest `sha256:5b8f294aff9041b7191c34a4bab3ac270157a28774d4b0660e9743297b697e48`.
  The VM ran
  `6.10.14-linuxkit`, with 10 guest CPUs and about 7.65 GiB RAM available.
  Guest OpenSSH was `9.6p1 Ubuntu-3ubuntu13.16`. The guest used a real TCP
  connection via `host.docker.internal` to the macOS SSH listener. This measures
  distinct OS endpoints with shared hardware in a low-latency topology.
- Each size had a fresh workspace with one ticket and two existing comments per
  actor. Each actor used its own Ed25519 key, pinned server host key, actor ID,
  method grants and SSH control socket. OpenSSH used `ControlMaster auto`,
  `ControlPersist 30`, `MaxStartups 128` and `MaxSessions 10`. All actors started
  together with separate channel limits for registration, claim and ordinary
  RPCs. The active channel peaks were 42 and 69, respectively. Workgraph waits
  for a change in the separate local [parked-observer workload](scale-workload.md).
- `bench/remote_workflow.py` operates the same `Agent` workflow as the local
  benchmark. Each agent registers a run, durably claims one ticket, performs a
  mean one second of synthetic work with deterministic jitter, reads context,
  records a durable checkpoint and durably finishes. The benchmark sends
  Workgraph frames directly via OpenSSH. The installed CLI is exercised
  separately below.

## Results

Times are seconds. Startup starts when the guest launches the actor cohort and
ends when the actor receives its first assignment acknowledgement. Ordinary
RPCs are `ticket.context`, `ticket.progress` and `ticket.finish`. Per-method
percentiles and the overall ordinary mean include waiting for a guest channel.

| Metric | 500 actors | 1,000 actors |
| --- | ---: | ---: |
| Registration / claim / ordinary channel limits | 15 / 18 / 12 | 24 / 28 / 20 |
| Peak active channels | 42 | 69 |
| Successful RPCs | 2,500 | 5,000 |
| Unique assignments within 300 s | 500 / 500 | 1,000 / 1,000 |
| Durable finishes | 500 / 500 | 1,000 / 1,000 |
| Startup mean / p95 / p99 / max | 10.770 / 21.154 / 21.835 / 22.071 | 34.541 / 70.679 / 74.452 / 74.970 |
| Assignment to durable finish mean / p95 / p99 / max | 14.113 / 18.311 / 18.535 / 18.756 | 78.865 / 98.377 / 98.827 / 99.049 |
| Ordinary RPC mean / p95 / p99 | 4.351 / 7.798 / 8.246 | 25.943 / 40.753 / 40.998 |
| Mean ordinary guest queue | 4.119 | 25.015 |
| Mean ordinary SSH and bridge greeting | 0.105 | 0.348 |
| Mean ordinary request and response exchange | 0.123 | 0.570 |
| End-to-end run time | 31.795 | 144.712 |
| Successful RPCs per second | 78.63 | 34.55 |

| Method | 500 p95 / p99 | 1,000 p95 / p99 |
| --- | ---: | ---: |
| `run.register` | 20.278 / 21.403 | 67.896 / 72.472 |
| `ticket.claim_next` | 0.548 / 0.707 | 2.188 / 2.495 |
| `ticket.context` | 8.035 / 8.275 | 40.883 / 41.039 |
| `ticket.progress` | 7.644 / 8.192 | 40.690 / 40.998 |
| `ticket.finish` | 7.392 / 8.032 | 39.994 / 40.927 |

The largest contributor to measured ordinary latency was waiting for a guest
channel. The measured exchange includes the bridge's Unix request and response.
These results qualify the reported active channel bounds and shared-host
network. A deployment with independent physical hosts, WAN latency or 1,000
simultaneous SSH channels needs its own measurements.

## Cold connections and earlier runs

An earlier 500-actor run used a shared limit of 32 non-multiplexed SSH channels
against the same binary. All 500 registered, 499 received assignments and 498
finished. Guest OpenSSH reported `Network is unreachable` on one claim and one
checkpoint before transmitting either request. The mean ordinary RPC was
27.943 seconds. The rerun used a fresh workspace, separate channel limits and
per-actor multiplexing, as listed above.

On the earlier integrated candidate `d4a454825d42204addd382590d7a4175d70114d22fd1c12448e1920ebf985820`,
500 actors with 32 cold channels finished with a 33.339-second mean ordinary
RPC. With the later 1,000-actor channel limits, 608 actors received assignments
within 300 seconds and 631 eventually received assignments and finished. Of
369 registration deadlines, 345 expired before sending and 24 after transmission
was attempted. Sampling found the daemon repeatedly constructing allocation
state during claim assessment. The later validation candidate reuses one
allocation capture per assessment sequence. The successful 1,000-actor run
retained the 24 / 28 / 20 channel limits and the 300-second budgets.

## Native CLI and recovery

The 0.9.0 native Linux aarch64 CLI built on Debian 12, SHA-256
`08f25161f35e42f6b1195b37a60b37abd6f537edcb4651e06ef7f5fcb102bb24`, ran
inside the guest against the same macOS daemon and bridge binary. It initialized
using a pinned host key and matching Workgraph authority. The bridge denied
foreign workspace, actor and administrative requests. Live OpenSSH checks
also denied an unrecognized key and a forwarding request. A mismatched authority
failed before sending a Workgraph request.

A disposable bridge fixture withheld one durable reply. The installed Linux CLI
reported `Outcome_unknown`, and its saved request matched the request captured at
the bridge. After restarting the daemon with the same registry and authority,
`retry` returned the same response the fixture had withheld and the receipt
returned the same result. The automated bridge suite covers these boundaries,
transaction child grants and transient local Unix admission.

```sh
./dev build @test/remote/runtest @test/cli_context/runtest
```

## Reproduction

Use Python 3.11 or newer, `/usr/bin/ssh` on the client and OpenSSH `sshd` on
the server. Pin the server host key. Run the same installed Workgraph executable
for the daemon and all forced bridge commands. Select an isolated scratch
registry and socket on the server and provision independent keys and profiles
with exactly the actor range and method grants in the operator guide. Use the
same private SSH control path per key in the guest and a distinct path across
keys. Keep the guest-to-server TCP endpoint reachable. On Docker Desktop, the
qualification used `host.docker.internal` and a loopback listener with a
dedicated port. Set the SSH client `ConnectTimeout` to 30 seconds with the
benchmark's 300-second full request deadline. Start each size with a fresh
workspace and output directory. The guide lists the exact seed and traffic
commands for both channel limits and the result files to retain.
[Remote CLI setup and benchmark commands](../remote-cli.md#reproduce-the-remote-assignment-workload)
