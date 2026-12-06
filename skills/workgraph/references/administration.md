# Daemon, workspace administration, exports and restore

Read [the shared CLI and wire contract](cli-contract.md) before constructing requests.
Return to [the capability guide](../SKILL.md) to choose another reference.
Unless a result is explicitly shown as a complete envelope, it describes `result.data`;
receipt, query and capture metadata are in `result.meta`. These are the current preview
contracts, not compatibility guarantees for previously published previews.

## Terms and lifecycle

The **daemon** is the local service process. Its **registry** records machine-local
workspace paths, administrative receipts and background jobs. A **workspace**
contains portable planning, resources and conversation history. A registration
associates that workspace identity with one local path; **closed** means the
daemon will not serve normal workspace operations until it is explicitly opened.

An **export** publishes an immutable captured snapshot into a fresh destination.
An export **job** has an admission receipt and a separately queryable current
status. A **restore** verifies/copies/replays an export into fresh roots, then
registers those workspaces closed. A **fence** stops ordinary writes after an
uncertain storage outcome until recovery can establish the durable state.

## Choose a lifecycle operation

- For a new workspace, use `workspace.create`: it creates, registers and opens it.
  To attach an existing portable tree, use `workspace.register` instead.
- To pause access before copying, pulling or handing a tree to another writer,
  close it. Opening replays and verifies its ancestry; unregistering removes only
  the local registration and leaves files in place.
- For a backup while work continues, start an export, retain the job ID, poll for
  completion, and verify the published directory. The captured snapshot stays
  fixed even if the source changes.
- To use that backup, restore into a fresh root in a registry where its workspace
  identity is absent, then explicitly open it. Preserve the old copy until the
  restored data has been checked.
- After an uncertain write, recover the fence and inspect `registry.receipt` or
  `workspace.receipt` as appropriate; retry the exact saved request. Current entity
  state alone cannot establish that request's outcome.

Read [format compatibility](compatibility.md) before moving data between binaries.
The 0.10.0 daemon upgrades a format-6 workspace on first open. Back up the stopped
registry and all registered roots before cutover. To convert the released 0.6.2
workspace representation, stop the old owner and use the offline converter into a
fresh root, then register it in a fresh registry. Resolve uncertain requests with
the old binary before conversion. [Upgrade and offline conversion](migration.md)

## Registry-scoped writes and private roots

Administrative writes use `actor_id` plus `mutation_id` in the registry receipt
namespace; workspace planning mutations use a separate workspace-scoped namespace.
Do not add run_id or workspace_id unless the method contract lists it. Successful administrative writes report `meta.durable:true`; method links describe
`result.data` and its metadata. Receipt reuse returns
the original response. Open/close/unregister/restore are explicit local lifecycle operations.
Use a separate private registry folder and sibling workspace/export/request folders.
Creation/export/restore roots are absolute UTF-8 paths, NUL-free and at most 64KiB, disjoint and fresh, with existing parents.
Existing aliases/symlink ancestors do not bypass overlap checks. One daemon cannot register
two copies of the same workspace identity. Never edit, rename, replace or pull into an open
managed tree. A closed workspace remains closed across daemon restart until explicitly opened.

## Method rules

### `initialize`

[Request and result contract](api/initialize.md).

The CLI constructs the required top-level application API marker; raw socket requests must supply workgraph_api:"0.7". This application profile differs from the package version and independently versioned persisted roots; see [format compatibility](compatibility.md).

### `daemon.health`

[Request and result contract](api/daemon.health.md).

An unavailable workspace can be quarantined independently while others are usable. If registry_requires_restart is true, restart the daemon before non-diagnostic operations.

### `workspace.list`

[Request and result contract](api/workspace.list.md).

Every entry includes a nonblank UTF-8 `name` (at most 512 bytes) and explicit
`name_source`. `current` comes from the verified loaded workspace snapshot.
`last_known` comes from a durable registry checkpoint when the workspace was
created, registered, successfully opened or closed, or restored through verified
replay. Closed and unavailable workspaces retain that checkpoint without being
opened, inspected or replayed by listing. `daemon.health` uses the same fields.

Rename is an ordinary workspace transaction; it does not depend on a second registry
commit. Its current loaded name changes immediately. A successful close checkpoints
that name, so rename-close-restart retains it in closed listings. If the process
stops before a successful open/close checkpoint and the workspace is then unavailable,
`last_known` may predate the rename. An external writer can also change a closed
workspace's name. Open the workspace explicitly to replay its verified current name
and refresh the checkpoint; do not infer a current-disk name from `last_known`.

`open` reports whether the workspace is currently loaded; `open_intent` records the
registry's requested open state. A failed configured-open attempt reports its error
while retaining the last-known name. A deliberately closed workspace has no current
archive state (`archived=null`); listing does not probe whether its root is reachable.
An unavailable workspace can be quarantined independently while others are usable.
If registry_requires_restart is true, restart the daemon before non-diagnostic operations.

### `daemon.shutdown`

[Request and result contract](api/daemon.shutdown.md).

Gracefully drains admitted operations and buffered history, and processes active
export cancellation and results. Reconnect by restarting the same daemon
configuration.

### Group queued planning writes

Start the daemon with absolute paths. Queued planning writes share a sync by default.

```sh
workgraph serve "$REGISTRY" "$SOCKET"
```

After journal activation, the daemon appends each ordinary planning transaction
and its retry receipt to one workspace journal and syncs the file once. Text
resources created inline travel in that same write. Creating the journal and
adopting external upload bytes can require extra syncs. Recovery replays the
journal in order. Export produces the portable transaction and resource files.

With the default group limits, up to 64 consecutive eligible requests already waiting
for one workspace can share that sync. The count bounds preparation work even
for tiny comments. A group also stops at 4 MiB of encoded transactions or 32 MiB of
transactions and inline payloads combined. These byte bounds limit temporary
memory and recovery work per frame. Remaining writes continue in subsequent
groups. A different workspace or an ineligible request also ends the group.

Eligible methods are `comment.add`, `ticket.update`,
`fact.put`, `resource.put_text`, `run.register`, `ticket.claim_next`, `ticket.start`,
`ticket.progress` and `ticket.finish`. Each committed request has its own revision,
receipt and exact retry identity. Keep saving each durable request before sending
it. All writers in a group receive their acknowledgements after its sync succeeds.

To sync one request at a time, pass `--individual-planning-writes` to `serve`.
Existing commands with `--group-planning-writes` explicitly select the default. A quiet workspace processes the first write immediately in either mode.
Requests arriving while it syncs can form the next group. The dispatcher
prepares that group in order. While the persistence worker syncs it, eligible
planning reads can use the last published revision.
New revisions become visible before the writers receive their acknowledgements.

For a daemon with sustained write bursts, set the limits on the serve command
and restart the daemon. Values are decimal integers. The first limit reached
ends the group.

| Option | Default | Allowed range | What it counts |
| --- | ---: | ---: | --- |
| `--planning-group-max-writes` | 64 | 1–1,024 | Independent queued writes for one workspace |
| `--planning-group-max-transaction-bytes` | 4,194,304 | 1–67,108,864 | Sum of the encoded transactions, including receipts |
| `--planning-group-max-bytes` | 33,554,432 | 1–134,217,728 | Encoded transactions plus new inline payload bytes |

For example, to allow 256 queued writes to share a sync when they fit in
16 MiB of transactions and 64 MiB including inline content:

```sh
workgraph serve "$REGISTRY" "$SOCKET" \
  --planning-group-max-writes 256 \
  --planning-group-max-transaction-bytes 16777216 \
  --planning-group-max-bytes 67108864
```

These settings govern grouping. A valid write too large for the configured
group is committed individually. The existing 4 MiB limit on an individual
encoded transaction still applies. Large uploads use separate content files.
Changing these settings does not change workspace lifetime budgets. A daemon
started with defaults can reopen frames produced with higher settings.

Planning feed readers (`changes.read` and `changes.wait`) share one reserved
opportunity to read the last durable revision while other work is queued. This
is enabled in both publication modes. Follow the returned cursor to catch up
across pages. A page can include many writes. During a burst the daemon
normally spaces reserved reads at least 25 ms apart, which reduces how often
a monitoring client needs to refresh. An idle daemon serves the feed immediately.

### macOS connection refusals during a launch burst

If many clients open fresh local connections at once and see pre-send
`ECONNREFUSED`, check `sysctl -n kern.ipc.somaxconn`. This system-wide setting
caps the queue of connections waiting for the daemon to accept them. Workgraph
requests 1,280 slots. On the tested Mac the default was 128. In eight matched
1,000-agent runs, raising the ceiling to 1,280 eliminated pre-send retries.
Ordinary desktop use needs no tuning.

For a temporary comparison, record the original value, run
`sudo sysctl -w kern.ipc.somaxconn=1280`, and start a fresh daemon listener.
Restore the recorded value with `sudo sysctl -w kern.ipc.somaxconn=ORIGINAL`,
substituting the number you recorded. A running listener keeps its existing
queue limit until restarted. This setting affects connection admission.
Once a request reaches the daemon, write throughput and read latency still
depend on the workload and storage.

### `workspace.create`

[Request and result contract](api/workspace.create.md).

Creates, registers and opens the workspace. name must be nonblank and <=512 bytes. Saved create intents make exact retries resumable after crashes; never delete its stage to force a fresh request.

### `workspace.register`

[Request and result contract](api/workspace.register.md).

Validates/replays existing data and opens it. To move an existing closed registration, the prior root must no longer exist and the new head must descend from the last closed head. To intentionally select a separate existing copy, unregister the old registration first.

### `workspace.open`

[Request and result contract](api/workspace.open.md).

Registered root must be closed. Replays and verifies data plus ancestry before serving it. Reusing an old successful open receipt does not reopen after a subsequent close.

### `workspace.close`

[Request and result contract](api/workspace.close.md).

Closes and records last known planning/history heads; retains registration and files. Active exports pin the root: wait for completion or cancellation first. Can close a fenced workspace for recovery.

### `workspace.unregister`

[Request and result contract](api/workspace.unregister.md).

Removes only the local registration and releases its lock. Workspace files, portable history and prior registry receipts remain; active export pins prevent unregistering.

### `workspace.receipt`

[Request and result contract](api/workspace.receipt.md).

Requires an open, unfenced workspace. It inspects the saved receipt rather than trying to infer success from current entity state.

### `registry.receipt`

[Request and result contract](api/registry.receipt.md).

Pending means a create/restore intent exists. A registry fence requires daemon restart before this lookup; missing in-memory data is not proof of a failed commit.

### `workspace.export`

[Request and result contract](api/workspace.export.md).

Captures the committed planning revision plus history head and resource bytes, then returns a running job. Writes may continue while export materializes that immutable capture.

### `daemon.export_all`

[Request and result contract](api/daemon.export_all.md).

Captures all registered workspaces together. Complete mode requires each open/available. Partial mode lists unavailable IDs in omitted and creates an incomplete container that daemon.restore_all will reject; each included member is still a complete workspace snapshot.

### `export.get`

[Request and result contract](api/export.get.md).

Poll until completed/failed/canceled/interrupted. Admission receipt is a historical response, not a current job status query.

### `export.list`

[Request and result contract](api/export.list.md).

Page = {items:[complete ExportJob],offset:dec,remaining:dec,next_offset:dec|null}. Byte fitting retains whole jobs, including every capture and head; an oversized first job fails Invalid_argument. Increase max_bytes rather than advancing an unchanged offset. Budget metadata reports complete items omitted by byte fitting and measures the public data/meta envelope. Use the returned snapshot as at_snapshot for offsets>0. Changes to the job listing invalidate the snapshot and require a new first page.

### `export.cancel`

[Request and result contract](api/export.cancel.md).

Only active work before publication can be canceled. Response records cancel_requested; poll to observe terminal status. No destination is published on successful cancellation; private staging may remain.

### `export.retry`

[Request and result contract](api/export.retry.md).

Retries a failed/canceled/interrupted job with the ORIGINAL captured revision/history head, fresh attempt number and stage. Cannot retry an active or completed job; sources must be open and original capture accessible; destination must still be fresh.

### `export.verify`

[Request and result contract](api/export.verify.md).

Checks inventory, hashes, safe paths and captured metadata, not full domain replay. For export-all use each workspaces/ID member here; the outer container is verified by daemon.restore_all. Source data remains untouched. Full replay validation happens during restore/register.

### `workspace.restore`

[Request and result contract](api/workspace.restore.md).

The workspace ID comes from the export; it must not already be registered. Verifies/copies/replays complete portable data, publishes the fresh root and registers it CLOSED. Explicitly workspace.open afterward. Restores workspace receipts, resources and conversation history, not the original machine registry.

### `daemon.restore_all`

[Request and result contract](api/daemon.restore_all.md).

roots must map exactly every member ID. All IDs must be absent locally and parents exist. Across filesystems publication is resumable, not an atomic filesystem-wide rename. Retry the original request after partial progress; already installed owned roots are validated/reused.

### `restore.cancel`

[Request and result contract](api/restore.cancel.md).

Uses a NEW own actor/mutation identity to cancel a pending restore. Allowed only when no target is installed or occupied. Releases reservations without deleting files; original receipt becomes {kind:"canceled"}. If any target was published, complete the original retry instead.

## Export captures, jobs and portable contents

A capture records workspace identity, planning revision/head and history head.
A job records its ID, single-workspace/all-workspaces kind, destination, captures,
explicitly omitted IDs, status, attempt number, cancellation flag and any error.
The status is `running`, `completed`, `failed`, `canceled` or `interrupted`; retain
the actual returned job ID rather than inventing one. Exact shapes are in
[export.get](api/export.get.md).

At most 8 active jobs; one export worker writes them in order. Workspaces remain pinned until
jobs finish. Restart treats a private staging directory as incomplete, never as a published
backup. A matching fully verified destination can establish completed after interruption.
Completed is publication history; verify stored output again before relying on its integrity.

A workspace export contains readable Markdown projections, workspace JSON, audit records,
resource versions, and portable/ with canonical data. The portable directory renders
captured planning transactions, history batches and exact blob bytes as logical files.
An export-all container has `manifest.json` and `workspaces/ID/` members.
Restore accepts complete format-8 or released format-6 workspace snapshots.
A complete set must have consistent container and member formats. Unknown formats,
partial containers, extra or missing files, unsafe paths, symlinks and bad hashes reject.
Keep exports outside active workspace roots. Registry receipts/export-job metadata are local;
back up the registry separately if you need that machine's administrative history.

## Transfer a portable tree with Git

One writer at a time, including across machines. To transfer:
1. Finish/cancel active exports; workspace.close and wait for success before copy/commit/pull.
2. Use ordinary Git tools to track the whole closed workspace tree. Include workspace.json,
   HEAD.json, transactions/, blobs/, the generated .gitignore, planning journal files,
   and the managed history directory when present.
   Leave .local/ ignored; keep machine registry/socket/retry files outside the workspace.
3. Hand ownership off explicitly. Clone/pull only while the receiving workspace is closed.
   Register the new copied root, or open its existing registration. Existing registrations
   reject rollback/divergence from the last closed planning/history heads.
4. Inspect recovered context before new work. Do not run independent writers on branches
   and expect a Git merge to reconcile transactions. Local locks cannot fence remote copies.
No Git commands, remote authentication, or distributed history merging run automatically.

## Startup readiness and recovery

Use init/bootstrap with explicit private sibling roots and a matching executable.
Successful readiness means a valid initialize handshake from the intended profile, not
merely an existing socket. The socket-path guard applies across registries and aliases.
Recovery unlinks only its recorded exact socket identity after exclusive ownership and
peer checks; unrecognized, symlinked, replaced, bound and live paths refuse. Never infer
safety from connection refusal or pgrep. If a crash preceded identity recording, choose a
fresh endpoint. Bootstrap reports timeout, child exit and bounded startup log separately.
Timeout is not proof a detached daemon stopped: the temporary supervisor is reaped while
an intended daemon may continue. A tool harness can also kill a spawned child when its
shell ends; distinguish that external lifecycle from product readiness. Preserve logs and
use a foreground terminal or a harness-managed persistent process when diagnosing.


### Concurrent workspace searches

A daemon runs one planning search worker by default. On a multicore machine,
use `workgraph serve ABS_REGISTRY ABS_SOCKET --search-workers 2` to allow two
workspace searches to execute concurrently. Queued workspaces take turns as a
slot becomes available, with arrival order preserved inside each workspace.
Use one worker when CPU headroom is limited. This setting affects `search.query`.

The daemon builds the planning index on a separate OCaml domain after durable
publication. It coalesces writes to each workspace against the newest pending
revision. Ordinary planning reads and write acknowledgements can proceed during
that build. A default search uses the latest completed index. On cold open,
the first search waits for an initial complete index. For a write-then-search
workflow use `freshness: "published"`; the wait belongs to that search.
The returned `index_revision` identifies the searchable state, including
resource versions and coverage. CPU, memory, and the OCaml runtime are shared
across these domains.
