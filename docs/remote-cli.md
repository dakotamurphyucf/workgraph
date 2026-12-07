# Remote CLI over OpenSSH

Run one authoritative Workgraph daemon on its host with the usual private Unix
socket. Remote CLI clients connect to OpenSSH. Each SSH channel runs one forced
Workgraph bridge command and forwards one framed request to the Unix socket.
The daemon's socket, registry, and workspace roots remain on the daemon host.

Use [HTTPS](remote-https.md) for direct remote API access or reverse-proxy deployments. SSH remains available for installations using restricted keys and forced commands.

## Server setup

Install matching Workgraph builds on the daemon and client machines. Configure
OpenSSH to authenticate public keys for a dedicated service account that can
access the daemon's private socket. Keep the account's keys, forced commands,
policy files, binaries, and their containing directories under operator control.
Use a trusted, quiet login shell for the service account. Allow only the
restricted keys for this account, disable password and keyboard-interactive
login, and disable forwarding, PTYs, user RC files and user-controlled environment
inputs. Each authorized key entry uses `restrict` and a fixed absolute command.
See the [OpenSSH authorized keys manual](https://man.openbsd.org/sshd#AUTHORIZED_KEYS_FILE_FORMAT).

```text
restrict,command="/usr/local/bin/workgraph remote-stdio /etc/workgraph/agent-east.json" ssh-ed25519 AAAA... agent-east
```

For each key, create a regular profile file owned by root or the service account
and writable only by its owner. Choose a stable, unique authority ID for this
daemon and registry, such as `planning-01`. Keep it stable across daemon restarts
and change it when replacing the authoritative registry with another one.

```json
{
  "authority": "planning-01",
  "socket": "/srv/workgraph/private/workgraph.sock",
  "workspace_id": "planning",
  "actor_id": "agent-east",
  "admin": false,
  "methods": [
    "initialize",
    "workspace.get",
    "workspace.receipt",
    "ticket.context",
    "ticket.list",
    "ticket.start",
    "ticket.progress",
    "ticket.finish",
    "changes.read",
    "changes.wait"
  ]
}
```

The profile authorizes one workspace and one actor. Grant only the methods this
agent needs, including the individual child methods for `transaction.apply` and
`transaction.preflight`. The bridge checks every child before forwarding. Stored
`template.instantiate` plans are local-only because expansion takes place inside
the daemon. The client-side `template.publish` and `resource.publish_text` helpers
require the grants for the reads and the explicit transaction operations they
actually issue.

`admin: true` plus an explicit grant allows workspace open/close, settings and
archive changes, actor registration, allocation and review policy changes, run
budget changes, subscription and team administration, ticket reassignment and
recovery, and reservation recovery. Daemon
shutdown and health, the global workspace list and registry receipts, export and
restore, and workspace creation, registration and unregistration require trusted
local socket access. Use that access to recover registry receipts for an
interrupted remote workspace open/close. Ordinary planning receipts are available
remotely via `workspace.receipt` for the credential's workspace and actor.

Reads granted by a profile can expose the shared records of the entire workspace.
Inbox read, wait and acknowledgement require the credential's actor recipient,
as do recipient acknowledgements and acceptance of requests. A separately
granted workspace method such as `request.get`, `request.list`, search or history
can disclose shared records about other participants. Select read grants with the
workspace's disclosure requirements in mind. The actor attribution on writes and
receipt lookup is checked against the SSH credential. Daemon ownership and run
checks still apply to operation targets.

## Client setup

Configure a local OpenSSH host alias with the desired user and identity file.
Install the server's host key in known_hosts from a trusted source. The CLI
requires strict host-key verification and non-interactive authentication, and
checks the authority greeting before sending a request. It runs `/usr/bin/ssh`.
The host alias and authority ID are separate, for example `wg-team/planning-01`.
An optional `--ssh-config ABS_FILE` selects a client-local OpenSSH configuration
file when used with `--ssh`.

Direct OpenSSH clients request the command `workgraph-rpc-v1 AUTHORITY` without
a terminal. A successful bridge starts with a bounded Workgraph frame containing
`{"workgraph_ssh":"1","authority":"AUTHORITY"}`. Check this greeting before
transmitting the normal Workgraph request, then read one normal response frame.

```sh
workgraph --ssh wg-team/planning-01 initialize
workgraph --ssh wg-team/planning-01 ticket list --workspace-id planning
```

Create a private context file on the client to set defaults for normal online
commands and retries. Use `ssh` in place of `socket`. The optional `ssh_config`
property is an absolute client-local path. Create the private request directory on
the same client before using the context.

```json
{
  "ssh": "wg-team/planning-01",
  "ssh_config": "/home/agent/.ssh/workgraph",
  "workspace_id": "planning",
  "actor_id": "agent-east",
  "request_directory": "/home/agent/.local/state/workgraph/requests"
}
```

Upload sources, download destinations, request journals, and captured execution
stages and commands are client-local. Reservation paths are coordination records.
The remote service cannot open a named client path or run an evidence command.
When using upload/download or evidence publication, grant the RPCs actually used by
those local helpers. Scope exported artifacts through the local operator.

## Deadlines and exact retries

`--timeout SECONDS` measures one exchange, including SSH connection,
authentication, the bridge greeting, queueing and response. The default is 300
seconds on either transport. The range is greater than zero through 3600 seconds.
When the startup budget is 300 seconds for an entire agent sequence, use the remaining sequence
time for each call. Setting each call to 300 seconds does not bound the sequence
to 300 seconds. For a daemon long poll, budget the requested wait plus transport
and queueing time. Keep the long-poll interval and observed RPC latency distinct
when measuring capacity.

A connection, authentication or authority failure before request transmission leaves
the operation unsent. Both the local CLI and the bridge retry a full Unix listener
before sending. They allow up to 20 retries within the exchange deadline. The first
delay is about 25 ms and subsequent delays level off at about 800 ms, with jitter
to spread simultaneous callers. A write whose reply is lost after transmission
may have committed. The daemon can finish an admitted request after the client exits.
Keep the exact synchronized request journal and retry against the same host
key, authority and workspace with the same credential. Saved requests preserve
identity and payload. Keep the context and journal paired because the request
itself does not store its transport endpoint.

```sh
workgraph --context /home/agent/workgraph.json retry /home/agent/.local/state/workgraph/requests/EXACT_FILE.json --timeout 120
```

## Concurrent connections

Every in-flight request or long poll occupies one SSH channel and one bridge
process. An isolated client can set OpenSSH `ControlMaster auto`, a private
`ControlPath` and `ControlPersist` to reuse an authenticated TCP transport for
that principal. Give every independently authorized key/profile its own control
socket. Multiplexed channels inherit the master's authenticated credential.
Retire the corresponding masters when revoking a key.

Check the effective server `MaxSessions` per multiplexed connection and
`MaxStartups` for simultaneous unauthenticated handshakes. A cold burst of
hundreds of principals can hit the SSH server's handshake admission before
reaching the Workgraph socket. Warming credentials in bounded cohorts or tuning
server limits changes the topology and should be recorded in a load result.
Budget process, descriptor and channel limits on both hosts, including parked
long polls. Measure refusals, setup time and the end-to-end startup tail from
clients separately from direct Unix daemon qualification. See the
[OpenSSH client](https://man.openbsd.org/ssh_config#ControlMaster) and
[server](https://man.openbsd.org/sshd_config#MaxSessions) manuals.

## Reproduce the remote assignment workload

Use the same installed daemon executable for both sizes. Start the daemon on
the server with a private scratch registry and Unix socket. On that host, seed
each new workspace with one ticket and two existing comments per agent.

```sh
python3 bench/remote_workflow.py seed "$SCRATCH/seed-500" \
  --socket "$SOCKET" --workspace-parent "$SCRATCH" \
  --workspace team-500 --clients 500
```

Give each `agent-0000` through `agent-0499` a separate key and matching
profile. Set every profile's `workspace_id` to `team-500`, and grant
`run.register`, `ticket.claim_next`, `ticket.context`, `ticket.progress` and
`ticket.finish`. Configure the guest's SSH alias `wg-agent-0000` for that
actor's key and repeat for each actor. A host entry can use `IdentityFile`
with `%n` when the private key basename matches its alias. Pin the actual
server host key in the guest and set `IdentitiesOnly yes`. Record the guest
platform, daemon binary hash, effective `MaxStartups` and `MaxSessions`, and
whether connections are multiplexed. Each alias can reuse its own private
control socket with `ControlMaster auto` and `ControlPersist 30`. The test server
used `MaxStartups 128` and `MaxSessions 10`.

```sh
python3 bench/remote_workflow.py run "$RESULTS/final-500" \
  --workspace team-500 --clients 500 --ssh-config "$SSH_CONFIG" \
  --authority "$AUTHORITY" --channels 45 --lanes 15 18 12
```

For 1,000 actors, seed `team-1000` with `--clients 1000` and provision
`agent-0000` through `agent-0999` for that workspace. The qualification
topology allows up to 24 channels for registration, 28 for claiming and 20 for
post-assignment work.

```sh
python3 bench/remote_workflow.py seed "$SCRATCH/seed-1000" \
  --socket "$SOCKET" --workspace-parent "$SCRATCH" \
  --workspace team-1000 --clients 1000

python3 bench/remote_workflow.py run "$RESULTS/final-1000" \
  --workspace team-1000 --clients 1000 --ssh-config "$SSH_CONFIG" \
  --authority "$AUTHORITY" --channels 72 --lanes 24 28 20
```

The client starts all actors at once. Each registers a run, gets a durable
unique claim, performs a mean one second of synthetic work with deterministic
jitter, reads its ticket, checkpoints, and durably finishes. The benchmark uses
the same agent workflow as the local daemon benchmark and speaks the documented
framing over OpenSSH. It records time spent waiting for a client channel,
starting SSH and the bridge, and exchanging the frame. Its per-request deadline
includes all three. `result.json` records assignments, completions and latency
budget status. `requests.jsonl` retains failed requests and marks whether their
first send was attempted. Use the disposable workspace for this synthetic
workload. Record the active-channel count separately from the number of actors.
