# Grouped planning publication under load

These measurements used the earlier file-per-transaction planning store. For the
current one-sync format and its measurements, see the [planning journal qualification](planning-journal.md).

Grouped publication was opt-in in the measured build. The current daemon groups queued planning writes by default. The reviewed build shortened both
1,000-agent synchronized workflows on each host. macOS elapsed fell from
22.01 and 10.32 seconds to 6.45 and 6.34 seconds. Linux elapsed fell from
39.69 and 42.49 seconds to 9.04 and 8.57 seconds. Grouped macOS trials used
more pre-send connection retries. Linux ticket-context p95 rose even as
its p99 fell.

The earlier repeated matrix shortened all four synchronized 500-agent
workflows, by about 20–23% on macOS and 62–84% in the Linux VM. At 1,000
simultaneous agents the macOS workflows took about 26% longer in both
earlier pairs and Linux elapsed time moved in opposite directions. Mixed
workloads also differed by host and concurrency.

A five-second launch spread eliminated pre-send retries for both 1,000-agent
macOS default trials, compared with 565–581 retries in the synchronized
trials. The grouped staggered runs on that host recorded 0 and 5,088 retries.
Both 1,000-agent staggered Linux workflows finished in about 10 seconds with
grouping, versus about 44–45 seconds with singleton publication. All Linux
trials recorded zero pre-send retries, so those elapsed differences reflect
work after connection as well as the scheduled launches.

Use `workgraph serve "$REGISTRY" "$SOCKET" --group-planning-writes` with
absolute paths to enable grouped publication. The build measured below published up to
16 consecutive eligible writes already queued for a workspace using one HEAD
replacement. The format-8 journal raises the limit to 64. The group retains a 4 MiB bound on encoded transaction bytes.
Each committed request keeps its own revision, result, receipt and mutation
identity. The default publishes writes one at a time.
[Eligible methods](../../skills/workgraph/references/administration.md#group-queued-planning-writes)

Use `transaction.apply` when one caller wants related changes to succeed
together under one revision and one receipt.
[Transaction contract](../../skills/workgraph/references/api/transaction.apply.md)
[Caller-owned batching measurements](transaction-batching.md)

## Matched workloads

In the repeated matrix, the same pre-review native executable served both
modes on each platform, in default, grouped, grouped, default order at each
concurrency. Each trial used a fresh workspace with 1,000 tickets and 2,000
comments and one Unix socket connection per RPC. The client retried transient
pre-send connection failures up to 20
times within a 120-second RPC deadline. Queued ticket-read promotion was off
throughout. macOS and Linux workloads ran sequentially on the shared M1 Max
host with 32 GiB of memory. The daemon requested a socket backlog of 1,280.
macOS 14.5 used APFS, Python 3.14.2 and an OS backlog limit of 128. Debian 12
ARM64 used Docker Desktop's Linux VM with overlayfs, Python 3.11.2, an OS
backlog limit of 4,096, ten visible vCPUs, a three-CPU quota and a 4 GiB
container memory limit. Background activity varied on the host.

The hot workflow registered and claimed work under distinct actors, then
read context and recorded progress three times before finishing each ticket.
Each round included 0.5–1.5 seconds of simulated work, with the same per-agent
timing in every run. The harness checked unique assignments, every finish and
every expected RPC. Workflow elapsed time includes simulated work and any
launch delay. Hot starts were simultaneous. Staggered trials spread the
same starts evenly across five seconds and measured elapsed time from the
first launch.

The mixed workload sent equal numbers of ticket context, ticket list, search
and durable comment writes. The 500- and 1,000-client trials used four requests
per client. The solitary trial built 100 observations for each method from 400
requests with one in flight at a time. The mixed harness checked the exact
span of acknowledged write revisions against the final workspace head. All
latencies are end to end, including connect attempts and retry delay.
Setup and readback are outside the reported elapsed time. Per-method cells
give p95/p99 in milliseconds and show default → grouped. Reported solitary
workflow tails describe only one observation for register, claim, and finish
and three each for context and progress, so use the solitary mixed trials for
tail comparisons.

## Repeated run results

All 64 trials completed their 267,272 timed requests. Each hot and staggered
workflow finished every assigned ticket. All 12,800 timed mixed writes
acknowledged contiguous revisions. The 1,000-agent synchronized Linux
context p95 rose from 4.94 and 4.60 ms to 2,321 and 1,595 ms. macOS 1,000-agent
context p95 fell in both pairs while context p99 rose in both. These changes
matter even where batching improves a workflow's elapsed time or assignment.

Grouped mixed elapsed fell in all four macOS pairs at 500 and 1,000 clients.
Linux 500 moved in opposite directions and Linux 1,000 took 3–8% longer.
Linux 1,000 comment p95 also rose from 1,651 and 1,644 ms to 1,774 and 1,791 ms.
The solitary mixed trials varied across pairs on both platforms.

| Pre-review executable | SHA-256 |
| --- | --- |
| macOS ARM64 | `5d3d7127a553e13c3c1329afce9a4e5996a918aee9df45465a6fb3292025609f` |
| Linux ARM64 | `1b31029c2a83eb5f11a302da2b55160a912ed06da6935b8cff7ab551f891301d` |

### Hot workflow

| System, clients and pair | Elapsed (s) | Last assignment (s) | Register | Claim | Context | Progress | Finish | Retries |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 1 A | 2.560 → 2.591 | 0.008 → 0.012 | 2.51/2.51 → 4.42/4.42 | 3.70/3.70 → 4.45/4.45 | 14.8/14.8 → 18.7/18.7 | 7.27/7.27 → 16.2/16.2 | 10.1/10.1 → 10.9/10.9 | 0 → 0 |
| macOS, 1 B | 2.572 → 2.599 | 0.017 → 0.011 | 9.98/9.98 → 4.60/4.60 | 6.46/6.46 → 3.91/3.91 | 10.7/10.7 → 16.5/16.5 | 6.92/6.92 → 14.6/14.6 | 4.02/4.02 → 17.5/17.5 | 0 → 0 |
| macOS, 500 A | 5.234 → 4.034 | 1.351 → 0.513 | 651/680 → 248/256 | 686/694 → 253/258 | 9.25/245 → 14.6/22.2 | 345/376 → 23.8/30.5 | 364/395 → 28.1/32.2 | 113 → 118 |
| macOS, 500 B | 6.809 → 5.472 | 1.397 → 0.557 | 768/802 → 274/282 | 782/783 → 280/288 | 1,248/1,652 → 807/891 | 1,252/1,407 → 277/782 | 250/252 → 92.4/270 | 1,263 → 1,700 |
| macOS, 1,000 A | 11.296 → 14.250 | 2.984 → 3.170 | 1,369/1,437 → 1,310/1,432 | 1,548/1,564 → 1,631/1,687 | 1,264/1,443 → 830/2,223 | 1,454/1,501 → 2,422/2,552 | 1,444/1,466 → 1,822/1,916 | 581 → 2,514 |
| macOS, 1,000 B | 9.234 → 11.656 | 2.902 → 3.843 | 1,243/1,301 → 1,120/1,164 | 1,562/1,570 → 2,608/2,650 | 651/1,019 → 233/2,306 | 1,046/1,079 → 2,516/2,546 | 1,066/1,081 → 449/454 | 565 → 1,412 |
| Linux, 1 A | 2.557 → 2.573 | 0.008 → 0.010 | 4.46/4.46 → 4.89/4.89 | 3.66/3.66 → 4.79/4.79 | 8.20/8.20 → 11.0/11.0 | 6.44/6.44 → 19.7/19.7 | 3.92/3.92 → 8.39/8.39 | 0 → 0 |
| Linux, 1 B | 2.584 → 2.592 | 0.016 → 0.017 | 8.19/8.19 → 9.50/9.50 | 7.39/7.39 → 6.95/6.95 | 9.46/9.46 → 11.5/11.5 | 8.82/8.82 → 9.06/9.06 | 8.99/8.99 → 8.40/8.40 | 0 → 0 |
| Linux, 500 A | 14.033 → 5.295 | 4.878 → 1.395 | 2,328/2,476 → 698/719 | 2,471/2,477 → 670/673 | 4.52/1,321 → 8.35/11.4 | 1,809/1,987 → 338/355 | 1,989/1,998 → 354/355 | 0 → 0 |
| Linux, 500 B | 31.871 → 5.177 | 4.326 → 1.357 | 2,017/2,098 → 655/674 | 2,181/2,193 → 674/677 | 19.5/6,714 → 13.3/35.7 | 6,964/7,873 → 293/309 | 8,273/8,317 → 309/314 | 0 → 0 |
| Linux, 1,000 A | 25.990 → 29.577 | 8.573 → 2.932 | 4,050/4,214 → 1,315/1,359 | 4,301/4,305 → 1,537/1,558 | 4.94/3,391 → 2,321/5,740 | 3,683/4,063 → 13,067/13,237 | 4,125/4,130 → 3,231/5,620 | 0 → 0 |
| Linux, 1,000 B | 35.941 → 15.202 | 11.249 → 4.346 | 6,499/6,657 → 1,458/1,508 | 6,573/6,579 → 2,924/2,939 | 4.60/3,602 → 1,595/1,718 | 5,547/6,468 → 2,264/2,386 | 7,684/7,717 → 2,125/2,260 | 0 → 0 |

### Staggered workflow

| System, clients and pair | Elapsed (s) | Last assignment (s) | Register | Claim | Context | Progress | Finish | Retries |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 500 A | 8.436 → 8.425 | 5.007 → 5.005 | 5.92/13.7 → 4.87/8.48 | 5.42/9.05 → 4.53/5.68 | 3.28/4.59 → 3.32/4.91 | 5.25/9.50 → 4.51/7.08 | 5.98/10.4 → 4.82/6.03 | 0 → 0 |
| macOS, 500 B | 10.513 → 8.426 | 5.047 → 5.005 | 626/774 → 5.02/14.8 | 246/771 → 4.74/5.81 | 1,149/1,750 → 3.50/4.96 | 1,112/1,587 → 5.29/16.6 | 261/425 → 5.07/7.97 | 867 → 0 |
| macOS, 1,000 A | 10.120 → 17.867 | 6.384 → 12.530 | 636/668 → 4,904/5,771 | 667/702 → 2,908/5,377 | 86.6/602 → 2,537/3,478 | 663/701 → 2,864/5,298 | 665/700 → 2,761/4,358 | 0 → 5,088 |
| macOS, 1,000 B | 10.883 → 14.849 | 6.942 → 10.296 | 1,029/1,047 → 2,391/2,518 | 1,032/1,051 → 2,750/2,786 | 95.4/885 → 21.6/47.3 | 1,024/1,046 → 2,805/2,842 | 1,018/1,048 → 2,778/2,832 | 0 → 0 |
| Linux, 500 A | 15.319 → 8.503 | 8.591 → 5.055 | 1,769/1,778 → 27.4/37.9 | 1,874/1,888 → 28.2/39.5 | 4.12/17.4 → 4.96/8.96 | 1,854/1,878 → 27.2/39.7 | 1,728/1,866 → 28.7/39.7 | 0 → 0 |
| Linux, 500 B | 13.237 → 12.453 | 8.017 → 5.937 | 1,467/1,513 → 899/1,000 | 1,580/1,599 → 550/724 | 3.88/425 → 368/737 | 1,568/1,596 → 968/1,369 | 1,564/1,598 → 1,587/1,604 | 0 → 0 |
| Linux, 1,000 A | 44.185 → 9.963 | 29.997 → 6.234 | 13,610/14,153 → 653/675 | 16,922/17,304 → 659/683 | 7.91/3,934 → 7.49/23.4 | 15,661/16,905 → 653/680 | 3,247/4,981 → 655/681 | 0 → 0 |
| Linux, 1,000 B | 44.846 → 10.025 | 17.724 → 6.409 | 3,565/3,701 → 727/743 | 7,200/8,638 → 730/748 | 11.6/10,327 → 8.23/20.8 | 14,503/14,712 → 727/744 | 14,293/14,668 → 722/746 | 0 → 0 |

### Mixed requests

| System, clients and pair | Elapsed (s) | Context | List | Search | Comment | Retries |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 1 A | 2.317 → 1.822 | 7.72/8.74 → 5.86/7.93 | 5.56/8.28 → 4.93/8.75 | 8.00/9.23 → 6.48/7.59 | 23.6/32.3 → 17.6/22.9 | 0 → 0 |
| macOS, 1 B | 0.524 → 1.894 | 1.71/2.19 → 6.47/8.79 | 0.85/1.34 → 4.71/7.71 | 2.04/2.41 → 7.86/8.90 | 2.02/2.24 → 16.6/21.5 | 0 → 0 |
| macOS, 500 A | 1.923 → 1.790 | 589/920 → 567/860 | 591/934 → 579/896 | 612/985 → 578/883 | 593/961 → 498/868 | 510 → 711 |
| macOS, 500 B | 1.942 → 1.746 | 558/863 → 489/854 | 567/838 → 488/851 | 633/947 → 608/884 | 563/937 → 493/888 | 458 → 528 |
| macOS, 1,000 A | 4.989 → 3.758 | 1,584/2,245 → 1,475/2,365 | 1,621/2,792 → 1,524/2,270 | 2,299/3,031 → 2,106/2,481 | 2,352/3,029 → 1,612/2,493 | 3,099 → 3,132 |
| macOS, 1,000 B | 3.773 → 3.500 | 1,508/2,370 → 1,553/2,385 | 1,525/2,422 → 1,525/2,391 | 1,604/2,515 → 2,068/2,495 | 1,603/2,467 → 1,521/2,490 | 2,919 → 3,260 |
| Linux, 1 A | 2.572 → 2.416 | 4.89/5.53 → 4.33/5.01 | 3.13/4.26 → 2.98/3.58 | 5.86/6.76 → 5.70/7.05 | 24.4/26.0 → 20.5/38.9 | 0 → 0 |
| Linux, 1 B | 0.857 → 2.674 | 1.92/2.34 → 5.32/6.25 | 0.91/1.32 → 3.44/3.77 | 2.49/2.78 → 5.77/7.05 | 5.99/6.87 → 29.0/37.6 | 0 → 0 |
| Linux, 500 A | 11.327 → 4.357 | 3,287/3,470 → 1,697/1,852 | 3,375/3,481 → 1,575/1,935 | 3,437/3,566 → 1,828/1,935 | 3,437/3,566 → 1,828/1,942 | 0 → 0 |
| Linux, 500 B | 3.002 → 3.059 | 276/289 → 274/285 | 276/288 → 274/285 | 804/813 → 827/837 | 804/813 → 827/838 | 0 → 0 |
| Linux, 1,000 A | 6.400 → 6.572 | 512/528 → 533/562 | 513/536 → 533/566 | 1,651/1,660 → 1,773/1,789 | 1,651/1,661 → 1,774/1,790 | 0 → 0 |
| Linux, 1,000 B | 6.347 → 6.825 | 506/521 → 523/550 | 506/537 → 523/556 | 1,644/1,660 → 1,791/1,799 | 1,644/1,660 → 1,791/1,799 | 0 → 0 |

## Reviewed build with grouping on and off

The reviewed `88e7bf4` build preserves the singleton storage guard order and
retains fewer intermediate planning states during grouped preparation. The
comparison used two counterbalanced pairs at 1,000 synchronized workflow
clients and one pair at 500 mixed clients per platform. All 80,000 timed
requests succeeded. This comparison kept the same fixtures and timing
parameters as the earlier matrix.

Both 500-client mixed elapsed times improved. In the 1,000-agent workflow
macOS context p95 fell in both pairs and context p99 moved in opposite
directions. Linux context p95 rose from 7.36 and 6.69 ms to 65.6 and 146 ms,
while p99 fell from 3,798 and 3,432 ms to 74.7 and 160 ms. The earlier matrix
and reviewed runs show how much the whole workflow and individual tails can
vary. Every Linux reviewed trial had zero pre-send retries.

| Reviewed executable | SHA-256 |
| --- | --- |
| macOS ARM64 | `6e08c81472c69fd53039f9548134e7a15203c9692553032bfda3e6b6a3bb5a2b` |
| Linux ARM64 | `3239b418169870d5c45df789e94cb6b27ee609f219560773941ef908f5d97190` |

### Hot workflow

| System, clients and pair | Elapsed (s) | Last assignment (s) | Register | Claim | Context | Progress | Finish | Retries |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 1,000 A | 22.010 → 6.454 | 11.266 → 1.133 | 4,449/4,530 → 594/616 | 6,442/6,681 → 562/567 | 982/5,611 → 471/1,563 | 6,079/6,361 → 128/504 | 1,279/1,296 → 822/1,514 | 1,713 → 4,236 |
| macOS, 1,000 B | 10.325 → 6.338 | 3.433 → 1.013 | 1,212/1,289 → 515/539 | 2,147/2,153 → 496/499 | 786/997 → 467/1,353 | 1,209/1,443 → 151/781 | 1,218/1,228 → 851/1,556 | 594 → 4,582 |
| Linux, 1,000 A | 39.690 → 9.036 | 22.630 → 2.943 | 9,002/9,300 → 1,316/1,358 | 13,535/13,617 → 1,542/1,562 | 7.36/3,798 → 65.6/74.7 | 10,971/12,119 → 1,094/1,131 | 4,319/4,325 → 1,132/1,137 | 0 → 0 |
| Linux, 1,000 B | 42.487 → 8.566 | 24.041 → 2.754 | 9,259/9,647 → 1,275/1,312 | 15,135/15,213 → 1,404/1,420 | 6.69/3,432 → 146/160 | 11,440/12,872 → 898/953 | 5,394/5,473 → 970/989 | 0 → 0 |

### Mixed requests

| System, clients and pair | Elapsed (s) | Context | List | Search | Comment | Retries |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 500 A | 1.850 → 1.753 | 490/763 → 461/579 | 493/890 → 494/852 | 618/1,150 → 610/1,121 | 493/1,201 → 465/1,102 | 509 → 541 |
| Linux, 500 A | 3.411 → 3.041 | 299/307 → 272/285 | 299/849 → 272/286 | 1,080/1,111 → 830/835 | 1,081/1,112 → 830/835 | 0 → 0 |

## Reviewed build with grouping off

With grouping disabled in both executables, the reviewed `88e7bf4` build
ran the same mixed workload against `60a0c38` in four trials at each
concurrency. The order was prior, reviewed, reviewed, prior. All 19,200 timed
requests succeeded across both platforms. Each cell shows prior → reviewed.
At 500 clients the Linux reviewed build took 3–4% longer in both pairs,
and comment p95 rose 5–7%. The macOS 500-client elapsed and comment tails
fell in both pairs while connection retries also fell. In solitary macOS
trials, comment p95 rose by about 0.2 and 1.0 ms. Solitary Linux comment p95
stayed near 6 ms.

| System, clients and pair | Elapsed (s) | Context | List | Search | Comment | Retries |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| macOS, 1 A | 0.585 → 0.559 | 1.91/2.14 → 1.73/2.06 | 0.86/1.02 → 0.90/0.99 | 2.16/2.29 → 2.18/2.48 | 2.41/3.47 → 2.62/5.82 | 0 → 0 |
| macOS, 1 B | 0.530 → 0.567 | 1.64/2.08 → 1.69/2.08 | 0.78/1.10 → 0.89/1.29 | 2.01/2.33 → 2.02/2.41 | 2.31/2.68 → 3.29/4.82 | 0 → 0 |
| macOS, 500 A | 1.995 → 1.835 | 713/1,064 → 504/857 | 712/1,083 → 520/870 | 789/1,097 → 621/896 | 712/1,049 → 506/866 | 653 → 588 |
| macOS, 500 B | 5.218 → 1.958 | 1,425/2,021 → 546/912 | 1,443/1,871 → 554/927 | 1,943/2,267 → 675/933 | 1,996/2,281 → 548/931 | 1,096 → 570 |
| Linux, 1 A | 0.895 → 0.878 | 1.86/2.45 → 2.15/2.42 | 0.88/1.62 → 0.96/1.63 | 2.90/3.42 → 2.79/3.05 | 5.71/21.5 → 5.88/7.62 | 0 → 0 |
| Linux, 1 B | 0.920 → 0.820 | 1.97/2.13 → 1.68/2.25 | 0.93/1.60 → 0.83/1.67 | 2.54/2.94 → 2.45/3.08 | 6.15/7.74 → 5.83/6.71 | 0 → 0 |
| Linux, 500 A | 3.175 → 3.283 | 315/322 → 280/287 | 315/321 → 280/288 | 847/858 → 910/932 | 848/859 → 910/932 | 0 → 0 |
| Linux, 500 B | 3.016 → 3.104 | 261/274 → 279/299 | 260/270 → 278/299 | 787/793 → 827/833 | 788/794 → 827/835 | 0 → 0 |

## Publication and recovery checks

All 11 final Linux daemon cases in `test/planning_context/group_commit_test.py`
passed. A test parks a shared commit at final directory sync. A comment read
sees the previous published revision while the writers still wait. After sync,
each caller gets its own revision and exact receipt. The tests cover FIFO barriers, the group
limit, a disconnected caller, retry conflicts and replay, with and without
queued ticket-read promotion where applicable.

The same suite injects member file sync, transaction directory sync, HEAD
replacement and final directory sync errors. It terminates the daemon on both
sides of HEAD replacement and checks which receipts exist after recovery.
An uncertain write fences the workspace until recovery establishes the durable
outcome. These process and I/O error trials use an intact filesystem.

The five published-read cases in `test/planning_context/concurrent_commit_test.py`
cover the read window, FIFO defaults, read promotion, close/reopen ordering
and write fencing. The three Store fixtures in `test/persistence/group_test.ml`
cover exact orphan adoption, group count and byte bounds, and the singleton
storage guard on a stale candidate. The final macOS and Linux Dune gates passed.
Linux also passed the 60 storage-fault cases in `bench/fault_matrix.py` and
14 restart/recovery cases in `bench/recovery_faults.py`.

## Reproduce

Use Python 3.11 or later and a fresh absolute output directory for each run.
Repeat without `--group-planning-writes` using the same executable.

```sh
python3 bench/production_scale.py "$WORKGRAPH_BINARY" "$OUTPUT_DIR/grouped-hot" \
  --scenario hot --clients 1000 --tickets 1000 --rounds 3 --work-ms 1000 \
  --connect-retries 20 --rpc-timeout 120 --group-planning-writes

python3 bench/production_scale.py "$WORKGRAPH_BINARY" "$OUTPUT_DIR/grouped-mixed" \
  --scenario mixed --clients 1000 --tickets 1000 --rounds 4 \
  --connect-retries 20 --rpc-timeout 120 --group-planning-writes
```

Add `--arrival-window-ms 5000` to the workflow command to spread launches over
five seconds. Use `--clients 1 --rounds 400` for the solitary mixed workload.
The harness records per-request latency, connection retries, sampled daemon
load, executable hash and mode.
