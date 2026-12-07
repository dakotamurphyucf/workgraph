# Validation and limits

Workgraph 0.9.0 qualification includes the integrated source checks, upgrade
from the actual published 0.8.3 binary and installed-platform checks. Use the
matching [release record](releases/v0.9.0.md) for observed results, source identity,
artifact hashes and platform limits. The 2026-10-09 macOS ARM64 [integration
evidence](acceptance/integrated-validation.md) records an earlier release run.

Run the standard checks from the repository root with a matching toolchain:

```sh
./dev build @fmt @runtest @install
```

The tests exercise decoded data and deterministic replay, exact retries after
restart, claims and attempts, resource transfers, review/reconciliation rules,
history retrieval, export/restore and selected storage-failure boundaries. The
suite also exercises grouped planning publication, buffered history and exact
retries, immutable capture reuse, bounded worker admission, search freshness and
coverage, archive eligibility and recovery, and offline conversion with source
preservation. The source archive includes fixtures and examples. The test scripts
use Python's standard library and run locally without model credentials.

Container and native package runs establish the behavior of their exact tested
artifacts. WSL execution and device power-loss behavior require separate evidence.
Process termination and injected syscall errors exercise recovery using a live
kernel and filesystem.

## Upgrade from the published 0.8.3 binary

Use the actual published 0.8.3 executable and a matching candidate executable.
The driver creates disposable registries, roots and exports and exercises both
binaries on local Unix sockets:

```sh
python3 tools/qualify_release_upgrade.py \
  --released /absolute/0.8.3/bin/workgraph \
  --candidate /absolute/0.10.0/bin/workgraph
```

The macOS ARM64 candidate run used the published executable with SHA-256
`9970832f42b6ca6d05dbff6ea698d99d9bd98f4914477143cc45213d96250612`.
It covered startup and explicit open, direct restore of old workspace and
complete workspace-set exports, preserved pins and receipts, restart, and
rollback from the stopped registry and root backups. Repeat the driver against
the exact executable you intend to qualify.

## Installed packages and platform scope

The [AlmaLinux package recipe](almalinux.md) writes `qualification.json` only
after its build checks and independent tarball/RPM runtime checks succeed. That
record identifies the target, version, source identity, artifact SHA-256 hashes,
build checks, runtime results and scope limits. Runtime acceptance checks cover
an installed executable without an OCaml toolchain, dynamic-library resolution,
Git clone/resume, export/restore and history adapter retry/search/payload workflows;
the tarball and RPM executable hashes must match. Check the record and its
matching release artifacts before treating a package as qualified. This page
does not establish a successful AlmaLinux run. Container qualification covers
AlmaLinux userspace on the container host kernel; actual WSL execution remains
a separate check on the intended Windows host.

Test counts are not performance or capacity guarantees. Current bounds are
documented in the [API reference](api.md#storage-and-ownership) and
[format contract](../skills/workgraph/references/compatibility.md). Configured
retention archives eligible records while preserving their durable history.
[Migration](migration.md) covers automatic first-open upgrade from format 6 and
offline conversion from format 6 or the released 0.6.2 workspace representation.
Actor/run names provide local attribution, not authentication. The harness must
honor ownership before external writes and enforce provider token/time spending.
