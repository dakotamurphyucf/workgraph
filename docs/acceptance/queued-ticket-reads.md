# Prefer an old ticket read during a slow planning commit

A native daemon can serve one already-waiting ticket read while a planning
write is still syncing to disk. Enable it when ticket read tails matter on
a write-heavy workspace, and compare it with the default on the intended host.

```sh
workgraph serve "$REGISTRY" "$SOCKET" --promote-waiting-reads
```

Use absolute paths for the registry directory and socket. The ordinary
`workgraph serve "$REGISTRY" "$SOCKET"` keeps queued requests in FIFO order.
Both modes can already answer eligible new arrivals during a commit. This
option affects ticket context and ticket list requests that missed that window.

Only a ticket read at least 100 ms old qualifies. After sending the write to
the storage worker, the service races its completion against a 2 ms timer when
a qualifying read is waiting. A completed write resumes immediately. If the
commit is still pending, the service may run the oldest eligible read on its
main domain against the published state. Other queued work then proceeds in
order. The service checks for a pending workspace lifecycle change both before
and after waiting. Pending close, open, restore and registration changes retain
their ordering. Each read resolves once and has the ordinary admission and
revision checks. A read started after a successful acknowledgement sees that
revision or a newer one in the same workspace generation.

## Mixed workload

The workload from [request tail attribution](request-tail-attribution.md)
seeded 1,000 tickets and 2,000 comments. Each client used one fresh connection
per RPC and issued four requests. The mix was one quarter each ticket context,
ticket list, planning search and durable comment addition. We compared the
parent daemon with a diagnostic build using the selected scheduling policy
and the empty-resource search worker skip. At each concurrency we ran baseline,
candidate, candidate, baseline. All 48,000 requests in the selected-policy
comparison succeeded across the two platforms, with exact write revision
coverage. Linux ran in a Debian 12 ARM64 VM with overlayfs. The M1 Max host
also ran other work and trial times varied.

| System and clients | Ticket p95, baseline → candidate | Ticket p99, baseline → candidate | Write p95, baseline → candidate | Search p95, baseline → candidate |
| --- | ---: | ---: | ---: | ---: |
| Linux 500, A | 911 → 283 ms | 1,032 → 288 ms | 1,005 → 843 ms | 1,008 → 842 ms |
| Linux 500, B | 858 → 293 ms | 954 → 297 ms | 978 → 918 ms | 978 → 918 ms |
| Linux 1,000, A | 5,560 → 4,166 ms | 5,627 → 4,908 ms | 5,436 → 4,954 ms | 5,438 → 4,955 ms |
| Linux 1,000, B | 1,741 → 495 ms | 1,784 → 497 ms | 1,778 → 1,671 ms | 1,780 → 1,671 ms |
| macOS 500, A | 1,723 → 1,510 ms | 2,371 → 2,196 ms | 2,221 → 2,888 ms | 1,903 → 2,836 ms |
| macOS 500, B | 609 → 881 ms | 690 → 983 ms | 612 → 956 ms | 612 → 942 ms |
| macOS 1,000, A | 1,109 → 1,274 ms | 1,877 → 1,853 ms | 1,580 → 1,745 ms | 1,625 → 1,739 ms |
| macOS 1,000, B | 1,141 → 1,424 ms | 1,850 → 1,800 ms | 1,660 → 1,654 ms | 1,646 → 1,685 ms |

The Linux ticket p95 fell in both pairs at both concurrency levels. On macOS
the 1,000-client ticket p95 rose in both trials and transient connection retries
increased from 2,262/2,353 to 3,013/3,060. These results motivate an opt-in
switch. Tail latency on a particular host still depends on its storage and
connection handling. The comparison measures both included changes and does
not isolate the exact contribution of either one.

Other prototypes admitted four queued reads immediately, admitted one old read
without waiting for disk, or shared a four-read budget with new arrivals.
Admitting four immediately increased macOS 1,000-client ticket p95 from
1,076/1,510 to 1,771/1,653 ms. The age-only prototype lowered Linux ticket p95
but increased 1,000-client write p95 in both trials. The shared budget also
increased ticket p95 in a 1,000-client macOS pair.

## Ordering qualification

The Linux socket regression parks two successive real commits. During the
first, a queued workspace operation forces two ticket reads into FIFO behind
a second writer. With promotion enabled, the oldest reader gets revision 2
while the second writer is still parked. The other reader waits for revision
3. With default scheduling both readers see revision 3. The remaining
commit-boundary cases cover an uncertain sync, exact retries, close/reopen,
and publication before acknowledgement.
