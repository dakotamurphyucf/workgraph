# Production-scale workload on macOS

The workload ran on a MacBookPro18,2 with an Apple M1 Max, 10 CPU cores, 32 GiB of
memory, macOS 14.5, and Python 3.14.2. Each case used one Workgraph daemon and one
local Unix socket. Each client used a distinct actor and run, with one RPC per
connection. The hot case used one workspace. The spread case divided the same
number of agents and tickets evenly across eight workspaces. The host also ran
other development workloads. [Production scale qualification](production-scale.md)

| Executable | SHA-256 |
| --- | --- |
| Released 0.8.3, commit `3098a0c` | `9970832f42b6ca6d05dbff6ea698d99d9bd98f4914477143cc45213d96250612` |
| Frozen 0.9.0 daemon candidate | `f2aaf40b00798b9eb27fbdd11e248808defea188e48ff3beec8e5d769a817088` |

For each case, the harness created a fresh registry, seeded one ticket per agent
and two comments per ticket, and restarted the daemon. After readiness, a common
signal released all clients to register a run and claim work. Each client read
context and recorded durable progress three times, then finished the ticket.
Each round included 0.5–1.5 seconds of synthetic work outside Workgraph. The
seeded-boot timing measures a fresh process reopening existing durable files
with the host filesystem cache available.

The harness allows up to 20 retries for a transient connect failure before
sending any request bytes. This begins with a 25 ms delay, doubles up to an
800 ms base delay, and applies 0.75–1.25 jitter. One 120-second deadline covers
the whole RPC. The benchmark speaks the daemon's framed protocol directly.
Its workload uses the shipping client's retry timing envelope. SSH and Linux
have separate evidence in the [production scale qualification](production-scale.md).

## Active agents

The gates require every agent to receive an assignment within 300 seconds of
the common signal, every agent to finish, and mean ordinary RPC latency to stay
within 30 seconds. Ordinary RPCs are the context, progress, and finish calls
after assignment. Latency summaries describe successful RPCs and include
connect time, any retry sleeps, queueing, execution, and response transfer.

| Cohort | Executable | Assigned / finished | Successful / failed RPCs | Pre-send retries | Burst duration (s) | Ordinary success RPC/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 500 hot | 0.8.3 | 323 / 283 | 2,661 / 217 | 9,729 | 38.40 | 56.51 |
| 500 hot | 0.9.0 candidate | 500 / 500 | 4,500 / 0 | 5,094 | 88.01 | 43.54 |
| 500 spread | 0.8.3 | 500 / 500 | 4,500 / 0 | 3,010 | 8.58 | 449.97 |
| 500 spread | 0.9.0 candidate | 500 / 500 | 4,500 / 0 | 2,662 | 23.27 | 162.15 |
| 1,000 hot | 0.8.3 | 354 / 218 | 2,249 / 782 | 20,616 | 69.62 | 22.56 |
| 1,000 hot | 0.9.0 candidate | 1,000 / 1,000 | 9,000 / 0 | 6,185 | 125.37 | 57.28 |
| 1,000 spread | 0.8.3 | 821 / 636 | 6,404 / 364 | 28,691 | 32.44 | 151.04 |
| 1,000 spread | 0.9.0 candidate | 1,000 / 1,000 | 9,000 / 0 | 17,405 | 67.65 | 108.01 |

The three incomplete released cohorts recorded terminal `ECONNREFUSED` before
send. All four candidate cohorts finished every expected RPC. The workload is
closed-loop, so agents that fail early stop offering later RPCs. The rates show
successful calls over each measured ordinary-RPC window. The released 500-agent
spread case completed the same workflow at a higher rate in its run.

### Startup and ordinary latency

First and last assignment times are measured from the common start signal after
readiness. The seeded boot column measures the preceding daemon restart. For
example, the first and last assignments in the 1,000-agent hot candidate case
arrived 3.04 s and 15.17 s after daemon launch.

| Cohort | Executable | Seeded boot (ms) | First / last assignment (s) | Assignment p95 / p99 (s) | Ordinary mean / p50 / p95 / p99 (s) |
| --- | --- | ---: | ---: | ---: | ---: |
| 500 hot | 0.8.3 | 337.9 | 2.84 / 24.78 | 22.84 / 24.08 | 2.53 / 1.23 / 9.46 / 14.46 |
| 500 hot | 0.9.0 candidate | 491.8 | 7.12 / 26.05 | 20.89 / 21.69 | 9.37 / 9.47 / 14.50 / 16.61 |
| 500 spread | 0.8.3 | 141.2 | 0.30 / 3.88 | 2.34 / 3.82 | 0.32 / 0.29 / 0.64 / 1.73 |
| 500 spread | 0.9.0 candidate | 352.9 | 1.19 / 6.29 | 4.58 / 4.71 | 2.21 / 2.17 / 3.18 / 3.98 |
| 1,000 hot | 0.8.3 | 340.2 | 0.94 / 42.69 | 36.49 / 41.42 | 6.45 / 4.36 / 22.26 / 32.26 |
| 1,000 hot | 0.9.0 candidate | 381.4 | 2.66 / 14.79 | 13.18 / 13.76 | 14.79 / 12.38 / 35.13 / 36.71 |
| 1,000 spread | 0.8.3 | 250.0 | 0.44 / 26.48 | 16.77 / 23.79 | 2.23 / 1.02 / 9.57 / 13.24 |
| 1,000 spread | 0.9.0 candidate | 1090.4 | 2.35 / 18.71 | 14.35 / 14.81 | 7.34 / 7.42 / 11.49 / 13.65 |

### Candidate queue, memory, and retry measurements

The sampler reported zero daemon admission refusals in each candidate case.
Connection peaks include the sampler. Queue age and RSS are sampled high-water
values. The sampler makes independent requests with a 500 ms deadline and no
retries. Missed samples do not enter the workload's RPC counts.

| Cohort | Peak connections | Peak queued | Oldest queue (s) | Peak daemon RSS (MiB) | Max attempts on one RPC | Max retry sleep (s) | Load samples / missed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 500 hot | 501 | 499 | 13.94 | 164.7 | 10 | 4.21 | 449 / 71 |
| 500 spread | 501 | 499 | 2.83 | 119.5 | 9 | 3.18 | 159 / 18 |
| 1,000 hot | 1,002 | 999 | 37.13 | 274.1 | 7 | 1.80 | 883 / 33 |
| 1,000 spread | 1,001 | 999 | 9.19 | 200.6 | 14 | 7.31 | 382 / 144 |

### Per-method latency tails

Each cell gives p95 / p99 elapsed seconds for successful calls. Context and
progress each contribute three successful observations per completed agent.
Register, claim, and finish each contribute one in the completed cases.

| Cohort | Executable | Register | Claim next | Context | Progress | Finish |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 500 hot | 0.8.3 | 16.34 / 18.99 | 13.59 / 17.97 | 12.42 / 15.53 | 5.76 / 6.64 | 3.06 / 3.20 |
| 500 hot | 0.9.0 candidate | 7.48 / 7.76 | 13.38 / 13.91 | 15.87 / 17.04 | 13.72 / 15.96 | 12.75 / 12.89 |
| 500 spread | 0.8.3 | 1.93 / 3.59 | 0.39 / 0.40 | 1.08 / 1.93 | 0.34 / 0.39 | 0.34 / 0.53 |
| 500 spread | 0.9.0 candidate | 1.77 / 1.85 | 2.79 / 2.83 | 3.21 / 3.98 | 3.24 / 4.00 | 2.44 / 2.64 |
| 1,000 hot | 0.8.3 | 14.28 / 17.33 | 21.41 / 24.19 | 29.70 / 35.34 | 8.41 / 21.60 | 4.60 / 6.40 |
| 1,000 hot | 0.9.0 candidate | 4.51 / 4.71 | 8.63 / 9.02 | 20.61 / 25.77 | 35.76 / 37.21 | 35.60 / 36.48 |
| 1,000 spread | 0.8.3 | 12.30 / 14.55 | 5.52 / 11.90 | 11.21 / 13.97 | 7.44 / 11.89 | 5.87 / 11.63 |
| 1,000 spread | 0.9.0 candidate | 5.26 / 5.53 | 9.06 / 9.24 | 10.90 / 11.95 | 12.30 / 14.41 | 5.74 / 6.00 |

## Parked observers and dependency fanout

The candidate used a 5-second settle interval and a 20-second server wait on
the same size fixture. Every wait frame was sent before the writer and every
observer received the exact revision committed by that writer. The daemon
reported zero refusals, and the writer and control read never retried.

| Observers | Peak parked | Peak connections | Exact wakes | Writer (ms) | Control read (ms) | Writer offer through all replies (ms) | Pre-send observer retries |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 0 | 1 | 0 | 10.44 | 10.31 | 11.10 | 0 |
| 500 | 500 | 501 | 500 | 13.75 | 13.74 | 150.31 | 330 |
| 1,000 | 1,000 | 1,003 | 1,000 | 120.93 | 120.84 | 515.13 | 2,786 |

The candidate released the exact 256-ticket ready set after the gate finished
in 22.40 ms. Traversing all newly ready tickets took 56.81 ms.

The released default run also tested 0, 63, 64, and 80 observers on 500 tickets
and 1,000 comments. With a 150 ms settle interval and a 3-second server wait,
writer latency was 3.40 ms, 2,121.63 ms, 3,886.61 ms, and 3,966.31 ms,
respectively. Of 64 observers, 57 received the writer's revision. Of 80, 45
received it. The released fanout made all 256 dependent tickets ready after the
prerequisite finished. That finish took 2.22 ms and full ready-set traversal took
27.70 ms.

## Profile and validation

A native sample on the released daemon with 63 waiting observers found 953
stack samples ending in SHA-256 during planning lineage computation. The
derived index computes each prefix digest as its audit entry is replayed and
seeks the requested revision range for later reads. In a release-base run with
only the lineage change, the 63-observer writer dropped from 2,121.63 ms to
37.04 ms. The shared 64-connection limit still delayed the 64- and 80-observer
writers in that build.

Under 1,000 agents in a single workspace, an intermediate build with admission
and lineage improvements assigned 390 agents and recorded 1,000 RPC timeouts.
The allocation profiler repeatedly found construction of the allocated-ticket
set inside candidate selection. Reusing one allocation capture for each claim
search allowed all 1,000 claims in the next build. That build recorded 33
progress timeouts before the run was stopped. A second sample showed ownership
validation filtering all attempts for every ticket. One ordered grouping of
active attempts removed that repeated scan. The ownership reference test checks
the same ticket and attempt order through active, ended, and replacement
attempts. A cross-version socket test checked the exact partial page and
terminal feed responses after reopening a released workspace, then advanced the
released terminal cursor to a candidate commit.

After the final 1,000-agent hot run, a fresh daemon reopened that exact registry
and answered initialize in 82.77 s. Paging through tickets at the recovered
workspace revision verified that all 1,000 expected ticket IDs were marked done
by 83.08 s from launch. The daemon had 274.6 MiB RSS after readback.

### Matched replay comparison

A separate comparison reopened a private copy of the same 6,094-transaction
workspace three times with each executable. Each series started a fresh process,
shut it down normally, reopened it, killed the process after readback, and
reopened it again. The host filesystem cache remained available. Readback
covered all 1,000 done tickets at the exact revision and the receipts from the
first and final transactions. Both executables returned identical ticket records,
receipt responses and request hashes, and the same durable head digest.

| Executable | Initialize (s), median and range | Through readback (s), median | RSS at readback (MiB), median |
| --- | ---: | ---: | ---: |
| Frozen candidate above | 18.41 (17.73–18.43) | 18.91 | 341.9 |
| Successor validation, `df55cf3282134211eb53bd7971ee6cc48303fc46114756b92104ba61cb0dd12b` | 7.01 (6.09–7.22) | 7.48 | 298.9 |

At transaction 3,000, both versions recovered the same 1,000 in-progress tickets
and exact first and last receipts for that prefix. The optimized version also
recovered that prefix after a hard kill. The integration suite forges a valid
digest chain in which an archived prerequisite temporarily breaks an unchanged
dependent and a later record repairs it. Startup quarantines the workspace at
the invalid intermediate transaction. The live archive operation also rejects
the dependency violation before publication.

The optimized executable also exported and restored the full fixture into a new
registry. Export finished in 5.21 s and restore in 21.63 s. The restored workspace
reopened in 6.79 s. A subsequent daemon start recovered the same durable head,
all 1,000 tickets and both saved receipts.

Private instrumented runs on the full fixture measured ordered planning replay
and receipt reconstruction at 17.40 s before the change and 5.49 s afterward.
Within replay, validation fell from 15.75 s to 4.24 s and the activity and lineage
index work took 0.80 s and 0.67 s. Durable record reading, hashing, and decoding
took 2.28 s and 3.30 s in those runs. Resource verification and canonical history
validation were under 0.01 s for this planning-only fixture.

Preparation and replay share successor validation. They recheck changed tickets
against an already validated predecessor and fall back to a full ticket and
hierarchy walk when earlier guarantees can change. The fallback covers removed
IDs, changed display-key bindings, changed scope or workflow metadata, changed
hierarchy policy or edges, and changes to a prerequisite's visibility or loss
of completed status. Replay still checks every transaction in order, including
its hash, typed events, receipt identity, and completion guards. An optional
disk snapshot would require trusted binding between its projection and the
journal prefix to safely skip replay. Establishing that binding would require
deriving the projection from the verified prefix or introducing an independent
trusted attestation. The optimization reuses the validated in-memory
predecessor within the existing durable format.

## Reproduction

Use an absolute path to each executable and a new output directory for each
invocation. Run the cases sequentially to avoid having the benchmark daemons
compete with each other.

```sh
# Set RELEASED and CANDIDATE to the executables shown above.
# Set RESULTS to an existing absolute results directory.
for cohort in 500 1000; do
  for topology in hot spread; do
    for variant in released candidate; do
      executable="$RELEASED"
      if [ "$variant" = candidate ]; then
        executable="$CANDIDATE"
      fi
      python3 bench/production_scale.py "$executable" \
        "$RESULTS/$variant-$cohort-$topology" \
        --clients "$cohort" --tickets "$cohort" --scenario "$topology" \
        --work-ms 1000 --rounds 3 --connect-retries 20 --rpc-timeout 120
    done
  done
done

python3 bench/production_scale.py "$RELEASED" "$RESULTS/released-default"
python3 bench/production_scale.py "$CANDIDATE" "$RESULTS/candidate-parked" \
  --scenario parked --wait-counts 0 500 1000 --wait-ms 20000 \
  --wait-settle-ms 5000 --connect-retries 20
python3 bench/production_scale.py "$CANDIDATE" "$RESULTS/candidate-fanout" \
  --scenario fanout --connect-retries 20
```

The harness writes `measurements.jsonl` for experiment results, `requests.jsonl`
for per-RPC timing, outcomes, and retries, and `daemon-load.jsonl` for sampled
load when the daemon supports it. It retains the isolated registries and daemon
logs. Exit status 1 indicates a failed scenario check, including incomplete
cohorts in the released baseline. The absolute request counts and measurements
remain in the output files.

To repeat the post-load readback, point `workgraph serve` at
`$RESULTS/candidate-1000-hot/hot/registry` and a fresh Unix socket path. Measure
readiness from process launch through the first successful `initialize`. Call
`ticket.list` in `team-0` with `status=done`, `limit=50`, and `offset=0`.
Follow each `next_offset`, guarding subsequent pages with the first capture's
`at_revision`. Check that the pages contain exactly the IDs from `t-0000`
through `t-0999`, all with status `done`.
