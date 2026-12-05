# Transaction integrity and reconnect recovery under scale changes

The focused real-daemon suite exercises transaction and storage invariants on
the 0.8.3 baseline, the isolated capacity candidate, and the integrated
single-daemon scale candidate. Each test uses a fresh registry and workspace.

| Contract | Real-daemon observation |
| --- | --- |
| Single winner | Two claims using the same expected revision race on separate connections. One succeeds, a current reader sees that winner, and stale ownership cannot complete the ticket. Overlapping coordinated starts also yield one winner with atomic path state. |
| Atomic batch and read-after-ack | One acknowledged batch publishes a project, ticket, comment, and resource at revision 1. Separate current requests immediately see the ticket and resource. A cyclic batch leaves the revision unchanged and its new ticket absent. After a daemon kill and restart, the exact acknowledged batch replays its original result. |
| Lost reply and restart | One test disconnects immediately after sending a mutation. Another monitors the durable receipt from a different connection, then closes the original connection with the response unread. After a daemon kill and restart, retry returns the complete stored result at the same revision. |
| Uncertain-write fencing | An unprivileged daemon writes the prepared transaction while the workspace root disallows the HEAD replacement. HEAD stays byte-identical. Current reads see the previous revision, and receipt lookup and later writes return `Outcome_unknown`. Restart excludes the orphan transaction and permits a single commit with the original mutation identity. Separate tests exercise pre-publication storage failure and external workspace or registry HEAD changes. |
| Pinned reads and export | A pinned history read retains its exact bytes and captured history head while concurrent readers, a history append, and a planning mutation proceed. A background export retains the captured revision through new writes. Restore replays planning and history receipts and binary versions from the exported workspace. |

Run the same fixtures against any built daemon. `binary` points to the daemon
under test. `fixtures` points to the Dune `test` output from a build of the
qualifying source.

```sh
./dev build bin/main.exe test/client_workflow.exe test/platform_fixture.exe test/store_fixture.exe
binary="$PWD/_build/default/bin/main.exe"
fixtures="$PWD/_build/default/test"
python3 test/integration.py "$binary" "$fixtures/client_workflow.exe" \
  "$fixtures/platform_fixture.exe" "$fixtures/store_fixture.exe" -v \
  Integration.test_claim_race_and_fencing \
  Integration.test_atomic_batch_durable_retry_and_rollback \
  Integration.test_immediate_disconnect_and_retry \
  Integration.test_lost_mutation_reply_retry_after_restart \
  Integration.test_failed_head_publication_fences_until_restart \
  Integration.test_write_failure_preserves_published_state \
  Integration.test_external_head_edit_fences_writes \
  Integration.test_registry_external_edit_fences_all_mutations \
  Integration.test_background_export_captures_revision_while_mutations_continue \
  Integration.test_restore_replays_full_history_receipts_and_binary_versions
python3 test/history/concurrency_test.py "$binary" -v
python3 test/history/socket_test.py "$binary" -v
python3 test/coordination/socket_test.py "$binary" -v
```

On macOS 14.5 ARM64, the same 14 fixtures passed on each executable:

| Executable | SHA-256 | Passed |
| --- | --- | ---: |
| Release 0.8.3, commit `3098a0c` | `9970832f42b6ca6d05dbff6ea698d99d9bd98f4914477143cc45213d96250612` | 14 |
| Isolated capacity candidate | `f901db9e2d311c4a953ed374fa48cbfe29710db4b1f3f3cd0b643fb65bbe4c1c` | 14 |
| Integrated validation candidate | `f2aaf40b00798b9eb27fbdd11e248808defea188e48ff3beec8e5d769a817088` | 14 |

The permission-based HEAD failure runs under an unprivileged account.

## Linux publication fault matrix

The native Debian 12 aarch64 candidate passed all 60 POSIX syscall fault cases.
The initial executable SHA-256 was
`08f25161f35e42f6b1195b37a60b37abd6f537edcb4651e06ef7f5fcb102bb24`.
All 60 cases also passed on the reviewed native candidate, SHA-256
`d8e794404eea662578c41afb81a3dd4d1947b50c6b43b3dbb7e905d0f896c486`.
Both builds used OCaml 5.3.0, Dune 3.23.1 and ocamlformat 0.28.1 with the
installed dependency closure from the local Linux toolchain. Both executables
reported Workgraph 0.9.0.

The matrix verified interception at 15 publication boundaries with before and
after timing, using both syscall error and process-exit actions. On restart,
54 cases found an absent receipt and six found a committed receipt. The
committed cases were failures after HEAD rename and around the final directory
sync. Every case reached exactly revision 1 after retry, and a second retry
returned the same complete result. With a built Linux candidate, run:

```sh
mkdir -p scratch/fault-qualification
cc -shared -fPIC -O2 -Wall -Wextra \
  -o scratch/fault-qualification/shim.so bench/fault_shim.c -ldl
python3 bench/fault_matrix.py "$PWD/_build/default/bin/main.exe" \
  "$PWD/scratch/fault-qualification/shim.so" \
  "$PWD/scratch/fault-qualification/results"
```

This exercises process and syscall faults. Physical power-loss behavior remains
outside these measurements. The initial local emulator stopped the pinned AlmaLinux 10 x86_64 image before toolchain setup because its CPU lacked x86-64-v3 support. Later local packaging checks used QEMU with x86-64-v3 support. Native x86_64 release qualification is a separate check.

A companion Linux regression checks adoption of visible Planning and History
files after interrupted publication. It injects a second sync failure during
adoption and checks that a successful retry returns the original exact receipt.
The matrix also checks rejection of altered files and successful reuse of a
committed History blob by a forked session. Run it with the same shim and a fresh
output directory.

```sh
./dev build bench/recovery_fault_probe.exe
python3 bench/recovery_faults.py "$PWD/_build/default/bench/recovery_fault_probe.exe" \
  "$PWD/scratch/fault-qualification/shim.so" \
  "$PWD/scratch/fault-qualification/recovery-results"
```

The reviewed aarch64 executable was also packaged with 126 dependency notices.
The native archive SHA-256 was
`9ae727826aae8391fbcf9435a2647104b25d00de9be4095fb1131ba88914a18f`.
In a fresh Ubuntu 24.04 aarch64 container with networking disabled and no OCaml
or native build tools, the source and native archive pair verified and extracted
successfully. The installed executable matched the reviewed candidate digest,
all 273 generated reference files checked against its 270 methods, and the
22 installed CLI checks and four-event history recovery passed.
