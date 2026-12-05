# Durable workspace capacity

One immutable resource version accepts up to 128 MiB. The daemon stores it as one
file named by its SHA-256 digest. The standalone CLI hashes, stages and retrieves
it in ranges of at most 256 KiB. A successful finish acknowledges the planning
receipt after durable publication, and its exact saved plan can recover that
receipt after the source file is removed.

The workspace retains up to 128 MiB of resolved planning payloads, 256 MiB of
encoded planning transactions, and 128 MiB of encoded history batches. These are
independent cumulative limits. Receipts take space in their owning chain. The
versions, hashes and retry identity in the storage format are unchanged. The
explicit offline 0.6.2 migration continues to enforce that release's source bounds.

## Binding limits

| Owner | Bounds | What reaches the bound |
| --- | --- | --- |
| Socket and command decoding | 4 MiB per frame or ordinary JSON document, depth 64. Most query budgets are 4 KiB–1 MiB. | Encoded requests and responses, including Base64, punctuation and metadata. CLI collection can stop after 1,000 pages or 64 MiB of accumulated JSON. |
| Planning | 128 expanded operations, 4 MiB per encoded transaction, 100,000 retained transactions, 128 MiB of resolved payloads and 256 MiB of encoded transactions. | The resolved payload cap counts admitted changes and their envelopes. The stored cap also counts the durable response, receipt identity and chain metadata. The transaction count includes receipt-bearing commands with small event bodies. |
| Planning entities | 10,000 tickets, resources and fact keys per category, 1,000 projects, milestones, actors and labels per category, 100 custom statuses, 100 labels per ticket and 100 links per resource. Fact versions share 16 MiB retained value bytes. | Retained state, including archived entities and retained versions where the owner counts them. Fields and relationship counts have individual schema limits. |
| History | 128 events per append, 4 MiB per encoded batch, 1,000,000 retained commits, 128 MiB retained encoded batch metadata, 4 KiB provenance per event. | Batches include exact receipts and event references. Inline content has a 16 MiB logical append limit, with the wire frame binding earlier on a single socket request. A payload, searchable-text blob or attachment can be up to 64 MiB. An event can pin a larger resource as a resource version. |
| Resource transfer and storage | 128 MiB per resource version, 256 KiB per range, eight concurrent stages and 256 MiB reserved staging per workspace, 512 MiB distinct referenced resource bytes. | Declared sizes occupy staging headroom until finish, abort or restart. Deduplicated resource blob references include retained versions. Unreferenced files and history-only blobs can occupy additional disk. Inline `resource.put_text` uses its 64 KiB field cap. |
| Portable export | 1 GiB per listed file, 4 GiB aggregate listed file bytes, 64 MiB manifest, 500,000 verified tree nodes and up to eight active jobs. The writer also reserves inventory headroom with a 499,990-file guard. | Readable projections and portable files both count. A resource occupies one portable copy and one readable-export copy. The export verifier hashes listed files before restore replays canonical transactions and history. An export-all restore request can map up to 1,000 workspace roots. |
| Registry and administration | 4 MiB total registry JSON, including jobs, roots, receipts, and outstanding intents. Full responses still have the socket frame bound. | Registry receipts and completed job records remain in the local registry. A retry reuses its original identity. Portable restore recovers workspace receipts with their chains; local registry receipts live in the registry that accepted them. |
| Browser companion | 64 MiB per staged resource and per complete browser download, with 128 MiB of retained staged sources. | The browser assembles whole verified files in memory. Core resources up to 128 MiB remain listable and manageable. Retrieve files over 64 MiB with the standalone CLI. |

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
The resource case independently hashes the source, CLI download, export and restored
blob. `daemon_peak_rss_bytes` is sampled with `ps` every 100 ms, with bytes in the
process's resident set. Disk measurements count regular file sizes and allocated
blocks. Phase times include requests and subprocess checks executed during that
phase.

## Observed on macOS 14.5 ARM64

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
