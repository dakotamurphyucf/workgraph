# Local coordination and history contracts

The current candidate also exposes pure transaction.preflight and filtered
attention.read/wait. Preview prepares without reserving or acknowledging a write.
Attention uses captured durable routing plus a separately paged current readiness
snapshot; it never reconstructs transient readiness history or acknowledges delivery.
Amendments, hierarchy and project completion are validated in command preparation,
final ordered transactions and durable replay; none controls external processes.

Workgraph is a local workspace and memory store for an agent harness. The harness
owns model calls, context selection, compaction policy, agent launching, external
side effects, provider token accounting, and deciding which work to pursue. No
MCP server, external database, broker, or distributed consensus service is needed.

The daemon opens workspaces in the current format. The offline migration command
can copy a supported older root into a new directory. [Supported source formats](migration.md)

| Operations | Owner and durable boundary | Retry and retrieval |
| --- | --- | --- |
| Planning, boards, threads, requests, teams, subscriptions, runs, attempts, reservations, evidence, review, templates, budgets | The serial dispatcher prepares an immutable transaction. The persistence worker syncs a journal frame containing the changes, inline resource bytes and receipts before publishing state. External uploads must already be durable. | Actor-scoped mutation IDs return the original committed receipt; changed content conflicts. Standalone empty claim-next is a nondurable observation with no receipt and may reevaluate. Explicit atomic batches either publish all effects or none |
| Session create/archive/append | A separate journal records events, inline content and receipts. Durable operations return after the journal sync. By default the daemon accepts transcript appends in memory and makes them visible when their group is published. Start it with `--history-durability durable` to wait for publication on every append. | Stable mutation IDs recover committed receipts. Per-session client event IDs deduplicate exact content and reject changed content. An accepted buffered append can be lost in a crash. Appending a transcript does not consume a planning revision. |
| Historical reads and lexical search | A bounded history worker reads an immutable capture while the workspace root is pinned | Exact payload bytes and complete supplied searchable text remain separate. A private disk index can be rebuilt. Explicit heads and event references recover an earlier context |
| Changes read/wait | Durable audit metadata only; a parked connection waits outside the transaction dispatcher | Cursors bind workspace, source, filters, a captured upper bound, and history lineage. Changed or unavailable history requires an explicit rescan. Bodies are retrieved separately |
| Coordinator overview | A pure view of committed state plus explicitly advisory heartbeat observations | Pagination binds revision, authoritative HEAD, filters, captured time, and heartbeat observations. Budget limits preserve whole rows; an oversized row stays at the same cursor |
| Ticket and reservation leases | Opt-in durable grants and exact renewals, with server time and fencing tokens | Default ownership is indefinite. Heartbeats do not renew leases. Expiry never asserts that a process stopped; explicit reassignment advances the fence |
| Heartbeats | A private `.local` advisory cache, coalesced across the workspace | Responses distinguish the latest observation from the persisted observation. Close/shutdown flush the cache when possible. It is excluded from portable history and cannot grant ownership |
| Exports and restores | Immutable planning revision plus history HEAD, complete verified inventory, fresh staging root, synced publication | Retries retain the original capture vector. Both domain and history ancestry participate in one-writer Git handoffs. Fenced owners can still close for recovery |

### Reading during a planning write

If one client updates a ticket while another opens it, `ticket.context`,
`ticket.list` and `comment.list` can answer from the last published planning
revision while the write is syncing to disk. The planning data in one response
comes from that revision. A read started after the write succeeds sees the
acknowledged revision or a later one in the same open workspace. For queries that accept
`at_revision`, use the revision returned by the first page to continue it.

A queued workspace close, reopen, registration change or restore takes
precedence over a later read. Planning `changes.read` and the short reads inside planning `changes.wait`
share one scheduling reservation across connections. It reads the last
published planning state, either during a disk commit or between dispatcher
turns. With other requests queued, the dispatcher normally spaces reserved
reads at least 25 ms apart so a single page can cover several writes. It
services a reservation before going idle or crossing a workspace lifecycle
boundary. The interval is a batching policy, and response latency can exceed it.
Excess reads use normal admission. History feeds, receipt lookups and
searches that need stored content keep their disk-backed dispatch paths.
If publication returns `Outcome_unknown`, the last published view remains
readable. After closing and reopening the workspace or restarting the daemon, inspect
the receipt using the original write identity.

A review decision refers to an exact submission, manifest, contract, and policy.
Later evidence cannot reuse an earlier approval. Rejection creates actionable
communication; changing declared inputs creates reconciliation records. Completed
historical work is preserved until explicitly reopened. Resource/comment changes
and their reconciliation records are committed atomically.

Templates are pinned to resource versions and instantiate within the existing
atomic transaction limit. Budgets distinguish enforceable allocation limits from
externally reported spending. Workgraph reports attention items; it does not stop
an inference provider or kill an agent process.

Use ordinary scoped progress notes, handoffs, decisions, resources, and a small
recovery index to make context reconstruction predictable. The reference
[history adapter](history-integration.md) preserves exact historical content and
stable links; it does not prescribe a universal summarization strategy.
