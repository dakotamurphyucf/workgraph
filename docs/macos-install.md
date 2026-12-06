# macOS ARM64 native installation

Workgraph 0.10.0 uses application API 0.7, workspace/export format 8 and
history batch format 2. Before replacing the old package, follow the [upgrade
procedure](migration.md) to settle uncertain writes and back up your stopped
registry and all registered workspace roots. The 0.10.0 daemon upgrades a format-6
workspace on first open. The released 0.6.2 representation uses the offline
converter. Install the matching [agent skill](agent-skill.md) and optional UI
if used. [Release notes and verification scope](releases/v0.10.0.md)

Read the exact macOS deployment target and tested OS from the matching
qualification record. Developer ID signing, notarization and downloaded
Gatekeeper launch need their own evidence.

## Install v0.10.0 preview

When published, download the matching archive and qualification evidence from the
[v0.10.0 release](https://github.com/dakotamurphyucf/workgraph/releases/tag/v0.10.0).
For a candidate checkout, use the [source build](../README.md#build-the-current-checkout-from-source)
or the local archive procedure below.

The native archive is intended for Apple Silicon Macs. It contains the executable,
complete offline guide and references, examples, dependency license texts and a
file-hash manifest. Running the executable does not require opam or OCaml.
Packaging does not publish release assets.

Download the v0.10.0 preview archive and its checksums from the release, then
verify the selected archive before extracting it. The release's `SHA256SUMS`
also lists other assets, so select exactly this archive's entry:

```sh
set -eu
mkdir -p "$HOME/Downloads/workgraph-0.10.0"
cd "$HOME/Downloads/workgraph-0.10.0" || exit
WORKGRAPH_RELEASE="https://github.com/dakotamurphyucf/workgraph/releases/download/v0.10.0"
curl -fLO "$WORKGRAPH_RELEASE/workgraph-0.10.0-macos-arm64.tar.gz"
curl -fLO "$WORKGRAPH_RELEASE/SHA256SUMS"
awk '$2 == "workgraph-0.10.0-macos-arm64.tar.gz" { print; count++ }
     END { if (count != 1) exit 1 }' SHA256SUMS > macos.SHA256SUMS &&
  shasum -a 256 -c macos.SHA256SUMS &&
  tar -xzf workgraph-0.10.0-macos-arm64.tar.gz &&
  ./workgraph-0.10.0-macos-arm64/bin/workgraph --version
```

The version must print `0.10.0`. Check the release's macOS qualification JSON
and evidence archive for the source identity and actual macOS version tested.

Keep the extracted directory together so relative guide links remain usable. A
TLS-enabled archive also loads its own `lib/libgmp.10.dylib` from that directory.
The archive includes the corresponding GMP source in `third-party-source/` and
license texts in `THIRD_PARTY_NOTICES/gmp/`. The executable does not need a
separate Homebrew or GMP installation. To use a compatible replacement for the
shared library, put it at the same path and apply an ad-hoc signature with
`codesign --force --sign - lib/libgmp.10.dylib` in your extracted directory.
Add its `bin` directory to your PATH if desired. The complete agent skill is bundled
at `skills/workgraph/`; follow [skill installation](agent-skill.md) to copy it
into your harness. Git is needed for Git workflow examples. The optional WGX
viewer uses Bash and jq; its interactive dashboard and dependency tree need
Python 3.10+. Use `brew install jq python` if needed, then follow the
[WGX setup](../README.md#watch-agents-work). Python is also used by example
and qualification drivers, not by the executable itself.

After installation, `workgraph init --help` and `workgraph help request.ask`
work offline. The bundled [agent CLI contract](../skills/workgraph/references/cli-contract.md) covers
context setup, saved exact retries and the API 0.7 contract. Its
[communication reference](../skills/workgraph/references/communication-evidence.md) shows how to ask a
question and atomically publish an answer.

Startup holds an exclusive socket-path ownership guard. Recovery removes only
the exact recorded native socket identity after ownership/peer checks; foreign,
live, replaced or unknown paths refuse. Connection refusal alone grants no cleanup
authority. Preserve locks and managed data, and choose a fresh private endpoint
when ownership is uncertain. See [administration](../skills/workgraph/references/administration.md).

## Building and qualifying a local archive

Use an Apple Silicon macOS host with the Xcode command line tools, GNU M4, Bash,
Git, Python 3.10+ and an already provisioned matching opam switch. Set `M4` to its
absolute path if it is outside PATH. The script checks OCaml 5.3.0, Dune 3.21.1 and ocamlformat
0.28.1 before building; it never changes switch selection or global defaults.
The output directory must be an absolute path that does not exist:

```sh
WORKGRAPH_OPAM_SWITCH=default packaging/macos/build.sh "$PWD/dist/macos-arm64"
```

The script runs `./dev build @fmt @runtest @install`, exports exact toolchain
metadata and collects upstream notices. It builds the bundled GMP shared library
from pinned upstream source, relocates and ad-hoc signs staged Mach-O files, and
checks architectures and deployment targets. The inspection allows system
libraries and the one bundled loader-relative GMP dependency. It
then builds the source/native archives and runs the installed daemon/socket,
lifecycle, Git resume, export/restore and history-recovery examples. Archive
checksums, full command logs and machine-readable reports are retained in output.
`qualification.json` is written only after the installed checks pass; it binds the
source identity, executable SHA256 and archive hashes. The archive's embedded
`QUALIFICATION.json` records inspection before runtime qualification and therefore
uses `status: inspection-only` rather than claiming the later runtime result.

Qualification validates safe regular archive members, exact manifests and hashes,
complete source/native guide agreement and all declared dependency notice hashes
before extracting or executing the package. To repeat installed qualification for
existing archives in a fresh evidence directory:

```sh
packaging/macos/qualify.sh "$PWD/dist/macos-arm64/archives" "$PWD/scratch/macos-runtime-recheck"
```

`evidence/native.json` records the actual minimum deployment target embedded by
the linker and the macOS version tested. A linker deployment target is not proof
of qualification on that older OS. Inspect each artifact's evidence before
claiming support for a specific version. ARM64 is the only macOS architecture.

Runtime checks use `env -i`, a fresh HOME, `/usr/bin:/bin` PATH and no opam/OCaml or
DYLD overrides. The qualification driver may use an absolute Python path. The
host's development toolchain remains physically installed. The Mach-O
inspection confirms that no load path points to Homebrew or the opam switch.

The packaging scripts apply ad-hoc signing and record it in the inspection.
Launching a locally
extracted archive does not qualify Gatekeeper behavior for a browser download;
that behavior remains untested unless separately recorded. There is no installer
package or automatic background service setup.

## CI and periodic durability checks

The Linux and macOS workflows provision private opam roots with the same fixed
repository tree, OCaml 5.3.0, Dune 3.21.1 and ocamlformat 0.28.1. They do not use
or change developer switches. Linux's scheduled/manual job additionally compiles
`bench/fault_shim.c` and runs `bench/fault_matrix.py`, a finite 60-case selection
covering write, sync and rename boundaries before/after interception with error
or process-exit outcomes. It also runs `bench/recovery_faults.py` to check retry
and restart when an interrupted Planning or History publication leaves files
visible. The step has a 15-minute bound and preserves JSON and per-case daemon
logs. Hardware power-loss behavior requires separate qualification.
