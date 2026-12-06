# Workspace search on retained comment history

For the subsequent immutable index and background publication measurements, see [Workspace search under concurrent reads and writes](workspace-search-index.md).

Workgraph search preserves source order when the input is already ordered and
uses the same stable sort for other inputs. For text of at least four bytes, a
query-local byte table skips starting positions that cannot match. The existing
case-insensitive matcher finds the exact first byte offset from the earliest
remaining position. An explicit target also uses the discussion index to select
comments on that target and its linked resources. The same visibility checks
apply to archived entities, and tombstoned comments stay excluded.

Search preserves the full response contract, including source coverage,
resource diagnostics, snippets, revision-pinned pagination, and byte budgets.
A kind filter does not change `sources_scanned`. An unscoped search still visits
the current corpus, and its run time depends on the amount and contents of text.

## Retained workspace comparison

The measurements compare commit `bbbc7110` with the search change on an Apple
M1 Max running macOS 14.5. Each trial reopened the same retained workspace on a
local Unix socket, with one request per connection and one outstanding request
at a time. The workspaces had 1,000 tickets in one project and either 2,000 or
12,000 comments. They contained 3,002 and 13,002 visible search sources,
respectively. The pinned planning revisions were 94 and 10,094.

Each timing cell gives median / p95 in milliseconds across 100 requests, after
one warmup for each shape. Calls for the different query shapes were interleaved
with a five-item ticket context over `t-0999` and a five-item list for project
`project`. These measurements capture an individual request on the local daemon
and include Unix transport and response encoding. Other development workloads
ran during the timing comparison.

| Query shape | 2k baseline | 2k candidate | 12k baseline | 12k candidate |
| --- | ---: | ---: | ---: | ---: |
| Workspace, `synthetic ticket 999` | 9.48 / 18.62 | 4.52 / 8.41 | 18.96 / 27.81 | 10.73 / 20.37 |
| Workspace, `unlikely test needle qprz` | 8.38 / 18.26 | 4.36 / 9.09 | 18.11 / 28.88 | 10.10 / 19.13 |
| Dense, `t` on the first page | 5.55 / 12.41 | 4.84 / 12.95 | 15.09 / 24.35 | 12.54 / 24.02 |
| Dense, `t` at offset 2,000 | 5.75 / 12.08 | 5.02 / 13.49 | 14.26 / 25.65 | 13.31 / 22.99 |
| Dense, `t` at offset 50,000 | 5.18 / 13.82 | 4.81 / 9.41 | 14.16 / 25.80 | 11.58 / 22.31 |
| Selective, tickets only | 7.00 / 15.65 | 4.30 / 7.97 | 13.92 / 22.50 | 9.12 / 19.43 |
| Selective, comments only | 7.02 / 12.29 | 3.85 / 7.09 | 17.72 / 27.68 | 10.83 / 18.25 |
| Dense, comments only at offset 1,500 | 5.25 / 11.48 | 4.19 / 10.73 | 13.97 / 26.58 | 11.88 / 21.04 |
| Dense, target ticket `t-0999` | 4.29 / 9.75 | 2.69 / 8.78 | 8.18 / 15.58 | 2.00 / 9.28 |
| No hits, target ticket `t-0999` | 3.95 / 8.52 | 2.47 / 6.09 | 8.44 / 13.08 | 1.71 / 4.77 |
| Dense, project `project` | 6.72 / 16.67 | 5.08 / 11.41 | 16.92 / 31.42 | 14.56 / 28.45 |
| Ticket context control | 3.95 / 10.25 | 3.90 / 9.33 | 3.20 / 10.72 | 3.74 / 8.14 |
| Ticket list control | 2.80 / 10.29 | 2.62 / 7.61 | 1.64 / 5.07 | 1.75 / 5.43 |

Both builds returned byte-identical responses on the 2,000- and 12,000-comment
fixtures. On the larger fixture, the ticket filter kept 43 sources, and the
project filter kept 13,001. The comments-only selective call returned no hits
and still counted all 13,002 sources. An additional fixture with all 12,000
comments on one ticket exercised a dense exact scope. Its `t` query measured
6.24 / 10.20 ms before and 6.42 / 8.96 ms after. The target index's largest
latency gains came from narrow scopes.

Median allocations within the search handler on the 12,000-comment workspace
were measured in separate instrumented binaries using the difference in
`Gc.allocated_words ()` and 25 calls per shape after warmup.

| Query shape | Baseline (KiB) | Candidate (KiB) |
| --- | ---: | ---: |
| Workspace, `synthetic ticket 999` | 11,049 | 7,637 |
| Dense, `t` on the first page | 12,411 | 8,157 |
| Dense, `t` at offset 2,000 | 12,379 | 8,125 |
| Dense, target ticket `t-0999` | 4,236 | 682 |

## Reproduce the comparison

Build the baseline and candidate with `./dev build bin/main.exe` and keep both
executables. Use the same retained registry and workspace for both. These
commands build equivalent fixtures from the production-scale harness, using
absolute paths to fresh output directories.

```sh
python3 bench/production_scale.py "$baseline" "$fixture_2k" \
  --scenario reads --clients 1000 --tickets 1000 --rounds 4 \
  --fixture-comments 2 --connect-retries 20 --rpc-timeout 120
python3 bench/production_scale.py "$baseline" "$fixture_12k" \
  --scenario mixed --clients 1000 --tickets 1000 --rounds 40 \
  --fixture-comments 2 --connect-retries 20 --rpc-timeout 120
```

Start one executable at a time with `workgraph serve REGISTRY SOCKET`, using the
`reads/registry` or `mixed/registry` directory from those runs. Send
`search.query` to workspace `request-mix` with `limit=5`. Use the same request
IDs and complete response bodies for the byte comparison. For the offset
cases, pass the planning revision from `HEAD.json` as `at_revision`.

The wire comparison also covers 19 request shapes on each retained fixture,
including invalid or stale filters and a constrained response budget. Another
15 shapes on a mixed-source fixture check linked resources and diagnostics,
facts, archived targets, current and tombstoned comments, scope-wide counts,
and pagination. The focused tests compare first-match byte offsets against the
original matcher and verify stable source ties under either ordering path.

## Standalone API schema discovery

The standalone CLI now reuses canonical encodings of shared schema subtrees
inside a single full-catalog request. On macOS ARM64 the median user CPU time
for three full `workgraph schema` calls fell from 8.20 to 2.62 seconds.
Median peak RSS rose from 195 to 281 MiB. The command produced byte-identical
output against a control built with the same API limits. Individual-method
queries and task-oriented discovery remain available when a client needs less
than the full catalog.
