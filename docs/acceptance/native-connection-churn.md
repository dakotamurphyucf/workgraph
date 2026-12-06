# Native RPC connection churn under bursts

The warm 256-slot reuse pool reduced accepted sockets from 1,500 to 256 per
trial. The macOS tail improved in the warm comparison, while staggering with
reuse increased Linux p95 from 286–903 ms to 2,878–3,924 ms. Retain the
prototype as an experiment. For bursty native clients, the bounded fresh
control shows what pacing can achieve with the existing transport.

## Workload and measurement

The experiment used the same native Unix-domain socket on each host, with 1,000
seeded planning tickets and two comments per ticket. Each trial offered three
waves of 500 RPCs at six-second intervals. Synchronized waves offered all 500
requests at once. The staggered schedule spread each wave over one second. Both
schedules offered exactly the same method mix and averaged 83.3 scheduled RPCs
per second over each six-second period. Each wave contained 125 each of
`ticket.context`, `ticket.list`, `search.query`, and durable `comment.add`.

Fresh clients opened a socket for every request. The bounded fresh control used
a 256-slot FIFO client queue and opened a socket for every request. The opt-in
client used the same queue and opened a session lazily on each slot. It sent one
request at a time per session and verified every returned request ID. Connect
retries occur before sending an application frame. Any failure after sending that frame ends the sample and records the failure. Each successful
trial checked the reply contents and all 375 contiguous durable write revisions.

Latency starts at the scheduled arrival, so a busy client, the pool, and connect
retries all count. Time after send can include server acceptance, admission,
execution, and response delivery. All times are host-local measurements. Two
trials of each cell ran in reversed order. Linux used the ARM64 Debian 12
Docker VM on the M1 Max macOS host, with its own overlayfs. The macOS and Linux matrices overlapped on that physical machine. Linux
qualification compilation also ran during the warm measurement window. Reported
ranges are repeat-to-repeat observations from these conditions.

## Fresh socket results

End-to-end times are in milliseconds. Ranges span two trials per cell.
Each fresh trial accepted 1,500 sockets and verified all 1,500 requests.

| Platform | Client | Arrivals | p95 | p99 | Connect retries per trial |
| --- | --- | --- | ---: | ---: | ---: |
| macOS | Fresh | Synchronized | 497–523 | 524–565 | 404–614 |
| macOS | Fresh | Staggered | 2.5–956 | 11–1,011 | 0–916 |
| macOS | Fresh, 256 slots | Synchronized | 580–631 | 661–713 | 215–247 |
| macOS | Fresh, 256 slots | Staggered | 3.3–3.4 | 17–27 | 0 |
| Linux | Fresh | Synchronized | 2,260–2,331 | 2,591–2,798 | 0 |
| Linux | Fresh | Staggered | 59–1,377 | 68–1,810 | 0 |
| Linux | Fresh, 256 slots | Synchronized | 1,685–1,715 | 2,050–2,651 | 0 |
| Linux | Fresh, 256 slots | Staggered | 20–1,464 | 23–1,619 | 0 |

The bounded staggered control was the most consistent macOS fresh-socket cell.
Unbounded staggering also produced a repeat with 916 retries and p95 of 956 ms.
On Linux the synchronized fresh client spent 2,237–2,309 ms at p95 after send,
with zero connect retries. Socket setup alone could account for little of that
tail, and the staggered p95 varied with time after send.

The initial reuse prototype's five-second input deadline was shorter than the
six-second gap between wave starts. Sessions expired between waves and the
client sometimes attempted to use a retiring socket. The synchronized trials
recorded five macOS resets in one repeat and seven and three Linux resets. Each
of those three trials verified 374 of the expected 375 write acknowledgements.
All 6,000 staggered requests in the short-idle trial succeeded, with 291–768
accepted sockets per trial across the two hosts. These runs motivated a longer
input deadline and earlier proactive retirement in the warm-pool client.

A separate Linux overload pilot at 1,000 requests per wave, four waves 1.5 seconds
apart, preceded the matched matrix and used a freshly restarted daemon. The
first wave drained in 16.9 seconds. The pilot observed 1,692 successes, 1,806
workspace-admission refusals, and 502 resets. It demonstrates how overlapping
waves can overwhelm the shared 1,024-operation bound under that load.

## Warm pool compared with bounded fresh sockets

The paired repeat used the 15-second input deadline, with the client retiring
sockets at 80% of that bound. All 24,000 requests and every expected durable
revision passed across the two platforms. Every bounded fresh trial accepted
1,500 native sockets. Every reuse trial accepted 256, including setup in the
first wave. Times are in milliseconds.

| Platform | Arrivals | Fresh p95 | Reuse p95 | Fresh p99 | Reuse p99 | Fresh retries | Reuse retries |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS | Synchronized | 900–3,040 | 631–785 | 1,010–3,426 | 710–996 | 16–579 | 37–134 |
| macOS | Staggered | 464–2,843 | 39–104 | 515–2,871 | 54–141 | 0–267 | 0 |
| Linux | Synchronized | 1,866–1,962 | 1,767–2,177 | 2,267–2,440 | 2,303–2,451 | 0 | 0 |
| Linux | Staggered | 286–903 | 2,878–3,924 | 317–1,142 | 3,293–3,995 | 0 | 0 |

The staggered Linux reuse runs spent 2,862–3,898 ms at p95 after send, with
zero connect retries and sub-millisecond p95 pool wait. Reuse clearly reduced
socket churn, but the two hosts differed in how long the resulting work waited
after send. Across the initial and warm matrices, macOS bounded-fresh staggered
p95 ran from 3 ms to 2.8 s. Those repeats show why a production decision needs
more than counting connections or selecting the fastest trial.

## Prototype behavior

The experiment recognizes `workgraph.transport.reuse` only as the first framed
request on a socket, with an empty or omitted `params` object. It carries the
current application envelope and receives a response with the frame-count and
idle-timeout bounds. Ordinary RPCs then use their existing validation, admission,
dispatch, receipt and response paths. A session accepts up to 32 requests and
accounts for each input frame until its response attempt finishes. The warm
prototype gives each incoming frame 15 seconds, including time to read its header
and body. It closes on expiry, malformed input, or disconnect. The client retires a session ahead of
the advertised input deadline and does not send observer calls over these
sockets. Existing clients still see one response and EOF, and existing parked
observers retain their disconnect and shutdown behavior.

The experimental budget is 256 sessions. A product transport would need to
preserve fresh request headroom when the observer limit is full, since 256 reuse
sessions and 1,024 observers could occupy all 1,280 connections. A supported
client would also need recovery rules for a lost application response and a
negotiation fallback before it sends any application request. This experiment
uses the existing mutation identities and leaves write recovery to their
existing contract.

## Socket checks

On both hosts, the probe confirmed legacy EOF after one response, empty
first-frame negotiation, refusal of nested or malformed requests, refusal of the
three observer methods on reuse sockets, closure after 32 requests, admission
refusal at 256 sessions, and release of frame bytes while sessions waited idle.
It also checked deadline closure, return of session capacity, and shutdown after
an opt-in response. The existing service and request-wait socket tests passed
against the experiment on both hosts.

## Reproduce

Use a new absolute destination for each run. A stock daemon supports the first
and second commands. To reproduce the paired comparison, build the experimental
daemon separately at `ae5a27c` and apply the prototype patch from `bench/experiments/native_connection_reuse.patch` in the source checkout.

```sh
native_patch="$PWD/bench/experiments/native_connection_reuse.patch"
git worktree add --detach /absolute/native-experiment ae5a27c
git -C /absolute/native-experiment apply --check --unidiff-zero "$native_patch"
git -C /absolute/native-experiment apply --unidiff-zero "$native_patch"
(cd /absolute/native-experiment && ./dev build bin/main.exe)
native_executable=/absolute/native-experiment/_build/default/bin/main.exe

python3 bench/native_connection_reuse.py "$native_executable" /absolute/sync-fresh --mode fresh
python3 bench/native_connection_reuse.py "$native_executable" /absolute/stagger-bounded \
  --mode fresh-bounded --stagger-ms 1000
python3 bench/native_connection_reuse.py "$native_executable" /absolute/sync-reuse --mode reuse
```

The runner records executable hashes, per-request timings,
connection attempts, and receipt checks. Change `--stagger-ms` between 0 and
1,000 for each of the three connection modes. See [Where slow planning requests
spend their time](request-tail-attribution.md) for the preceding attribution of
serialized planning waits and retries.
