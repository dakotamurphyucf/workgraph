# Workgraph on AlmaLinux 10 in WSL: install and quick start

This walkthrough installs **Workgraph v0.10.0 preview** inside **AlmaLinux 10
x86_64/AMD64** userspace on WSL. It uses application API **0.7**,
workspace/export format **8** and history batch format **2**. Run the commands in
your AlmaLinux shell as your normal user. The RPM runs without OCaml, opam or
systemd.

The standard AlmaLinux 10 AMD64 image requires an x86-64-v3-capable CPU. Keep
the registry, all workspace roots and the socket on the distribution's Linux
filesystem under your Linux home. Container qualification covers AlmaLinux
userspace on its host kernel. Check the separately reported WSL scope.
[Release qualification](releases/v0.10.0.md#verification-and-platform-scope)

## Preserve an older setup before upgrading

Follow the [upgrade procedure](migration.md) before replacing an existing RPM.
Keep the old executable and finish uncertain requests before shutdown. Back up
the stopped registry, every registered workspace root, contexts, request
journals and exports on the Linux filesystem. Start the matching 0.10.0 daemon
using the existing registry and socket paths. A format-6 workspace upgrades on
first open. A released 0.6.2 workspace needs the offline converter. Restart the
optional companion from the paired 0.10.0 package if used.

For a first installation, continue below and create a fresh workspace.

## Install v0.10.0

When published, download the RPM and checksums from the
[v0.10.0 release](https://github.com/dakotamurphyucf/workgraph/releases/tag/v0.10.0):

```bash
set -euo pipefail
command -v curl >/dev/null || sudo dnf install -y curl-minimal
sudo dnf install -y jq python3

mkdir -p "$HOME/Downloads/workgraph-0.10.0"
cd "$HOME/Downloads/workgraph-0.10.0" || exit

RELEASE="https://github.com/dakotamurphyucf/workgraph/releases/download/v0.10.0"

curl -fLO "$RELEASE/workgraph-0.10.0-1.el10.x86_64.rpm"
curl -fLO "$RELEASE/SHA256SUMS"

awk '$2 == "workgraph-0.10.0-1.el10.x86_64.rpm" { print; count++ }
     END { if (count != 1) exit 1 }' SHA256SUMS > rpm.SHA256SUMS &&
  sha256sum --check rpm.SHA256SUMS &&
  sudo dnf install -y ./workgraph-0.10.0-1.el10.x86_64.rpm

hash -r
command -v workgraph
workgraph --version
```

Do not continue if a download or checksum check fails. Expected executable and
version:

```text
/usr/bin/workgraph
0.10.0
```

The executable uses standard AlmaLinux system libraries. `jq` supports the shell examples and optional WGX viewer. WGX
interactive dashboards and dependency trees also need Python 3.10+; both helper
dependencies are installed above. Follow the [WGX setup](../README.md#watch-agents-work)
to install the two viewer files together.

## Start the daemon and create a workspace

This fresh example uses a private directory on the Linux filesystem under `$HOME`.
For an existing format-6 installation, restart with its existing registry and
workspace paths and verify its workspaces before resuming work. Follow the
[cutover instructions](migration.md#start-090-with-the-existing-registry).

```bash
workgraph init --help
workgraph help request.ask

umask 077
WG_HOME="$HOME/.local/state/workgraph-0.9"
mkdir -p "$WG_HOME"

export WG_CONTEXT="$WG_HOME/agent.json"

workgraph init \
  --context "$WG_CONTEXT" \
  --socket "$WG_HOME/daemon.sock" \
  --workspace-id demo \
  --actor-id agent-1 \
  --root "$WG_HOME/workspace" \
  --name Demo \
  --request-directory "$WG_HOME/requests" \
  --start-daemon true \
  --registry "$WG_HOME/registry" \
  --daemon-log "$WG_HOME/daemon.log"
```

This starts the daemon in the background when needed, creates the workspace,
and writes connection defaults to `agent.json`. Repeating the same setup reuses
the matching workspace and context. The first run requires a fresh workspace
root; do not precreate `$WG_HOME/workspace`.

| Location under `~/.local/state/workgraph-0.9/` | Purpose |
| --- | --- |
| `registry/` | Local workspace registrations and administrative state |
| `workspace/` | This workspace's durable tickets, resources, and history |
| `daemon.sock` | Local client connection socket |
| `agent.json` | Connection and write-attribution defaults for this agent |
| `requests/` | Saved exact write requests for recovery after an uncertain response |
| `daemon.log` | Daemon output and diagnostics |

The request directory is optional, but recommended. With it configured, the CLI
saves durable writes before sending them and prints each saved path to stderr.
Those messages are expected. If a response is lost, retry the exact saved file;
reissuing the creation command creates a new request. A malformed or mismatched
acknowledgement can also leave a write uncertain; keep the same saved identity.
Connection failure before sending is reported separately. See the installed CLI
contract for recovery details.

`WG_CONTEXT` is a shell convenience variable: commands use it only when you pass
`--context "$WG_CONTEXT"` explicitly.

## Create a project and complete a ticket

Run these creation commands once in the new workspace:

```bash
workgraph project create --context "$WG_CONTEXT" \
  --project-id demo-project \
  --title "My first project"

workgraph ticket create --context "$WG_CONTEXT" \
  --project-id demo-project \
  --ticket-id first-task \
  --title "Try Workgraph"
```

Start the ticket and retain the returned ownership token:

```bash
if started=$(workgraph ticket start --context "$WG_CONTEXT" \
  --ticket-id first-task --initial-note "Testing the basic workflow."); then
  WG_TOKEN=$(jq -er '.result.data.token' <<<"$started")
else
  exit 1  # Preserve the exact saved request; do not invent a new retry identity.
fi
```

Record progress, then finish using that token:

```bash
workgraph ticket progress --context "$WG_CONTEXT" \
  --ticket-id first-task --token "$WG_TOKEN" \
  --body "Installation and basic commands work."

workgraph ticket finish --context "$WG_CONTEXT" \
  --ticket-id first-task \
  --token "$WG_TOKEN" \
  --evidence "Created, started, and updated a ticket successfully."
```

The finish response includes `"completed": true` and `ticket_revision` for the
affected ticket. Ownership tokens are visible sequential stale-writer fences, not
credentials; use only your own current actor/run/token. For real work, record what you
actually implemented or verified as the completion evidence.

## Inspect the saved state

```bash
workgraph workspace overview --context "$WG_CONTEXT" --output text
workgraph request list --context "$WG_CONTEXT" --ticket-id first-task

workgraph ticket context --context "$WG_CONTEXT" \
  --ticket-id first-task --output text
```

With context, `request list/get/ask/resolve/...` selects request-domain methods;
`ticket get` also reads the canonical ticket context. For an atomic question and
answer example, read the installed
[`communication reference`](../skills/workgraph/references/communication-evidence.md). Reading or filtering
requests never acknowledges delivery or inbox processing.

Omit `--output text` to receive JSON. In a new terminal, restore the context
variable before running commands:

```bash
export WG_CONTEXT="$HOME/.local/state/workgraph-0.9/agent.json"
```

## Give an agent access

Install the complete skill folder using [skill installation](agent-skill.md).
For example, after copying it to your harness's configured skills directory, its
entry point might be `$HOME/.agents/skills/workgraph/SKILL.md`. The folder includes
its own references, API schemas and scripts.

The v0.10.0 RPM installs the full folder at
`/usr/share/doc/workgraph/skills/workgraph/`. Copy that folder into your harness
using the skill installation instructions above. Keep old skill copies separately;
do not merge them into the current folder.

Give your agent the introduction below, replacing `<your-linux-user>` with your
actual Linux username. It must have shell access inside this WSL distribution
and permission to use your Workgraph socket.

> Workgraph is our local task tracker and persistent memory store. Use it to
> break work into tickets, record progress and decisions, and recover context
> between sessions. Read `/home/<your-linux-user>/.agents/skills/workgraph/SKILL.md` and follow its
> references when needed. Use `/usr/bin/workgraph` with
> `--context /home/<your-linux-user>/.local/state/workgraph-0.9/agent.json`.
> The workspace is `demo`; the project is `demo-project`.

To print the actual connection values for this setup:

```bash
printf 'Executable: %s\nContext: %s\nGuide: %s\n' \
  "$(command -v workgraph)" \
  "$HOME/.local/state/workgraph-0.9/agent.json" \
  "$HOME/.agents/skills/workgraph/SKILL.md"
```

This context identifies one actor, `agent-1`. For multiple cooperating agents,
give each its own actor/context and request directory while sharing the daemon
and workspace. The skill explains optional runs and coordination. After an
upgrade, supply agents with the matching executable and guide. Existing contexts
still point at the same workspace IDs and sockets after a format-6 cutover.
Preserve exact request journals as part of the upgrade backup.

## Stop and restart

Stop the daemon gracefully:

```bash
workgraph daemon shutdown --context "$WG_CONTEXT"
```

Your data remains on disk. Repeat the full `workgraph init` setup block above to
restart and reuse the workspace. Do not repeat the project/ticket creation
commands just to resume work. Shutting down the WSL instance ends its running
processes; run setup again when returning. No automatic startup service is
installed by this guide.

Startup uses an exclusive socket-path guard and recovers only an exact previously
recorded native socket identity after ownership and peer checks. Foreign, live,
replaced or unknown endpoints refuse. A crash before identity publication can
require a fresh private endpoint. Connection refusal or a process-name guess is
not cleanup authority. Preserve locks, logs and managed data; choose a fresh socket
and explicitly update startup/context configuration if ownership is uncertain.

## Platform checks and further information

Before installing a release, check its qualification evidence for passing fresh
AlmaLinux 10 x86_64 container checks of both the RPM and native archive. Actual
WSL execution is a separate environment check. The standard AlmaLinux 10 AMD64
target requires an x86-64-v3-capable CPU.

The [AlmaLinux guide](almalinux.md) includes optional installed-runtime checks
you can run on your WSL instance. See the [operator guide](operator-guide.md)
for backups, exports, Git handoffs, and recovery, and the
[agent guide](../skills/workgraph/SKILL.md) for the full capability overview.

## Optional HTTP viewers

Workgraph's service uses a local Unix socket. A custom HTTP inspector adds its own
network behavior and must be diagnosed separately. If repeated new loopback TCP
connections are slow in a particular WSL networking setup, measure connection reuse
and HTTP keep-alive where the viewer supports it. This is harness/viewer advice,
not a diagnosis of all WSL networks or a change to Workgraph's socket transport.

## Optional browser UI

The [UI installation guide](ui/installation.md#install-a-release) explains the paired
archive and matching `workgraph-ui` RPM. Both run inside AlmaLinux; no Node or opam
is needed at runtime. Start with `workgraph-ui --state-root "$HOME/.local/state/workgraph-ui"
--no-open --port 8765` (on one line), then open the printed URL. Windows-to-WSL
forwarding is configured by the user. A real Windows browser against WSL was not
qualified for this release; native AlmaLinux qualification does not establish that.
