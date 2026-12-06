# Upgrade an existing Workgraph installation

Workgraph 0.10.0 writes workspace and export format 8. Application API 0.7,
registry format 5, planning transaction format 5 and history batch format 2
retain their identifiers. Check the `version` field in `workspace.json` to
choose the upgrade path.

| Source | Upgrade path | History pins |
| --- | --- | --- |
| Format 6 live root, including 0.8.3 | Start 0.10.0 with the existing registry and root paths. Each registered workspace upgrades on its first successful open. | The existing heads, timestamps, receipts and read pins are preserved. |
| Format 6 live root that must stay available to the old binary | Use `workgraph migrate --from workspace-6` to create a format-8 copy in a separate root. | The existing heads, timestamps, receipts and read pins are preserved. |
| Format 5 live root from Workgraph 0.6.2 | Use `workgraph migrate --from 0.6.2` to create a format-8 copy in a separate root. | The helper adds nullable timestamps and reports the replacement history pins. |

Format 7 was an internal history-only candidate. Its test roots and exports
require the matching candidate executable.

An existing v0.9.0 workspace already uses format 8. Install v0.10.0 and reopen the same registry and roots. Adding a network gateway is optional and requires separate operator configuration.

## Prepare and rehearse a format-6 upgrade

1. Keep the matching old executable, optional UI, skill and launch configuration.
   Pause harnesses, SSH clients, companion writers and other automated launchers.
   Use the **old executable and daemon** to resolve uncertain mutations with their
   exact saved requests. Inventory every registered workspace, including closed
   workspaces and roots outside the registry's parent. Record each root's open
   intent, relevant heads and receipts, and any active export or restore job.
2. Finish jobs you need and save the result of export verification while the old
   daemon can still read its exports. Shut the daemon down gracefully and confirm
   exit before copying files. Make a consistent, private backup of the complete
   stopped registry and every registered workspace root. Keep the original
   absolute paths and permissions in the backup inventory. Back up contexts,
   exact request journals, exports, any separately stored archive data and the
   companion's local connection state if used. Save the backup outside the live
   data directories. Include dotfiles and treat the backup as sensitive workspace
   data.
3. Rehearse on disposable copies. For an exact multi-workspace rehearsal, start
   the copied registry in an isolated host or filesystem environment that recreates
   the original absolute root paths. The registry records absolute paths. Starting
   just a copied registry against those paths on the same host can upgrade the live
   roots. On a single host, use a fresh rehearsal registry and socket, and register
   only the copied roots at their distinct paths. That rehearsal checks workspace
   replay and conversion. Use the isolated full copy to exercise existing registry
   receipts and open/closed intent.

For example, capture the registry listing and shut down the old daemon with an
absolute executable path and the existing socket:

```sh
"$OLD_WG" call "$SOCKET" workspace.list '{}' > "$PRIVATE/workspaces-before.json"
"$OLD_WG" daemon health "$SOCKET" > "$PRIVATE/health-before.json"
"$OLD_WG" daemon shutdown "$SOCKET"
```

## Start 0.10.0 with the existing registry

Install the matching core CLI/daemon and replace the complete bundled agent skill.
If using the optional browser companion, install the paired 0.10.0 companion and
keep its private state directory. Start the new daemon using the existing absolute
registry and socket paths. Restore the previous foreground or service-manager
launch configuration with the matching executable and select the history policy
required by your clients. The explicit durable mode below keeps the prior
synchronous acknowledgement behavior for `session.append`.

```sh
"$NEW_WG" serve "$REGISTRY" "$SOCKET" --history-durability durable
```

In another terminal, check the registry and workspace status before resuming
writers:

```sh
"$NEW_WG" daemon health "$SOCKET"
"$NEW_WG" call "$SOCKET" workspace.list '{}'
"$NEW_WG" --context "$CONTEXT" workspace overview
```

The daemon validates the old root under its writer lock before atomically
publishing the new descriptor. This preserves workspace paths and identities,
planning and history heads, and exact committed receipts. Successful first open
updates `workspace.json`. Subsequent writes activate the journals as needed.
Startup attempts to open the workspaces whose registry intent is open. A closed
workspace stays closed until opened explicitly, and a failed open is reported for
that workspace. Check each intended-open workspace and explicitly verify any
closed workspace you choose to open during the maintenance window. Compare
known planning and history pins, representative request receipts and resource
reads against the old record. Create and verify new format-8 exports before
resuming automated writers. Existing local contexts can keep their socket and
workspace IDs. Update any hard-coded executable paths, remote launchers and
agent skill locations to the new package.

If first open fails, preserve the root and inspect its error before retrying. If
publication was interrupted, restart with 0.10.0 to let it verify the authoritative
descriptor and recover.

**Return to v0.9.0.** Stop the gateway and daemon, reinstall the matching v0.9.0
core and optional UI, and reopen the same registry and format-8 roots. Switch
remote clients back to SSH or use the local Unix socket.

**Return to a format-6 release such as v0.8.3.** Pause clients, stop 0.10.0 and preserve a
separate stopped copy of its data for inspection and any later reconciliation.
Restore the **pre-upgrade** registry and workspace backups to their original paths,
restore the matching old executable and companion, and verify with the old daemon
before resuming writes. A format-6 daemon rejects a format-8 root. Any changes made
after the backup are outside that rollback and need separate reconciliation.

## Old exports and jobs

A stopped registry backup preserves registrations and local administrative
receipts. An export captures workspace data and can be restored into fresh roots.
The 0.10.0 daemon can verify a format-6 workspace export and restore it into a
fresh format-8 root. It can also restore a complete, consistent format-6
workspace-set export to fresh roots. Restore verifies manifest hashes, replays
canonical state and preserves the source export bytes. A partial workspace-set
export can supply complete individual members for single-workspace restore.
Use `export verify` for one workspace export or an individual member. The set's
container and member agreement are checked by `daemon restore_all`.

Export jobs are local to the registry. Job admission records the request. Check
`export get` for its status and verify the published output before relying on it.
On startup the daemon reconciles active jobs against verified destinations that
match the recorded capture. An unpublished or missing destination leaves the job
interrupted. Retrying an old export job requires access to its original workspace
capture and an available destination. Create a new export job for a new capture.
Resolve pending restore intents with the original saved request and retain their
source export, destination paths and owned staging files. Settle uncertain old
administrative operations with the old daemon before upgrading whenever possible.

If you need the older executable as a fallback for a format-6 export, restore it
on that executable in a separate registry and root, then upgrade the resulting
live root. The offline converter accepts a workspace root as its source.

## Convert offline to a separate root

First resolve uncertain writes with the **old executable and daemon**, using
the original saved request files. Stop that daemon before converting. The migration
requires the source writer lock and rejects a root that is still open.

Run the new executable with absolute paths. The destination must not exist, and
neither root may contain the other.

```sh
workgraph migrate --from workspace-6 \
  --source /absolute/old-workspace \
  --destination /absolute/new-workspace
```

The helper validates the original hash chains, transforms history metadata, copies
referenced blobs, and opens the staged output through the ordinary current replay
and integrity checks. It publishes the complete root with an atomic rename that
cannot replace an existing destination, then syncs the parent directory. Success
prints JSON with the workspace identity, unchanged planning head and revision,
old and new history heads, and a mapping for every historical batch digest. The
same report is retained in the new root's `.local/migration.json` ownership record.

Register the verified destination separately in a fresh registry. For example,
start its daemon in one terminal:

```sh
workgraph serve /absolute/new-registry /absolute/new-socket
```

Then register the existing migrated root:

```sh
workgraph workspace register /absolute/new-socket \
  --root /absolute/new-workspace \
  --actor-id migration --mutation-id register-migrated \
  --save-request /absolute/new-request-directory/register.json
```

Point new client contexts at the new socket. The old root and registry remain
available for inspection with the old executable; migration does not delete them.
Do not treat ongoing use of both roots as synchronized workspaces.

## What is preserved

Planning transactions keep their original bytes, sequence numbers, heads, mutation
keys, request hashes and receipts. Entity IDs, retained resource versions and
resource bytes remain unchanged. History session IDs, event sequences, parent
references, event input identity hashes, payload bytes, searchable text,
attachments, resource-version references and typed event evidence pins survive.
Old history receipt metadata is converted with its journal record.

### Additional changes for 0.6.2 sources

Old sessions have explicit null `created_at_unix_ms` and `last_event_at_unix_ms`.
Old append changes have null `committed_at_unix_ms`. Migration does not infer times
from file modification dates, import time or opaque source timestamps. A subsequent
new append records a known last-event time while unknown creation stays null.
Existing source timestamps inside user payloads or provenance remain user data.

History batch bytes change, so their SHA256 hashes and history HEAD change. Use the
reported mapping when explicitly translating a historical read pin; reacquire
pagination captures and cursors. The daemon does not silently alias an old history
head to a new one. Planning heads remain unchanged.

The current API is 0.7. Saved 0.6 request envelopes cannot be retried unchanged
against it. Preserving internal receipt identities does not make old API files
compatible. Resolve uncertain old requests before migration; leave their exact
saved bytes intact.

## Scope and failures

The converter copies committed workspace state and its referenced blobs. It does
not copy uncommitted orphan files, local indexes, heartbeat caches, unfinished
uploads, registry jobs or intents, old exports, or request directories. Registering
into a fresh registry avoids changing old administrative receipt/path bindings.
Generate new exports from the migrated root; do not edit old manifests in place.

Corrupt source hashes or references, unsupported/mixed versions, symlinked
canonical files or directories, held locks, overlapping roots and destination
collisions reject. New required metadata can increase history record sizes; a
source too close to target capacity limits may reject with a capacity diagnostic.
The helper never splits a committed batch or transaction to fit a limit.

An expected error after staging reports an owned staging path and cleanup token.
The source remains intact. Inspect the failure, then remove that unpublished stage
explicitly before starting a new conversion:

```sh
workgraph migrate cleanup \
  --stage /absolute/new-workspace.migrating-TOKEN \
  --owner-token TOKEN
```

Cleanup checks the ownership marker, active migration lock and complete file
allowlist before deleting anything. It refuses unexpected entries, wrong tokens
and published destinations. If creating the ownership marker itself failed, the
error identifies a partial directory and says automatic cleanup is unavailable.
No generic resume operation is provided: after owned-stage cleanup, rerun from the
unchanged source.

If the final rename succeeded but syncing its parent failed, the result is
`Outcome_unknown` and names the published destination. Inspect and verify that
root; never overwrite or delete it to resolve the uncertainty. A normal rerun
refuses an existing destination.
