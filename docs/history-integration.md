# Harness conversation history integration

Workgraph preserves observable session events and retrieves complete retained searchable text. The harness supplies events, searchable text and scoped tool access. It owns model calls, prompt assembly, tokenizer budgets, summaries, context eviction, process execution and external side effects. Recording a transcript does not publish it to collaborators, authenticate an actor or guarantee that a provider can replay the preserved payload.

Run the Python standard-library reference adapter against an existing daemon:

```sh
python3 skills/workgraph/scripts/history-adapter.py /absolute/daemon.sock \
  /absolute/observable.jsonl /absolute/ingest-cursor.json \
  --workspace workspace-id --session conversation --ticket ticket-id
```

Each input line describes a completed observable event by default. Supply a stable `source_id`, `role`, `kind`, `phase`, optional tool `correlation`, and either `payload` (JSON) or `payload_base64` (opaque bytes). `searchable_text` supplies complete supported UTF-8 text; absent text is explicitly unsearchable. The adapter preserves JSON payloads as canonical JSON bytes and base64 payloads byte-for-byte. It records the phase supplied by an external harness, including explicit partial lifecycle observations; it does not infer provider lifecycle semantics.

```json
{"source_id":"provider-message-42","role":"tool","kind":"tool_result","correlation":"call-7","payload":{"output":"A requirement near the end of a long result"},"searchable_text":"A requirement near the end of a long result"}
```

The adapter syncs an exact pending append request before sending it and advances its synced ingest cursor only after receiving `result.meta.durable: true` and the session `through` watermark. A crash after acknowledgement but before cursor persistence retries the same request; receipt identity and source-event identity prevent duplicates. Keep the observable source and cursor durable until ingestion resumes. The adapter rejects changed/truncated acknowledged source prefixes rather than silently ingesting a different conversation. Large opaque bodies can use an already installed blob reference through the typed protocol; the example adapter intentionally rejects requests beyond the existing 4MiB framing budget rather than implementing provider upload policy.

The adapter publishes a small ordinary `recovery-index` resource containing workspace, session, ticket, note and retrieval instructions. Retain these references and active harness instructions after a reset. The index is a bootstrap record; it does not reconstruct context automatically.

[session.create](../skills/workgraph/references/api/session.create.md),
[session.archive](../skills/workgraph/references/api/session.archive.md) and
[session.append](../skills/workgraph/references/api/session.append.md) are separate from planning
transactions. A session can link local scopes and an already committed parent/fork
event. An archived session remains readable and searchable. A durable append waits for its own journal commit. Publishing a note or reference afterward is a
separate planning transaction. Failure between commits leaves recoverable history
without cross-stream atomicity. Generated method references describe canonical event
references, content alternatives and scope fields.

`session.append` defaults to buffered acceptance. Use `workgraph serve ABS_REGISTRY
ABS_SOCKET --history-durability durable` for synchronous append acknowledgements.
That setting applies to every workspace and client on the daemon and takes effect
at daemon startup. A newly buffered request returns
`meta.durable: false` and only `data.session_id`. A best-effort transcript producer can continue immediately and discard the
request if losing an unpublished event is acceptable. To recover the event
after a crash or obtain its committed reference, keep the original request,
including its mutation ID. An exact retry after publication
returns `meta.durable: true` with `data.through` and `data.events`. Space out
retries while acceptance is pending or capacity is blocked. The CLI's
`workgraph retry SOCKET REQUEST_FILE` accepts the saved buffered request and
preserves its durability metadata in the result. A crash can lose accepted
requests that have not published. The example adapter keeps the source and exact
pending request until durable acknowledgement so it can recover without gaps.
The previously released default acknowledged a committed append synchronously.
Before switching clients that rely on that behavior, choose the durable launch
policy or update client receipt validation and cursor advancement for buffered replies.
Full bounds and recovery behavior are in [History reliability](history-reliability.md).

Retrieve metadata with [session.get](../skills/workgraph/references/api/session.get.md),
[session.list](../skills/workgraph/references/api/session.list.md), [history.get](../skills/workgraph/references/api/history.get.md)
or [history.read](../skills/workgraph/references/api/history.read.md).
[history.search](../skills/workgraph/references/api/history.search.md) returns stable event references,
snippets and UTF-8 byte offsets, with event-kind filtering. Search includes the
entire supported text blob, including text beyond the resource search prefix.
Set `include_cold: true` to search sessions moved to cold storage. The optional
`cold_coverage` result records whether cold history was included and how many
sessions and events were omitted. Session and event metadata remain available
while the archive is offline. Searches or payload reads that need unavailable
archive bytes return `Storage_unavailable`.
Set `freshness: "published"` on an unpinned search to allow the previous durable
capture during an active append with complete search coverage. Set `freshness:
"indexed"` to also allow partial coverage. This lets the daemon reply between
indexing batches and continue toward the captured head in the background. Use
the returned capture head for complete-page pagination.
[history.payload](../skills/workgraph/references/api/history.payload.md) expands the selected payload,
searchable text or attachment into bounded base64 chunks. Metadata retrieval does
not silently truncate retained bytes. Use the generated selector and continuation
contracts rather than rebuilding them from storage records.

Every history query exposes `meta.history_capture`, including a captured `head`; send this head on later pages to exclude concurrent appends. Session sequences start at one, while an `after` read can start at anchor zero. Read limits are 1..100 metadata records; query budgets are 4KiB..1MiB. Payload chunks are at most 256KiB and are reduced to fit the requested result budget. Workgraph counts bytes; the harness decides tokenizer budgets and which results enter model context.

Search coverage reports `indexed_through` and `committed_through` per session, `unindexed_events`, and `unsearchable_events`. When coverage is incomplete, `restart_after_indexing:true` and `next:null` require restarting the search after indexing catches up. An empty partial response never establishes absence. Restart at the returned `head` for complete coverage of the same capture. The in-memory search index can be rebuilt from the durable journal and blob bytes.

Session history publishes logical batches by appending a checksummed group to its
journal and syncing once. Recovery checks the previous head, receipts and referenced
bytes. It discards a short trailing frame and rejects a complete corrupt frame.
An uncertain publication fences that persistence owner until recovery. Retained
metadata and file size limits are safety ceilings. Exhausting a quota rejects
new growth. An administrator can archive eligible closed sessions to reclaim hot
capacity while preserving committed events and retry identities. Exports capture
one planning revision plus the immutable history head, session vector and associated
blobs. [Retention and cold history](operator-guide.md#archive-eligible-workspace-data)

Run the external deterministic reset demonstration after building the executable:

```sh
./dev build bin/main.exe
python3 skills/workgraph/scripts/history-recovery-demo.py _build/default/bin/main.exe
```

The driver starts a local daemon, records a requirement, a 300KiB tool result and a later correction, deliberately terminates the adapter after a durable acknowledgement, resumes it, and clears its simulated active context twice, recording a correction between resets. It expands a matching tool call and result using their shared correlation. It compares a saved agent note with selective history recovery, reports retrieval calls/response bytes, verifies the correction and retrieves a fact beyond 64KiB. This is a correctness fixture, not a live-model efficiency result. No model credentials, remote index, embeddings or first-party MCP are required.

| Operation | Owner and commit boundary | Failure and retry |
| --- | --- | --- |
| Create/archive session | Dispatcher validation; persistence owner commits one history batch and syncs the journal | Retry exact actor-scoped mutation ID; invalid scopes/fork refs reject |
| Append events | Durable mode waits for stable storage. The default buffered mode accepts entries in memory and can publish entries from several sessions together. | Retry the exact request. A crash can discard buffered entries. A durable receipt confirms the event references. |
| Read event/payload | Worker reads pinned immutable capture and blob ranges | Capture excludes later events; unsupported/outside references reject; preserved bytes remain authoritative |
| Search history | Bounded worker rebuilds derived local text index and searches fixed capture | Coverage and unsearchable parts are explicit; incomplete search restarts after indexing |
| Publish note/recovery index | Existing planning transaction after history acknowledgement | Independent receipt; failure leaves committed history available for recovery |
| Export/restore history | Serialized planning revision/history capture; worker verifies immutable inventory and frozen HEAD bytes | Exact captured heads survive retries; missing/corrupt hashes or references reject admission |
