# Durable workspace capacity

One immutable resource version accepts up to 512 MiB. The daemon stores it as one
file named by its SHA-256 digest. The standalone CLI hashes, stages and retrieves
it in ranges of at most 256 KiB. A successful finish acknowledges the planning
receipt after durable publication, and its exact saved plan can recover that
receipt after the source file is removed.

The workspace retains up to 256 MiB of resolved planning payloads, 512 MiB of
encoded planning transactions, and 256 MiB of encoded history batches. These are
independent cumulative limits. Receipts take space in their owning chain. The
versions, hashes and retry identity in the storage format are unchanged. The
explicit offline 0.6.2 migration continues to enforce that release's source bounds.

## Binding limits

| Owner | Bounds | What reaches the bound |
| --- | --- | --- |
| Socket and command decoding | 4 MiB per frame or ordinary JSON document, depth 64. Most query budgets are 4 KiB–1 MiB. | Encoded requests and responses, including Base64, punctuation and metadata. CLI collection can stop after 1,000 pages or 64 MiB of accumulated JSON. |
| Planning | 128 expanded operations, 4 MiB per encoded transaction, 100,000 retained transactions, 256 MiB of resolved payloads and 512 MiB of encoded transactions. | The resolved payload cap counts admitted changes and their envelopes. The stored cap also counts the durable response, receipt identity and chain metadata. The transaction count includes receipt-bearing commands with small event bodies. |
| Planning entities | 10,000 tickets, resources and fact keys per category, 1,000 projects, milestones, actors and labels per category, 100 custom statuses, 100 labels per ticket and 100 links per resource. Fact versions share 16 MiB retained value bytes. | Retained state, including archived entities and retained versions where the owner counts them. Fields and relationship counts have individual schema limits. |
| History | 128 events per append, 4 MiB per encoded batch, 1,000,000 retained commits, 256 MiB retained encoded batch metadata, 4 KiB provenance per event. | Batches include exact receipts and event references. Inline content has a 16 MiB logical append limit, with the wire frame binding earlier on a single socket request. A payload, searchable-text blob or attachment can be up to 64 MiB. An event can pin a larger resource as a resource version. |
| Resource transfer and storage | 512 MiB per resource version, 256 KiB per range, eight concurrent stages and 512 MiB reserved staging per workspace, 1 GiB distinct referenced resource bytes. | Declared sizes occupy staging headroom until finish, abort or restart. Deduplicated resource blob references include retained versions. Unreferenced files and history-only blobs can occupy additional disk. Inline `resource.put_text` uses its 64 KiB field cap. |
| Portable export | 1 GiB per listed file, 4 GiB aggregate listed file bytes, 64 MiB manifest, 500,000 verified tree nodes and up to eight active jobs. The writer also reserves inventory headroom with a 499,990-file guard. | Readable projections and portable files both count. A resource occupies one portable copy and one readable-export copy. The export verifier hashes listed files before restore replays canonical transactions and history. An export-all restore request can map up to 1,000 workspace roots. |
| Registry and administration | 4 MiB total registry JSON, including jobs, roots, receipts, and outstanding intents. Full responses still have the socket frame bound. | Registry receipts and completed job records remain in the local registry. A retry reuses its original identity. Portable restore recovers workspace receipts with their chains; local registry receipts live in the registry that accepted them. |
| Browser companion | 64 MiB per staged resource and per complete browser download, with 128 MiB of retained staged sources. | The browser assembles whole verified files in memory. Core resources up to 512 MiB remain listable and manageable. Retrieve files over 64 MiB with the standalone CLI. |

The next constraint depends on workload shape. Resource-heavy workloads can reach
reserved staging or distinct referenced bytes first. Large planning receipts can
reach encoded transaction bytes even when resolved payloads fit. Compact history
batches can hit the retained metadata bound while the per-batch frame is small.
Export additionally counts projections and every history blob it copies, so free
disk and export file, manifest or aggregate limits can bind after write admission.

## Reproducing the checks

Use the pinned toolchain to build the candidate executable. The four cases take a
fresh result directory apiece and retain the synthetic workspace, export, and
restored root. Use `--baseline` with a same-format pre-change executable to seed
planning and history receipts before opening with the candidate.

```sh
./dev build bin/main.exe
python3 bench/durable_capacity.py "$PWD/_build/default/bin/main.exe" \
  "$PWD/scratch/capacity-resource" resource --baseline /absolute/pre-change/workgraph
```

Repeat with fresh paths and cases `planning-payload`, `planning-transaction`, and
`history`. The driver checks the exact ceiling, refusal at one byte above it,
old and boundary receipt replay after restart and restore, and export verification.
Use `--limit-mib` to reproduce a prior ceiling with its matching executable.
The resource case can also check a smaller unsplit file with `--resource-size-mib`.
The resource case independently hashes the source, CLI download, export and restored
blob. `daemon_peak_rss_bytes` is sampled with `ps` every 100 ms, with bytes in the
process's resident set. Disk measurements count regular file sizes and allocated
blocks. Phase times include requests and subprocess checks executed during that
phase.

## Expanded ceilings measured on macOS 14.5 ARM64

The earlier binary at `bbbc7110f457983dafe67d42b905e97a13682860` seeded both a
planning receipt and a History receipt in each workspace. Its SHA-256 was
`ac5ee6f2d55064590b60e383b84ebb2d101944c840e36b848d5ae65d69b9f5b2`. The
capacity test binary had SHA-256
`4cc6750a72f245bfdca96fa16ce0b824e426c7a9f5504990c6dc430cad4b29b6`.
The old and boundary receipts matched exactly after restart and restore, and the
planning and History heads matched in the workspace, export and restored root.
The guards refused a one-byte excess over each new limit.

| Fixture | Fill or upload | Restart | Export | Verify | Restore and open | Peak daemon RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 MiB resource | 48.49 s | 2.26 s | 5.01 s | 4.48 s | 16.69 s | 119 MiB |
| 512 MiB resource | 59.75 s | 8.58 s | 25.45 s | 14.59 s | 38.96 s | 124 MiB |
| 256 MiB resolved planning | 19.25 s | 10.11 s | 29.70 s | 14.91 s | 56.84 s | 3,022 MiB |
| 512 MiB encoded planning | 87.02 s | 29.54 s | 20.00 s | 7.70 s | 60.88 s | 3,454 MiB |
| 256 MiB encoded History | 97.02 s | 21.81 s | 8.49 s | 5.07 s | 62.14 s | 2,513 MiB |

The single-file 512 MiB download took 67.25 seconds. Its independent SHA-256 was
`c047731a3c134f3d34286d608e9c173027d50f43ab9d2064f3c360939977e908`. The
256 MiB file downloaded in 34.13 seconds with SHA-256
`486cc817b95d853d3c357ff283b204c0144bd255e73fe2deb1389493b257e3c0`.
Two distinct 512 MiB resource files reached exactly 1 GiB of referenced bytes.
Publishing a third one-byte file failed with the `referenced_resource_bytes`
meter and left the planning head unchanged. The two-file export verified and
restored both digests with a peak daemon RSS of 139 MiB during the check.

The resolved planning fixture retained 268,877,031 encoded transaction bytes.
The encoded planning fixture reached 536,870,912 bytes with 268,302,974 resolved
bytes across 1,366 transactions. The History fixture reached 268,435,456 bytes of
encoded metadata in 457 batches. The runs used a shared 32 GiB host with other
local jobs active. The peaks include export, verification and restore.

| Fixture | Workspace logical / allocated | Export logical / allocated | Restored logical / allocated |
| --- | ---: | ---: | ---: |
| 512 MiB resource | 536,874,205 / 537,952,256 | 1,073,755,203 / 1,074,610,176 | 536,874,735 / 538,738,688 |
| 256 MiB resolved planning | 268,878,211 / 269,348,864 | 1,614,595,954 / 1,645,924,352 | 268,878,751 / 269,348,864 |
| 512 MiB encoded planning | 536,872,093 / 541,601,792 | 805,804,387 / 810,926,080 | 536,872,634 / 541,601,792 |
| 256 MiB encoded History | 268,436,769 / 268,513,280 | 557,441,625 / 566,435,840 | 268,437,297 / 268,513,280 |
| 1 GiB referenced resources | 1,073,746,374 / 1,074,044,928 | 2,147,501,429 / 2,157,535,232 | 1,073,746,915 / 1,099,993,088 |

### Planning restart comparison

The candidate with single-pass audit encoding had SHA-256
`96ddeae4cf68160daafea373a1eb00a27705986734d1c3542dee284b993b8965`.
Each binary initialized two private copies of each earlier planning fixture in
interleaved order. Every run reproduced both stored heads and the exact earliest
and latest receipts. RSS is the maximum sampled through receipt readback across
the two runs. The filesystem cache was available throughout.

| Fixture | Earlier median | Candidate median | Earlier peak RSS | Candidate peak RSS |
| --- | ---: | ---: | ---: | ---: |
| 128 MiB resolved planning | 5.69 s | 5.07 s | 809,808 KiB | 649,264 KiB |
| 256 MiB encoded planning | 9.97 s | 8.89 s | 1,336,320 KiB | 1,089,904 KiB |

Opening two private copies with a one-byte truncation quarantined each workspace
as corrupt. One copy held the boundary resource with a shortened 512 MiB blob.
The other held the boundary planning journal with a shortened referenced
transaction. Startup checked raw file digests in both cases.

### Integrated 256 MiB history recovery

A fresh macOS registry opened the retained 457-batch history with the combined
replay and capacity changes. Export took 37.61 s (1.41 GiB peak RSS), independent
portable verification took 14.52 s (73 MiB), and restore into another fresh
registry took 89.86 s (653 MiB). Opening and reading back the restored workspace
took 37.88 s (688 MiB). All 457 file digests, both journal heads, receipt
envelopes and the pinned final event matched. The readable and portable export
together occupied 557,441,625 logical bytes. These timings include competing
local jobs.

### 512 MiB History experiment

A private binary raised the History guard to 512 MiB. The fixture retained
exactly 536,870,912 bytes in 912 batches, rejected one byte over the guard, and
passed exact receipt replay, restart, export verification and restore. Restart
took 96.32 seconds and sampled 3.40 GiB of daemon RSS. Restore and open took
188.34 seconds. Export recorded the highest RSS at 4.38 GiB. The production
History limit for this qualification is 256 MiB.

Reopening that same experimental 512 MiB fixture with the improved history
replay took 70.47 seconds at a sampled 1.23 GiB peak RSS. Both durable heads
and receipt replay matched. This second measurement covers restart only.
The export and restore figures above were measured on the earlier build.

## Earlier ceilings measured on macOS 14.5 ARM64

The baseline was built from `3098a0cf394003560bda8543e19f9ca81d12bda0`
with executable SHA-256 `9970832f42b6ca6d05dbff6ea698d99d9bd98f4914477143cc45213d96250612`.
The measured executable applied the capacity changes to that source and had
SHA-256 `e74df7df457864c54e1999f8a1d1946e97625493c03d32ac9cc961eb9e4bbce9`.

The pre-change binary seeded both an early planning receipt and an early history
receipt before the candidate opened each fixture. All four cases admitted the
exact limit, rejected a one-byte increase and retained the early and boundary
receipts through daemon restart and verified export/restore. The planning and
history head files matched byte for byte across each source, portable export and
restored root. The resource was one 134,217,728-byte binary object with SHA-256
`a626d17da2e502f5b4b8e3ebd23f0bf9daef6255688d8e0bb482b3ae3794a682`.

| Case | Fill or upload | Restart | Export | Verify | Restore and open | Peak daemon RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 128 MiB resource | 21.91 s | 1.17 s | 2.54 s | 2.16 s | 22.52 s | 125,796,352 B |
| 128 MiB resolved planning | 22.26 s | 7.88 s | 23.43 s | 7.97 s | 28.70 s | 2,315,878,400 B |
| 256 MiB encoded planning | 141.57 s | 15.79 s | 22.82 s | 3.72 s | 45.44 s | 2,314,764,288 B |
| 128 MiB encoded history | 79.46 s | 66.19 s | 40.82 s | 3.43 s | 75.41 s | 1,252,638,720 B |

The complete CLI download took 20.97 seconds. The comment-heavy planning fixture
retained 134,438,059 encoded transaction bytes, so the resolved-payload guard
bound first. In the encoded-planning case the final payload used 134,151,680 bytes
and the transaction chain hit its guard independently. History reached its byte
limit at 229 commits. Measurements are single-fixture observations on a 32 GiB
host with other local qualification processes active. The largest observed
memory requirements came from replay and readable export generation.

| Case | Workspace logical / allocated | Export logical / allocated | Restored logical / allocated |
| --- | ---: | ---: | ---: |
| Resource | 134,221,021 / 134,250,496 | 268,448,835 / 284,508,160 | 134,221,531 / 135,036,928 |
| Resolved planning | 134,439,238 / 134,688,768 | 807,301,610 / 826,359,808 | 134,439,761 / 134,688,768 |
| Encoded planning | 268,436,636 / 270,815,232 | 403,004,833 / 405,962,752 | 268,437,150 / 270,815,232 |
| Encoded history | 134,219,041 / 134,283,264 | 278,718,989 / 279,101,440 | 134,219,553 / 134,283,264 |
