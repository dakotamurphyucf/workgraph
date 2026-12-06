# Install and operate Workgraph

Workgraph 0.10.0 uses application API 0.7, registry format 5, workspace/export
format 8 and history batch format 2. Before upgrading, resolve uncertain writes
with the old executable and back up the stopped registry and all registered roots.
The new daemon upgrades a format-6 workspace on first open. The released 0.6.2
workspace representation uses the offline converter. Install the matching
client/daemon and complete [agent skill](agent-skill.md). [Upgrade procedure](migration.md) · [Release notes](releases/v0.10.0.md)

Workgraph is a standalone early preview. It needs no hosted service, model
key, or account. The daemon and CLI are the same executable. All paths supplied
to it are absolute, and workspace/export destination parents must already exist.

To grant network access in v0.10.0, follow [HTTPS deployment and client setup](remote-https.md). The same executable runs the gateway as a second process beside the daemon.

## Install locally

For a source build, install opam, a C toolchain, make/pkg-config, and Python 3,
Git, OpenSSL and jq for the test suite. If opam is new, initialize it without creating a
default compiler:
`opam init --bare --no-setup`. From an extracted source directory, provision a
dedicated switch without changing the global default:

```sh
workgraph_toolchain="$PWD/../workgraph-toolchain"
opam switch create "$workgraph_toolchain" ocaml-base-compiler.5.3.0 --no-switch
opam pin add --switch="$workgraph_toolchain" --yes --no-action dune 3.21.1
opam install --switch="$workgraph_toolchain" . --deps-only --with-test -y
export WORKGRAPH_OPAM_SWITCH="$workgraph_toolchain"
./dev build @fmt @runtest @install
./dev install --prefix "$PWD/../workgraph-install"
../workgraph-install/bin/workgraph --version
```

Direct dependencies are pinned in `dune-project`/generated `workgraph.opam`; Dune
requires at least 3.21. Select an existing matching switch with
`WORKGRAPH_OPAM_SWITCH` if one is already provisioned. `./dev` never installs
dependencies or changes a switch default. The repository's
[engineering standards](../engineering-standards.md) govern development.

`python3 tools/package.py NEW_ABSOLUTE_DIRECTORY` creates local source archives,
file manifests and `SHA256SUMS`; it does not build or publish anything. Supplying
`--binary ABS_EXECUTABLE --platform PLATFORM --notices DIRECTORY` also packages an
existing native executable with its dependency license texts and inventory.
Use notices from the toolchain that compiled the binary; the AlmaLinux recipe
collects these automatically. Check the tool's `--help` for supported labels and
[validation](validation.md) for executed platform evidence. A platform label alone
does not qualify a binary. Native bundles contain `bin/workgraph`; verify their
checksums and use a binary matching the target OS, architecture and runtime.

## Bootstrap v0.10.0 preview

<a id="candidate-bootstrap"></a>

Install a [matching package](../README.md#published-packages-and-matching-documentation)
or build from source as above. These bootstrap commands create fresh private
sibling roots, registry, socket, contexts and journals. `WG` must name the matching
0.10.0 executable. To keep an existing installation, follow the [upgrade guide](migration.md).

```sh
WG="$PWD/_build/default/bin/main.exe"
WG09_STATE="$HOME/.local/state/wg09"
umask 077
mkdir -p "$WG09_STATE/agent/requests"
"$WG" --version
"$WG" init --context "$WG09_STATE/agent/context.json" \
  --socket "$WG09_STATE/wg.sock" --workspace-id demo09 --actor-id operator \
  --root "$WG09_STATE/workspace" --name 'Preview workspace' \
  --request-directory "$WG09_STATE/agent/requests" \
  --start-daemon true --registry "$WG09_STATE/registry" \
  --daemon-log "$WG09_STATE/daemon.log"
"$WG" --context "$WG09_STATE/agent/context.json" workspace overview
```

Use a fresh `WG09_STATE` when any of these identities already belongs to another
setup. On WSL keep it on Linux storage. Shorten the private socket parent if needed
for the OS path limit. For a persistent foreground session, instead run serve in a
terminal/harness-owned process and omit init's daemon-start fields. Some harnesses
terminate children when a shell ends; check the initialize response and log rather
than assuming that is a product startup failure. Bootstrap timeout also does not
prove a detached daemon stopped.

Startup serializes socket-path ownership across different registries and parent
aliases. Only the exact recorded socket inode can be recovered under its exclusive
guard and peer checks. Unknown, symlinked, replaced, bound and live paths refuse.
Connection refusal, a PID guess and a registry lock are insufficient. Preserve
logs and choose a fresh endpoint when ownership is uncertain; never delete locks
or data to force startup. See [administration](../skills/workgraph/references/administration.md).

## Runtime layout

The workspace descriptor and new export manifests use format 8. A format-6
root can contain a loose prefix of planning transactions, history batches and
blobs. The daemon verifies that prefix before publishing a format-8 descriptor.
To convert into a separate root, use the [offline helper](migration.md#convert-offline-to-a-separate-root).

Live planning writes append to `planning.journal.v1.wgs`. Keep the planning
journal and its `planning.journal.v1.json` marker together with the rest of the
workspace in a stopped backup. `HEAD.json` and `transactions/` hold the loose
prefix. A portable export renders the captured revision as a logical HEAD,
transaction files, and content-addressed blobs.

For live history, include the entire `history/` directory in a stopped backup.
The first segment is `history/journal.v1.wgs`. Once a segment reaches 256 MiB,
the next group starts a numbered file such as `history/journal.v1.000001.wgs`.
The file `history/journal.v1.json` identifies the sealed segments, their final
lengths and their logical heads. A migrated or restored root can also contain loose
batches and a `history/HEAD.json` representing its imported prefix. Use the
session API for the current head, or export the workspace for a file-by-file
snapshot of every committed batch.

`skills/workgraph/scripts/serve-local.sh` is an editable foreground configuration example. Set
`WORKGRAPH_EXE`, `WORKGRAPH_RUNTIME`, and `WORKGRAPH_REGISTRY`, then invoke it with
`sh`. Use a short private socket directory to fit macOS's Unix socket path limit.
The socket is mode 0600. Use private local directories owned by the running user.
The application is not an authentication boundary among clients of that user.

The registry stores machine-local paths, open/closed intent, administrative receipts,
creation/restore intents, export jobs and local retention policy. Each workspace's custom root contains
`workspace.json`, `HEAD.json`, `transactions/`, `blobs/`, `.gitignore`, and private
`.local/` locks/staging. Workspace roots and active export/restore destinations
must be disjoint from each other and from the registry; use sibling directories.
Admission resolves existing symlink ancestors before checking overlap. Canonical
storage directories must remain real directories. Detecting replacement fences
the owner until close/recovery; repairing a path does not reactivate that owner.
Actor/run names provide attribution and claim fencing, not OS access control.

Start with `workgraph serve /registry /socket`. Stop with Ctrl-C, SIGTERM, or
`workgraph daemon shutdown /socket`. Shutdown drains admitted writes and buffered
transcripts, and cancels or drains active exports. After an ungraceful stop, recovery verifies every registered
open root independently. Check `workgraph daemon health /socket`; one quarantined
workspace does not prevent healthy workspaces from opening. A failed daemon may
leave a socket pathname; startup's ownership checks distinguish stale paths from
live listeners. Do not remove another running daemon's socket or lock files.

Use the [API reference](api.md) and `workgraph --help` for named fields, raw JSON,
saved requests and timeouts. Stdout is machine JSON; diagnostics are on stderr.
`workspace.close` preserves closed intent across restart. `workspace.unregister`
removes the registration without deleting data. A moved closed root can be
registered at its new path while preserving identity and ancestry checks.

## Set workspace capacity

Close the workspace to release its writer lock, then read and edit its capacity
profile. The daemon uses the new profile the next time it opens the workspace.
The commands below use an existing operator context with a request directory
and a separate private working directory.

```sh
"$WG" --context "$CONTEXT" workspace close
"$WG" capacity show --root "$WORKSPACE_ROOT" > "$PRIVATE/capacity-current.json"
jq '.limits.history_commits = "2000000" | .limits.session_sequence = "500000"' \
  "$PRIVATE/capacity-current.json" > "$PRIVATE/capacity-next.json"
"$WG" capacity set --root "$WORKSPACE_ROOT" --profile "$PRIVATE/capacity-next.json"
"$WG" --context "$CONTEXT" workspace open
"$WG" --context "$CONTEXT" request workspace.metrics
```

`capacity defaults` prints a complete profile with the original defaults. Keep the
version and every meter in the JSON. Values are positive decimal strings measured in
the units returned by `workspace.metrics`. `history_commits` counts hot journal
commits and `session_sequence` bounds the event sequence within each session. A
session append can consume several event positions while writing one history commit.
The workspace's `session_sequence` meter reports the highest hot session position.
Encoded history batch bytes have a separate quota.

On a stopped format-6 root, `capacity show` reads the default profile. `capacity set`
takes the writer lock and upgrades the verified descriptor with the new capacity
profile. Make the pre-upgrade backup before setting capacity on an older root.

Reopening after lowering a quota preserves the data and exact receipts already
committed. The affected meter shows the full usage, zero remaining allowance and
100% reported utilization while over quota. Growth on other meters can continue
subject to their own checks. The hard storage bounds are 10 million history commits,
10 million event positions per session and one million planning revisions. The
profile also validates each configured entity, byte and upload maximum independently.
Per-request limits and portable export limits apply separately. A complete portable
export is bounded by its 64 MiB manifest, roughly 500,000 files, 1 GiB per file and
4 GiB aggregate size. Verify exports at the sizes you intend to restore.

## Archive eligible workspace data

Retention starts disabled. Capacity meters and health warnings are available before
you enable it. Create and protect a dedicated archive directory outside the registry
and workspace roots. Keep that path available for archive access and stopped backups.
The destination can use another filesystem. A destination on the source filesystem
can free hot journal capacity while using the same underlying disk space.

To pause automatic archival, save the policy with `enabled: false`. Omitting
`destination` keeps the configured path, so archived records remain readable.
Keep your pins and other settings in the policy you save. Once a workspace has
archived records, changing or clearing its archive destination is rejected.

Write a private parameters file such as the following with the actual destination.
The defaults target 30 days of inactivity, 80% high and 65% low watermarks, 32
items and 128 MiB copied per job, with 1 GiB of free space reserved. The workspace
retention policy is local to its registry registration.

```json
{
  "policy": {
    "enabled": true,
    "destination": "/absolute/workgraph-cold/demo",
    "high_percent": "80",
    "low_percent": "65",
    "min_age_days": "30",
    "max_items": "32",
    "max_bytes": "134217728",
    "reserve_bytes": "1073741824",
    "pinned_sessions": ["keep-session"],
    "pinned_tickets": ["keep-ticket"]
  }
}
```

```sh
"$WG" --context "$CONTEXT" request workspace.retention_configure \
  --params-file "$PRIVATE/retention.json"
"$WG" --context "$CONTEXT" request workspace.retention_preview
"$WG" --context "$CONTEXT" request workspace.retention_run
"$WG" --context "$CONTEXT" request workspace.retention_status
```

Preview shows the candidate cohort, exclusions, estimated reclaim and observed free
space before a manual run. A manual run bypasses the watermarks while preserving the
age, eligibility, pins, budgets and space checks. Automatic jobs consider hot history
commits, encoded history bytes and hot ticket count. Review each job's result for
actual reclaimed bytes and any cleanup error. A queued receipt acknowledges the job's
identity. Read status for completion or failure, and retry the saved mutation to
recover its exact initial receipt. The daemon resumes a durable queued job on restart
after it opens the workspace.

The daemon checks for maintenance every five seconds. It handles one archive job
at a time and probes one eligible workspace per tick. Automatic passes for a
workspace have a 60-second cooldown. A manual request queues a job for the
scheduler. A job's elapsed time includes waiting for its turn.

For history, the daemon captures eligible records, copies and verifies archive
objects on a separate domain, then publishes a durable catalog before removing
replaced hot segments. Planning can continue during the copy. Capture and final
publication use the serialized dispatcher and can delay writes, including writes
to another workspace. At those boundaries, existing history readers can finish
and a new read on the affected workspace may receive a retryable conflict.

Only already archived sessions and eligible terminal tickets with known activity
can be selected. Open sessions, active or unknown associated work, explicit retain
pins and recent activity protect records. Session archive closes a session to new
events. Retention then archives selected data while preserving IDs, lifetime journal
positions, pinned captures and retry receipts. Default History search covers hot data.
To include archived text, call `history.search` with `include_cold: true` and check its
coverage. Direct archived payload reads and `workspace.ticket_archive` need the
verified archive material. A missing cold volume can make these reads unavailable
while ordinary planning work remains accessible.

Keep both the workspace and the external archive when taking a stopped backup.
Verify a complete portable export while the cold volume is available. Portable History
exports copy committed payloads, including cold bytes, and rehydrate History into a
fresh workspace. These restored records count toward hot History occupancy until
archived again. The capacity profile travels with the workspace. Reapply the local
maintenance policy to schedule future jobs and supply the external ticket archive
destination if you need its verified projections.

[Retention acceptance](acceptance/workspace-retention.md) records the exercised
restart, quota, archive and restore cases.

## Failure and retry procedures

| Result | Action |
| --- | --- |
| `Conflict`, `Stale_claim`, `Already_claimed` | Read current context/revisions; resolve ownership/preconditions before a new mutation |
| `Blocked`, `Dependency_cycle` | Inspect readiness/blockers and repair the plan explicitly |
| `Storage_unavailable` | Correct disk space, permissions or filesystem availability; preserve the original request |
| `Outcome_unknown` for a workspace | Close/open to recover (or restart), inspect `workspace receipt`, retry the exact saved request |
| Registry write fence/unknown outcome | Restart the daemon, inspect `registry receipt`, retry its original request |
| `Idempotency_conflict` | The key already names different content; find the original request/receipt before deciding on new work |
| `Corrupt_store`, `Unsupported_version` | Preserve evidence and recover a known-good portable copy; do not edit HEAD to guess a rollback |

`--save-request` writes/syncs an exclusive request file before transmission. Keep
it and use `workgraph retry /socket /saved-request.json`; retries preserve identity.
A lost response does not cancel admitted work. A stored receipt is authoritative;
missing in-memory data in a fenced workspace is not proof of absence. The CLI
does not automatically retry writes or generate replacement IDs after failure.

For corruption, stop writing, preserve the entire affected root (including orphans
and diagnostics), inspect health/logs, and verify a backup. Restore a verified
export into a new root. Do not delete history/blobs or rewrite registry/HEAD JSON
to make validation pass. Hashes detect inconsistent content but do not authenticate
someone with write access to the complete directory. Orphan transaction/blob and
abandoned export/restore stages are retained; there is no garbage collector.

Pending create/restore intents reserve their identities and roots. After fixing
storage, retry the exact request. A partly installed multi-root restore is resumable;
it is not one atomic filesystem transaction across disks. `restore.cancel` releases
an intent only when no target has been installed or occupied. It deletes no data.
See the [API reference](api.md#export-and-git-handoff) for full
restore/retry/cancel command spelling.

## Backups, restore and Git handoff

Start `workspace export` or `daemon export_all` with saved administrative requests.
Poll `export get` until completed, then `export verify`. Exports capture committed
immutable revisions while writes continue. Active exports pin source workspaces.
The manifest contains readable projections plus a complete `portable/` tree with
history, receipts and every resource version. Partial export-all explicitly lists
omissions and cannot be restored as a complete set. A staging directory is never
a completed export; use the published destination and manifest.

`workspace restore` requires a fresh root and a workspace ID absent from the local
registry. `daemon restore_all` requires explicit fresh roots for exactly the complete
export's IDs. Restore verifies manifests, replays canonical events and checks blobs,
then registers the roots closed. Open explicitly. `export verify` checks inventory/
hashes; its `canonical_state_validated:false` distinguishes that check from restore.
Back up the registry separately when preserving local job/administrative history;
workspace portability does not depend on carrying that registry to a new machine.

For Git, close and wait for success before commit/copy/pull. Track only the portable
workspace tree; `.local/` stays ignored. Clone on the receiving machine and register
the copied root with its local registry. Hand writer ownership off explicitly:
advisory locks protect one filesystem, not disconnected copies. Never run two
independent writers and expect a later Git merge to reconcile their transactions.
An existing registration rejects reopening a head that does not descend from its
last closed head. A fresh clone has no previous local head to compare against.

See [format and durability](../skills/workgraph/references/compatibility.md) for the current schema, rejected
format changes and recovery guarantees, the [API reference](api.md#storage-and-ownership)
for admission limits, and [validation](validation.md) for executed checks and
platform coverage.

### Queued reads on write-heavy workspaces

To prioritize an old ticket context or list request while a durable write
is still syncing, start the daemon with the following option.

```sh
workgraph serve "$REGISTRY" "$SOCKET" --promote-waiting-reads
```

This opt-in policy improved ticket tail
latency in Linux VM trials and had mixed results on macOS. Compare ticket and
write p95 on your host before adopting it. [Behavior and measurements](acceptance/queued-ticket-reads.md)

### History acknowledgement policy

`workgraph serve "$REGISTRY" "$SOCKET"` accepts transcript appends into memory
and publishes them together in the background. To wait for disk on every
history append, start the daemon with `--history-durability durable`.
The setting applies to every workspace and client of that daemon. Stop and
restart the daemon to switch policies. The stored journal format is the same.

Clients send `session.append` with the same parameters in both modes. A pending
acceptance carries `meta.durable: false` and the session ID. A committed receipt
carries `meta.durable: true`, event references and the `through` watermark. A crash
can lose the unpublished tail. Importers that advance a durable cursor keep the
request and retry its exact identity until they receive the committed receipt.
The pending buffer bounds both requests and bytes. Capacity refusal returns `Blocked`
before acceptance. Planning mutations, session creation and session archival always
wait for publication. [Client recovery](history-integration.md)

### Grouped writes on busy workspaces

The daemon groups eligible writes already queued for the same workspace by default.
Add `--individual-planning-writes` to `workgraph serve` to sync each request separately.
Each committed request keeps its own revision, receipt and exact retry identity.
The journal sync covers the whole group, including any new inline resources.
A lone write starts immediately in either mode. Defaults allow 64 members, 4 MiB
of encoded transaction data and 32 MiB including inline blobs per group. Use
`workgraph help serve` for tuning limits. The daemon can replay older groups
regardless of its current group settings.
[Journal behavior and measurements](acceptance/planning-journal.md)

### Search freshness and concurrency

Workspace search indexing runs after durable planning publication. Default
`search.query` uses the latest completed index. Set `freshness: "published"`
to wait until it covers the revision observed at search admission. The resulting
`index_revision` and resource coverage describe the searched capture. The daemon
uses one search worker by default. `--search-workers 2` permits two concurrent
workspace searches on a host with CPU headroom. Use `count_mode: "bounded"` when
only one page and its continuation are needed. [Search behavior and measurements](acceptance/workspace-search-index.md)
