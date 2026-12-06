# Planning read latency under search traffic

The daemon gives workspace text search one dedicated OCaml domain. For in-memory
queries it captures the published workspace revision on the service domain as soon as the search slot becomes available. Capturing that
immutable value can proceed during history publication. A pending workspace
lifecycle change or a query that needs resource text takes the dispatcher path.
The worker matches the captured data while other requests continue. A second
search waits for the slot before it captures a revision.

Tickets also retain their searchable fields and a small signature derived from
adjacent folded bytes. Title, description and acceptance-criteria changes
replace that entry in the same immutable planning revision. The matcher uses
the signature to skip impossible candidates before reading their fields.
See the [request timing breakdown](read-timing.md) for the measured costs of
capture, matching, response encoding and queueing.

Each live comment carries a word of bits derived from adjacent ASCII-folded
bytes. Each target also has a live count and the union of its comments' bits.
Search can skip an entire target when a required bit is absent. Edits can
leave extra bits on a target. Every candidate still passes the original exact
substring matcher. Past the requested page the matcher stops checking a
document's fields after its first hit, which is enough to count that document.
The index is derived during writes and replay.

Ticket context and child completion use a reverse parent index. Reads that
fit their byte budget reuse the full, codec-validated response. Oversized
responses still follow the existing truncation profiles. The wire and storage
schemas are unchanged.

## Identical-workspace Linux comparison

The control executable was built at `868e71f`. The local branch at `506072b`
had the same runtime. The daemon and Python client shared a Linux ARM64 VM
container on an M1 Max with a three-CPU quota and 4 GiB memory limit. Four
trials used the same durable workspace in control, candidate, candidate,
control order. It contained 1,000 tickets and 12,000 short comments, with no
resource blobs. Each query used a fresh local socket and a five-item page.
Each trial warmed the five queries, timed 50 requests per query and compared
each complete decoded response with the original response. A second phase
timed 100 ticket-context reads while six other clients repeatedly searched
for a term in every comment.

| Client round trip | Control median, ms | Candidate median, ms | Control p95, ms | Candidate p95, ms |
| --- | ---: | ---: | ---: | ---: |
| Ticket context, idle | 1.55–1.56 | 0.99–1.00 | 1.71–1.83 | 1.15–1.18 |
| Search, no matches | 5.44–5.75 | 1.03 | 8.42–8.63 | 1.33–1.34 |
| Search, one ticket title | 5.72–5.84 | 1.80–1.81 | 8.40–9.09 | 2.23–2.30 |
| Search, common term | 7.86–7.91 | 4.35–4.42 | 11.01–11.94 | 6.83 |
| Search, one byte | 5.97–6.03 | 3.57–3.59 | 8.56–9.24 | 4.45–4.58 |
| Ticket context, six active search clients | 47.38–47.77 | 1.40 | 54.87–57.44 | 2.08–2.13 |

The mixed workload started each one-minute trial with 1,000 tickets and 2,000
comments. Each five requests comprised two ticket-context reads, one ticket
list, one text search and one durable comment write. Up to 128 requests could
be outstanding. All arrivals completed and acknowledged writes formed one
contiguous revision range.

| Offered RPC/s | Successful per build | Control p95 / p99, ms | Candidate p95 / p99, ms |
| ---: | ---: | ---: | ---: |
| 250 | 15,000 | 8.16 / 11.30 | 7.54 / 8.88 |
| 350 | 21,000 | 8.20 / 18.60 | 7.68 / 17.22 |

These two offered rates test regressions. They do not establish a capacity
ceiling. Dense matches still require verifying candidates to return an exact
total. Large resource searches, heavy edits that saturate a target's bits, and
long-running production workloads deserve separate measurement.

## In-process OCaml time

On macOS ARM64 the in-process fixture used 1,000 tickets with repeated
512-byte descriptions and 12,000 comments with the same padded body.
Each trial timed 100 warm reads. The table gives the range across two trials
per build in control, candidate, candidate, control order. All five canonical
response digests agreed across builds. The repetitive no-match fixture is
particularly favorable to ruling out whole groups of comments.

| Query | Control median, µs | Candidate median, µs | Control p95, µs | Candidate p95, µs |
| --- | ---: | ---: | ---: | ---: |
| `ticket.context` | 823–826 | 426–433 | 954–967 | 519–526 |
| `workspace.overview` | 573–583 | 438–444 | 637–654 | 506–515 |
| `search.dense` | 4616–4679 | 3220–3224 | 5829–6380 | 4033–4161 |
| `search.missing` | 36748–36839 | 487–488 | 39022–39027 | 610–612 |
| `search.short` | 4646–5002 | 3042–3274 | 7511–8306 | 3280–3490 |

## Reproduce

Set the shell variable `baseline` to the absolute path of the control executable. Build the candidate in the current checkout. The
contention benchmark accepts an ordered list of binaries and cleans up its
workspace after all trials. Python 3.11 or newer is required.

```sh
./dev build bin/main.exe bench/query_bench.exe
candidate="$PWD/_build/default/bin/main.exe"
python3 bench/search_contention.py "$baseline" "$candidate" "$candidate" "$baseline"
python3 bench/steady_rate.py "$candidate" 80-20 350 60
_build/default/bench/query_bench.exe 12
```

The last command measures queries inside the OCaml process on a different
synthetic corpus, excluding the socket and client. It prints allocation,
response size and a digest so different implementations can be compared
against the same results.

## When to benchmark another index

For frequent agent context retrieval, measure searches for identifiers, exact
error fragments, source paths and rare terms over retained transcripts.
Workspace search (`search.query`) and transcript search (`history.search`)
use separate implementations. The [history benchmark](history-scale.md)
previously measured 88–97 ms for warm global searches across 8,192 messages.

A future embedded-index experiment should compare the native path and an
index that maps short character sequences to candidate document IDs. Verify
identical hits across punctuation, one-byte queries and UTF-8 text, along with
source order, snippets, byte offsets, pagination and visibility after edits
and tombstones. Measure p95 during concurrent writes, index space, memory,
rebuild time and latency for an unrelated read. A derived index must identify
the exact revision it covers and use a complete fallback when behind.

Time the proposed 200 µs target inside the engine, from a captured snapshot
and query to verified hits and snippet offsets. Report socket latency and
queue time separately. Test identifiers, punctuation, missing text, common
terms, short queries and unordered terms. Measure the rank of a known relevant
source and the number of searches an agent needs to retrieve it. Global scans,
cold mappings, concurrent appends and compaction each need their own results.

For a Rust prototype, GPUIO provides an existing OCaml 5 integration pattern
with a pinned `ocaml-interop` dependency, a Cargo static archive and Dune
linkage. A search worker can make one call per result page. Workgraph owns
durable state. A derived index must publish the base and all visible changes
at one captured head, mask older versions on replacement, and recover from
its checkpoint using the journal. Include a test where a reader holds an old
head across an edit, compaction and deletion. [GPUIO native bindings](https://github.com/dakotamurphyucf/gpuio/blob/ccb265219d6bce29f6d0584df3340feb51a9185c/rust/native/src/ffi.rs)
