# Connect to Workgraph over HTTPS

Workgraph v0.10.0 includes an optional network gateway in the core executable.
Start it alongside the daemon when applications or CLI clients on other machines
need access. Local-only installations can continue running the daemon alone.


Clients send the same Workgraph JSON-RPC envelope they use on the local socket
as the body of an HTTP POST. This is a service API for authenticated clients;
the optional browser companion uses its own local interface. The URL ends in `/rpc/AUTHORITY`, where the authority
is the operator's stable name for one daemon registry. Choose a different name
for an unrelated registry. HTTP clients can reuse a connection for multiple
requests. Each request carries its own bearer credential.

## Choose access for each client

| Credential | Workgraph access |
| --- | --- |
| Instance administrator (`admin`) | The full RPC surface of the daemon's Unix socket across all workspaces. This includes creating and registering workspaces, changing settings, archiving, restoring, exporting, and shutting down the daemon. The caller can supply any actor ID. Give this credential only to a trusted operator or provisioning system. |
| Scoped credential (`scoped`) | One workspace, one actor and an explicit list of methods. Give a dashboard read methods, give an agent its required read and write methods, or grant a workspace maintainer specific administrative methods. Workgraph checks transaction children as well as the enclosing transaction. |

Both roles go through normal daemon validation, revision checks, and receipt
handling. Full administration includes access to **paths on the daemon host**
under the daemon's OS permissions. Run the daemon under a dedicated account with
access to the registry and workspace roots it manages. Resource upload source
files, download destinations, and saved CLI request journals are **client-local**.

## Start the gateway with its own certificate

1. Start the ordinary daemon with `workgraph serve ABS_REGISTRY ABS_SOCKET`.
   Use the same absolute socket path in the gateway configuration.
2. Generate a separate random bearer token for each credential. Distribute the
   original token privately to that client. Put its SHA-256 digest in the
   server configuration. To create a new file in an operator-controlled directory:

   ```sh
   (umask 077; set -C; openssl rand -hex 32 > operator.token)
   python3 -c 'import hashlib,pathlib; print(hashlib.sha256(pathlib.Path("operator.token").read_text().strip().encode()).hexdigest())'
   ```

3. Save a configuration such as the following as `/etc/workgraph/gateway.json`.
   Replace the example address, paths and digest. Use regular files and keep the
   configuration and its parent directories under operator control. The service
   user needs read access to the certificate chain and private key.

   ```json
   {
     "socket": "/srv/workgraph/private/workgraph.sock",
     "authority": "planning-01",
     "bind": "10.0.1.20",
     "port": 8443,
     "transport": "tls",
     "certificate_file": "/etc/workgraph/certs/fullchain.pem",
     "private_key_file": "/etc/workgraph/certs/key.pem",
     "credentials": [
       {"role": "admin", "token_sha256": "REPLACE_WITH_64_LOWERCASE_HEX_DIGITS"}
     ]
   }
   ```

4. Run `workgraph serve-http /etc/workgraph/gateway.json` as a foreground
   service alongside the daemon. Point clients at the DNS name on the
   certificate, for example `https://workgraph.example.com:8443/rpc/planning-01`.
   Restart the gateway to reload credentials, certificates, or policy. The
   daemon can continue running during rotation.

To add a restricted client, create a second token and add an entry with
`"role": "scoped"`, its own `"token_sha256"`, and `"profile": "/etc/workgraph/reader.json"`.
Here is a complete read-only profile. Use the same authority and socket as the
gateway. The existing SSH configuration can use the same profile format.
[Scoped permissions and method grants](remote-cli.md)

```json
{
  "authority": "planning-01",
  "socket": "/srv/workgraph/private/workgraph.sock",
  "workspace_id": "planning",
  "actor_id": "dashboard",
  "admin": false,
  "methods": ["initialize", "workspace.get", "ticket.list", "ticket.context", "changes.wait"]
}
```

## Terminate HTTPS at a load balancer or reverse proxy

Clients still use the public **HTTPS** URL. For the private hop to the gateway,
set `"transport": "proxy-http"`, omit both PEM fields, and set `bind` and
`port` to the backend address. A proxy on the same machine can target
`127.0.0.1:8080`. A proxy on another machine needs a reachable private address.
Restrict access to that port to the proxy because the private hop carries the
bearer token in cleartext. Choose a TLS backend if that hop also needs encryption.

On EC2, configure an Application Load Balancer HTTPS listener, an HTTP/1.1
target group pointing to the instance's private address and gateway port, and
a health check on `GET /healthz`. That route reports gateway liveness. An
authenticated `initialize` also exercises the connection to the daemon. Allow
the instance port from the load balancer's security group. [AWS target groups](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-target-groups.html) · [AWS security groups](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-update-security-groups.html)

Forward the request path, JSON body and `Authorization: Bearer …` header. Disable
automatic replay of RPC POSTs, allow request bodies up to 4 MiB, and set proxy
timeouts above the longest observation wait you use. Workgraph authenticates
the bearer on every RPC. Forwarded IP addresses, user identity headers, and
provider login sessions do not grant Workgraph roles. Route each authority to
its own registry. Multiple independent daemons behind a round-robin target
group would give different answers for the same workspace and mutation ID.

If your organization authenticates users at a proxy, a proxy capable of
setting upstream credentials can map a verified identity or group to a
Workgraph token. Have the proxy discard inbound authorization or identity
headers before injecting its chosen bearer. A single injected admin token
gives every admitted caller full daemon access. Use separate scoped tokens
when groups need different permissions or actor attribution. A load balancer
that only terminates TLS can simply forward each client’s own bearer.

## Use the CLI

Set these values on the client. For a private certificate authority, set
`SSL_CERT_FILE` to its PEM trust bundle. Keep the token in a private regular
file readable only by its owner.

```sh
export WORKGRAPH_TOKEN_FILE="$HOME/.config/workgraph/operator.token"
url=https://workgraph.example.com:8443/rpc/planning-01
workgraph --url "$url" initialize
workgraph --url "$url" workspace list
workgraph --url "$url" workspace create --workspace-id planning --actor-id operator \
  --mutation-id create-planning --name Planning --root /srv/workgraph/workspaces/planning
```

Once the workspace exists, a client context saves repeated connection and
identity options. Supply it with `workgraph --context /absolute/path/client.json`.

```json
{
  "url": "https://workgraph.example.com:8443/rpc/planning-01",
  "token_file": "/home/operator/.config/workgraph/operator.token",
  "workspace_id": "planning",
  "actor_id": "operator",
  "request_directory": "/home/operator/.local/state/workgraph/requests"
}
```

Create the private request directory first if using saved requests. Each
mutation ID names one intended write. After a lost reply, use the **same**
authority, credential, and saved request to retry. Keep the original context
with its journal. A proxy timeout can occur after a successful commit.

## Use an ordinary HTTP client

Python’s standard library can connect directly. The example uses an explicit HTTPS connection so a redirect cannot forward the bearer to a different host. Supply the same URL and token
file used for the CLI. With an operator credential this example lists workspaces.
For a private CA, set `SSL_CERT_FILE` in the client environment.

```python
import json
import os
from pathlib import Path
from http.client import HTTPSConnection
import ssl

host, port, path = "workgraph.example.com", 8443, "/rpc/planning-01"
token = Path(os.environ["WORKGRAPH_TOKEN_FILE"]).read_text().strip()
body = {"jsonrpc": "2.0", "workgraph_api": "0.7", "id": "list-1",
        "method": "workspace.list", "params": {}}
connection = HTTPSConnection(host, port, context=ssl.create_default_context(), timeout=30)
try:
    connection.request("POST", path, json.dumps(body).encode(),
                       {"Content-Type": "application/json", "Authorization": "Bearer " + token})
    reply = connection.getresponse()
    if reply.status != 200:
        raise RuntimeError(f"Workgraph HTTP {reply.status}")
    envelope = json.load(reply)
finally:
    connection.close()
if "error" in envelope:
    raise RuntimeError(envelope["error"])
print(envelope["result"]["data"])
```

Use the usual JSON-RPC result/error checks even on HTTP 200. HTTP 401 means
the bearer is missing or invalid. A valid credential with insufficient grants
receives a Workgraph `Blocked` error. Send a known `Content-Length` for each
POST with `Content-Type: application/json`. If your proxy authenticates browser sessions
with cookies and injects a bearer, enforce allowed origins and CSRF protection at
the proxy. For files larger than a single RPC body, use `resource upload` and
`resource download`, which handle the chunked **Workgraph transfer protocol**
over multiple POSTs. [API and runtime reference](api.md)
